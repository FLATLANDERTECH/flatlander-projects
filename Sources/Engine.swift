import Foundation
import Darwin

// All public methods run on the owning serial queue, including selection changes.
// The directory is reconciled with the OLD selection before every routing change.
final class Engine {
    private struct SourceStillChanging: Error {}
    let journal: Journal
    let queue: DispatchQueue
    private(set) var state: ProjectState
    private let production: Bool
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var retry: DispatchWorkItem?
    private var samples: [UUID: (FileStamp, TimeInterval)] = [:]
    #if TESTING
    var checkpoint: ((String) throws -> Void)?
    #endif
    var quiet: TimeInterval = 5
    var changed: (() -> Void)?
    var warning: ((String) -> Void)?
    var completed: ((String) -> Void)?
    var stopped: String?
    private var globalWarning: String?
    static let legacy = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Scripts/Folder Action Scripts/Flatlander Video Sorter.scpt")

    init(directory: URL, queue: DispatchQueue, production: Bool = true) throws {
        self.queue = queue
        self.production = production
        journal = try Journal(directory)
        if let saved = try journal.load() { state = saved }
        else {
            state = ProjectState()
            if production {
                let previous = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Flatlander Video Projects/last-color")
                state.lastColor = Int((try? String(contentsOf: previous, encoding: .utf8)) ?? "") ?? -1
            }
        }
        state.history = try journal.history()
    }

    func save(_ kind: String? = nil, _ detail: String = "") throws {
        guard stopped == nil else { throw Issue(stopped!) }
        let entry = kind.map { Entry(kind: $0, detail: detail) }
        do { try journal.save(state, entry: entry) }
        catch {
            stopped = "Journal write failed. Sorting stopped. \(error.localizedDescription)"
            stopWatch()
            warning?(stopped!)
            throw error
        }
        if let entry { state.history.insert(entry, at: 0); state.history = Array(state.history.prefix(200)) }
        changed?()
    }
    func report(_ message: String) {
        if globalWarning != message {
            globalWarning = message
            try? save("Warning", message)
            warning?(message)
        }
    }
    func assertIndependent() throws {
        if production { try Handover.safe() }
    }
    func stopWatch() {
        watchers.forEach { $0.cancel() }
        watchers.removeAll()
        retry?.cancel()
        retry = nil
        samples.removeAll()
    }
    func start() {
        stopWatch()
        guard stopped == nil else { return }
        do {
            try reconcileRoute()
            if production { do { try installDropperAlias() } catch { report(error.localizedDescription) } }
            guard state.enabled else { return }
            try assertIndependent()
            for (ref, owner) in sources {
                do { try ref.access { try watch($0) } }
                catch { if owner == state.active || owner == nil { report(error.localizedDescription) } }
            }
            tick()
        } catch { report(error.localizedDescription) }
    }

    private func watch(_ url: URL) throws {
        let fd = open(url.path, O_EVTONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw Issue("Cannot watch " + url.path) }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self, weak observed = source as AnyObject] in
            guard let self, let observed = observed as? DispatchSourceFileSystemObject else { return }
            if observed.data.intersection([.rename, .delete, .revoke]).isEmpty { self.tick() }
            else { self.start() }
        }
        watchers.append(source)
        source.resume()
    }

    private var sources: [(DirectoryRef, UUID?)] {
        var result: [(DirectoryRef, UUID?)] = []
        if let fixed = state.dumper { result.append((fixed, nil)) }
        for project in state.projects {
            if let inbox = project.inbox { result.append((inbox, project.id)) }
        }
        return result
    }

    func scan(forceIgnore: Bool = false) throws {
        for (ref, owner) in sources {
            // One offline project cannot block arrivals on another volume.
            var accessed = false
            do {
                try ref.access { url in
                    accessed = true
                    try scanDirectory(url, owner: owner, forceIgnore: forceIgnore)
                }
            } catch {
                if accessed || (owner == nil && state.route?.direct != true) { throw error }
            }
        }
    }

    private func scanDirectory(_ url: URL, owner: UUID?, forceIgnore: Bool) throws {
        let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let prefix = owner.map { $0.uuidString + "/" } ?? ""
        let dest = owner ?? (state.route?.direct == true ? nil : state.active)
        let layout = dest.map { state.layout(for: .project($0)) } ?? state.defaultLayout
        var retained = state.ignored.filter { owner != nil ? !$0.key.hasPrefix(prefix) : $0.key.contains("/") }
        var additions: [Ticket] = []
        for child in children {
            let name = child.lastPathComponent
            let key = prefix + name
            guard let stamp = try? FileStamp(child) else { continue }
            let folderID = layout.rules[child.pathExtension.lowercased()]
            let folder = layout.folders.first { $0.id == folderID }
            if state.pending.contains(where: { t in
                // A copy can replace its placeholder or update its creation time.
                // Keep one pre-transfer assignment per name in each physical inbox.
                t.name == name && (t.projectLocal == true ? t.project : nil) == owner
                    && (t.planned == nil || t.source.sameItem(stamp) || t.ownsLiveSource(child, stamp: stamp))
            }) { continue }
            if state.ignored[key] == stamp.key || forceIgnore || !state.enabled || dest == nil || folder == nil {
                retained[key] = stamp.key
            } else if let id = dest, let folder {
                additions.append(Ticket(name: name, source: stamp, project: id, folder: folder.name,
                                        stamp: Workflow.stamp(time: true), folderKey: folder.id, projectLocal: owner != nil))
            }
        }
        if !additions.isEmpty || retained != state.ignored {
            state.pending += additions
            state.ignored = retained
            try save()
        }
    }
    func fence() throws { if state.enabled { try scan() } }
    func select(_ id: UUID?) throws {
        try fence()
        if let id, !state.projects.contains(where: { $0.id == id && !$0.archived }) { throw Issue("This project is unavailable.") }
        if state.route?.direct == true, let id { _ = try prepareInbox(id) }
        state.active = id
        try save()
        if state.route != nil { start() } else if state.enabled { tick() }
    }

    func enable(_ value: Bool) throws {
        if value {
            guard state.dumper != nil else { throw Issue("Choose or create the permanent Dropper in Settings first.") }
            try assertIndependent()
            if production { try Handover.checkInFlight() }
            try scan(forceIgnore: true)
        } else if state.enabled {
            // A disconnected Dumper must never prevent pausing the service.
            do { try fence() } catch { report(error.localizedDescription) }
        }
        state.enabled = value
        try save("Sorting", value ? "Automatic sorting enabled." : "Automatic sorting paused.")
        start()
    }
    func tick() {
        guard state.enabled, stopped == nil else { return }
        retry?.cancel()
        retry = nil
        do {
            try assertIndependent()
            try scan()
            globalWarning = nil
            var needsTimer = false
            for id in state.pending.map(\.id) {
                do { if try process(id) { needsTimer = true } }
                catch is SourceStillChanging {
                    samples[id] = nil
                    needsTimer = true
                } catch {
                    if let i = index(id), state.pending[i].error != error.localizedDescription {
                        state.pending[i].error = error.localizedDescription
                        try save("Waiting", "\(state.pending[i].name) — \(error.localizedDescription)")
                        warning?(error.localizedDescription)
                    }
                    if stopped != nil { return }
                }
            }
            if needsTimer {
                let task = DispatchWorkItem { [weak self] in self?.tick() }
                retry = task
                let delay = state.pending.contains { $0.projectLocal == true } ? min(1, quiet) : quiet
                queue.asyncAfter(deadline: .now() + max(delay, 0.05), execute: task)
            }
        } catch { report(error.localizedDescription) }
    }
    func index(_ id: UUID) -> Int? { state.pending.firstIndex { $0.id == id } }
    // Return true only while waiting for a quiet source or an open writer.
    private func process(_ id: UUID) throws -> Bool {
        guard let i = index(id) else { return false }
        let t = state.pending[i]
        guard let p = state.projects.first(where: { $0.id == t.project }) else { throw Issue("Assigned project is unavailable.") }
        let ref = t.projectLocal == true ? p.inbox : state.dumper
        guard let ref else { throw Issue("The original inbox is unavailable.") }
        return try ref.access { drop in
            let original = drop.appendingPathComponent(t.name)
            let hold = drop.appendingPathComponent(".flatlander-\(id).hold", isDirectory: true)
            if fm.fileExists(atPath: hold.path) { _ = try FileStamp(hold, directory: true) }
            let claim = hold.appendingPathComponent(t.name)
            let claimed = (try? FileStamp(claim)) != nil
            let source = claimed ? claim : original
            // A missing source before a plan was saved is a user removal, not a transfer.
            if !claimed, t.planned == nil, !fm.fileExists(atPath: original.path) {
                state.pending.remove(at: i)
                samples[id] = nil
                try save("Withdrawn", "\(t.name) left the Dropper before transfer.")
                return false
            }
            return try p.root.access { root in
                let target = root.appendingPathComponent(t.folder, isDirectory: true)
                _ = try FileStamp(target, directory: true)
                if t.moveSnapshot != nil, (try? FileStamp(source)).map({ !t.source.sameItem($0) }) ?? true, try finishMovedIfPresent(t, target: target) { return false }
                if t.planned != nil, !fm.fileExists(atPath: source.path) {
                    if t.moveSnapshot != nil { throw Issue("Reconnect the original project to verify the move.") }
                    try confirmPublished(t, in: target)
                    try finish(t, target)
                    return false
                }
                let current = try FileStamp(source)
                guard current.sameItem(t.source) else {
                    // An exFAT empty file can acquire a new synthetic inode on its
                    // first allocation. Resume only a journaled move whose own
                    // token and creation time still identify this recording.
                    if !claimed, t.ownsLiveSource(source, stamp: current), let name = t.planned {
                        let final = target.appendingPathComponent(name)
                        let token = Data(t.id.uuidString.utf8)
                        guard !Transfer.pathExists(final) || Transfer.isReservation(final, token: token) else {
                            throw Issue("Recording destination is occupied. Original retained.")
                        }
                        state.pending[i].source = current
                        state.pending[i].error = nil
                        // Version 1.3.0 may also have queued this same source
                        // a second time. It never planned a move for that entry.
                        state.pending.removeAll { other in
                            other.id != id && other.planned == nil && other.projectLocal == true &&
                                other.project == t.project && other.name == t.name
                        }
                        samples[id] = nil
                        try save()
                        return true
                    }
                    if t.planned == nil && !claimed {
                        // Older releases could enqueue the same arrival more than once.
                        if state.pending.contains(where: { other in
                            other.id != id && other.name == t.name
                                && (other.projectLocal == true ? other.project : nil) == (t.projectLocal == true ? t.project : nil)
                                && other.source.sameItem(current)
                        }) {
                            state.pending.remove(at: i)
                        } else {
                            state.pending[i].source = current
                            state.pending[i].error = nil
                        }
                        samples[id] = nil
                        try save()
                        return true
                    }
                    throw Issue("Source identity changed. Retaining both files.")
                }
                // Only a positive OBS writer match may bypass settling and coordination.
                if current.size > 0, state.liveOBS == true, let route = state.route, route.direct,
                   t.projectLocal == true, !claimed, t.planned == nil || t.liveMove == true,
                   try Transfer.sameVolume(source, target), OBSRecording.isLive(source, front: route.front) {
                    try self.moveLocal(t, snapshot: current, source: source, target: target, live: true)
                    return false
                }
                let now = ProcessInfo.processInfo.systemUptime
                guard let sample = samples[id], sample.0 == current else {
                    samples[id] = (current, now)
                    return true
                }
                let settle = t.projectLocal == true ? min(1, quiet) : quiet
                guard now - sample.1 >= settle else { return true }
                if try Transfer.hasWriter(source) { samples[id] = (current, now); return true }
                try Transfer.coordinate(source) {
                    if t.projectLocal == true && (t.planned == nil || t.moveSnapshot != nil), try Transfer.sameVolume(source, target) {
                        try self.moveLocal(t, snapshot: current, source: source, target: target)
                    } else {
                        try self.transfer(t, snapshot: current, source: source, claim: claim, target: target)
                    }
                }
                return false
            }
        }
    }

    private func confirmPublished(_ t: Ticket, in folder: URL) throws {
        guard let name = t.planned, let identity = t.published ?? t.staged, let sum = t.digest else { throw Issue("Incomplete transfer journal.") }
        let target = folder.appendingPathComponent(name)
        let current = try FileStamp(target)
        let token = Data(t.id.uuidString.utf8)
        let marked = (try? Transfer.attribute("com.flatlander.projects.transfer", target)) == token
        guard identity.sameItem(current) || marked, try Transfer.hash(target) == sum else {
            throw Issue("The published copy cannot be verified. Source retained.")
        }
    }
    private func transfer(_ initial: Ticket, snapshot: FileStamp, source: URL, claim: URL, target: URL) throws {
        var t = initial
        guard let i = index(t.id) else { return }
        try assertIndependent()
        guard try FileStamp(source) == snapshot, try !Transfer.hasWriter(source) else { throw SourceStillChanging() }
        let stage = target.appendingPathComponent(".flatlander-\(t.id).partial")
        if t.planned == nil {
            var n = 1
            var name = Workflow.candidate(t.name, folder: t.namingFolder, stamp: t.stamp, sequence: n)
            while fm.fileExists(atPath: target.appendingPathComponent(name).path) {
                if t.namingFolder == Workflow.folders[2] { throw Issue("A video named \(name) already exists. Original retained in the Dropper.") }
                n += 1
                name = Workflow.candidate(t.name, folder: t.namingFolder, stamp: t.stamp, sequence: n)
            }
            // An interruption can leave a complete stage before a plan is journaled.
            // Reuse it only after checking the source bytes and metadata. Keep damaged
            // or incomplete stages for inspection and reserve a fresh copy.
            let sourceSum = try Transfer.hash(source)
            var reuse = false
            if fm.fileExists(atPath: stage.path) {
                _ = try FileStamp(stage)
                if try Transfer.hash(stage) == sourceSum,
                   (try? Transfer.verifyMetadata(source, stage)) != nil { reuse = true }
                if !reuse {
                    try Transfer.claimMove(stage, target.appendingPathComponent(".flatlander-\(UUID()).interrupted"))
                }
            }
            if !reuse { try fm.copyItem(at: source, to: stage) }
            try Transfer.sync(stage)
            let sum = try Transfer.hash(stage)
            guard try FileStamp(source) == snapshot else { throw SourceStillChanging() }
            guard sum == sourceSum else { throw Issue("Copied bytes could not be verified. Original retained.") }
            try Transfer.verifyMetadata(source, stage)
            t.planned = name
            t.digest = sum
            t.staged = try FileStamp(stage)
            state.pending[i] = t
            try save()
        }
        let final = target.appendingPathComponent(t.planned!)
        if (try? FileStamp(stage)) != nil {
            guard let planned = t.staged, try planned.sameItem(FileStamp(stage)), try Transfer.hash(stage) == t.digest else {
                throw Issue("Staged copy changed. Source retained.")
            }
            let marker = "com.flatlander.projects.transfer"
            let token = Data(t.id.uuidString.utf8)
            // exFAT on this Mac does not implement RENAME_EXCL. copyfile's EXCL flag
            // reserves a new final name. A copied transaction token permits restart recovery.
            var fallback = false
            if fm.fileExists(atPath: final.path) {
                guard (try? Transfer.attribute(marker, final)) == token else {
                    throw Issue("Destination name was taken during transfer. Source retained. Resolve the collision and retry.")
                }
                fallback = true
            } else {
                do { try Transfer.exclusiveMove(stage, final) }
                catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOTSUP) {
                    guard token.withUnsafeBytes({ setxattr(stage.path, marker, $0.baseAddress, token.count, 0, XATTR_NOFOLLOW) }) == 0 else {
                        throw Issue("This volume cannot verify exclusive publication. Original retained.")
                    }
                    let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
                    guard copyfile(stage.path, final.path, nil, flags) == 0 else {
                        throw Issue("Exclusive destination copy failed: " + String(cString: strerror(errno)))
                    }
                    fallback = true
                }
            }
            if fallback {
                try Transfer.sync(final)
                guard try Transfer.attribute(marker, final) == token, try Transfer.hash(final) == t.digest else {
                    throw Issue("Incomplete exclusive copy. Original retained. Move the partial destination aside and retry.")
                }
                try Transfer.verifyMetadata(source, final)
                t.published = try FileStamp(final)
                // Save the new identity before removing the private staging file.
                state.pending[i] = t
                try save()
                guard unlink(stage.path) == 0 else { throw Issue("Could not release the staging file.") }

            }
        }
        #if TESTING
        try checkpoint?("published")
        #endif
        try Transfer.sync(target, directory: true)
        try confirmPublished(t, in: target)
        guard try FileStamp(source) == snapshot, try Transfer.hash(source) == t.digest, try !Transfer.hasWriter(source)
        else { throw Issue("Source changed after copying. Both files retained.") }
        try Transfer.verifyMetadata(source, final)
        // Claim by exclusive rename. Recheck the item UNDER ITS NEW NAME before source cleanup.
        let hold = claim.deletingLastPathComponent()
        if source != claim {
            if !fm.fileExists(atPath: hold.path) {
                try fm.createDirectory(at: hold, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            _ = try FileStamp(hold, directory: true)
            try Transfer.claimMove(source, claim)
        }
        #if TESTING
        try checkpoint?("claimed")
        #endif
        do {
            guard try FileStamp(claim) == snapshot, try Transfer.hash(claim) == t.digest, try !Transfer.hasWriter(claim)
            else { throw Issue("Claim changed. Original retained.") }
            try confirmPublished(t, in: target)
            try Transfer.verifyMetadata(claim, final)
            guard unlink(claim.path) == 0 else { throw Issue("Verified copy is safe. Could not remove the claimed source.") }
        } catch {
            if source != claim { try? Transfer.claimMove(claim, source) }
            throw error
        }
        _ = rmdir(hold.path)
        try Transfer.sync(hold.deletingLastPathComponent(), directory: true)
        try finish(t, target)
    }
    private func finish(_ t: Ticket, _ target: URL) throws {
        state.pending.removeAll { $0.id == t.id }
        samples[t.id] = nil
        let detail = "\(t.name) → \(target.appendingPathComponent(t.planned!).path)"
        try save(t.liveMove == true ? "Routed while recording" : "Transferred", detail)
        let final = target.appendingPathComponent(t.planned!)
        let marker = "com.flatlander.projects.transfer"
        if (try? Transfer.attribute(marker, final)) == Data(t.id.uuidString.utf8) {
            _ = removexattr(final.path, marker, XATTR_NOFOLLOW)
        }
        if state.notifications { completed?(detail) }
    }
}

extension Engine {
    private func overlaps(_ a: URL, _ b: URL) -> Bool {
        let x = a.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let y = b.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return x.starts(with: y) || y.starts(with: x)
    }
    func validateProject(_ root: URL) throws {
        if let drop = state.dumper, overlaps(root, URL(fileURLWithPath: drop.path)) { throw Issue("Keep the permanent Dropper outside project directories.") }
        if state.projects.contains(where: { overlaps(root, URL(fileURLWithPath: $0.root.path)) }) { throw Issue("This directory overlaps a registered project.") }
    }
    func setDumper(_ url: URL) throws {
        guard state.route?.direct != true else { throw Issue("Switch to a fixed Dropper before changing its location.") }
        guard state.pending.isEmpty else { throw Issue("Finish the pending transfers before changing the Dropper.") }
        if state.projects.contains(where: { overlaps(url, URL(fileURLWithPath: $0.root.path)) }) { throw Issue("Choose a Dropper outside all project directories.") }
        let ref = try DirectoryRef(url)
        if state.enabled { try fence() }
        guard state.pending.isEmpty else { throw Issue("Files arrived in the current Dropper. Finish them first.") }
        stopWatch()
        state.enabled = false
        state.route = nil
        state.dumper = ref
        state.ignored = state.ignored.filter { $0.key.contains("/") }
        try save("Dropper", url.path)
    }
    private func installDropperAlias() throws {
        let docs = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let old = docs.appendingPathComponent("Dumper")
        guard state.dumperPath == old.path else { return }
        let alias = docs.appendingPathComponent("Dropper")
        if (try? fm.destinationOfSymbolicLink(atPath: alias.path)) == old.path { return }
        guard !Transfer.pathExists(alias) else { throw Issue("Documents/Dropper already exists. The configured recording path is still in use.") }
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: old.path)
    }
    func defaultDumper() throws {
        if state.dumper != nil { return }
        let url = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false).appendingPathComponent("Dropper", isDirectory: true)
        if !fm.fileExists(atPath: url.path) { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        try setDumper(url)
    }
    func setParent(_ url: URL) throws { state.parent = try DirectoryRef(url); try save() }
    func setLiveOBS(_ value: Bool) throws {
        state.liveOBS = value
        try save("Recording setting", value ? "Show live OBS recordings in the project" : "Wait for OBS recordings to close")
        if state.enabled { tick() }
    }
    func setNotifications(_ value: Bool) throws { state.notifications = value; try save() }
    func setFolders(_ draft: [TemplateFolder]) throws {
        let folders = try FolderLayout.validated(draft)
        let ids = Set(folders.map(\.id))
        guard ids.count == folders.count else { throw Issue("Duplicate folder identifier.") }
        state.layout = FolderLayout(folders: folders, rules: state.defaultLayout.rules.filter { ids.contains($0.value) })
        try save("Template", "Updated the folder structure for new projects.")
    }
    func setRules(_ rules: [String: String], scope: RuleScope = .original) throws {
        let ids = Set(state.layout(for: scope).folders.map(\.id))
        guard rules.allSatisfy({ ids.contains($0.value) && $0.key.range(of: "^[a-z0-9]+$", options: .regularExpression) != nil }) else { throw Issue("Use a file extension and an existing workflow folder.") }
        try fence()
        switch scope {
        case .original: state.rules = rules
        case .newProjects:
            if state.layout == nil { state.rules = rules } else { state.layout?.rules = rules }
        case .project(let id):
            guard let i = state.projects.firstIndex(where: { $0.id == id }), state.projects[i].layout != nil else { throw Issue("Choose a project with a custom template.") }
            state.projects[i].layout?.rules = rules
        }
        try save("Rules", "File sorting rules updated.")
    }
    func create(_ name: String, at parent: URL) throws {
        let leaf = try Workflow.name(name)
        let root = parent.appendingPathComponent(Workflow.stamp() + " " + leaf, isDirectory: true)
        try validateProject(root)
        try fence()
        let parentRef = try DirectoryRef(parent)
        guard mkdir(root.path, 0o777) == 0 else { throw Issue("Cannot create a new project at \(root.path): " + String(cString: strerror(errno))) }
        var created = [root]
        var colorIssue: String?
        let project: Project
        do {
            for folder in state.defaultLayout.folders {
                let child = root.appendingPathComponent(folder.name, isDirectory: true)
                guard mkdir(child.path, 0o777) == 0 else { throw Issue("Cannot create \(child.path): " + String(cString: strerror(errno))) }
                created.append(child)
            }
            project = Project(root: try DirectoryRef(root), layout: state.layout)
            do { state.lastColor = try Workflow.color(root: root, last: state.lastColor, registered: state.projects.map(\.root)) }
            catch { colorIssue = error.localizedDescription }
        } catch {
            for dir in created.reversed() { _ = rmdir(dir.path) } // Only empty directories created by this operation.
            throw error
        }
        try fence()
        state.parent = parentRef
        state.projects.append(project)
        state.active = project.id
        try save("Created", root.path)
        if state.route != nil { start() }
        if let colorIssue { report(colorIssue) }
    }
    func add(_ root: URL) throws {
        try validateProject(root)
        let project = Project(root: try DirectoryRef(root))
        try fence()
        state.projects.append(project)
        state.active = project.id
        try save("Added", root.path)
        if state.route != nil { start() }
    }
    func rename(_ id: UUID, to input: String) throws {
        guard let i = state.projects.firstIndex(where: { $0.id == id }) else { return }
        let name = try Workflow.name(input)
        try state.projects[i].root.access { current in
            let old = current.lastPathComponent
            let range = old.range(of: #"^(?:\d{4}-\d{2}-\d{2}|\d{8}) "#, options: .regularExpression)
            let prefix = range.map { String(old[$0]) } ?? ""
            let new = current.deletingLastPathComponent().appendingPathComponent(prefix + name, isDirectory: true)
            if new.path == current.path { return }
            try Transfer.moveDirectory(current, new)
            do {
                let rootRef = try DirectoryRef(new)
                var inboxRef = state.projects[i].inbox
                if let oldInbox = inboxRef {
                    let leaf = URL(fileURLWithPath: oldInbox.path).lastPathComponent
                    inboxRef = try DirectoryRef(new.appendingPathComponent(leaf, isDirectory: true))
                }
                state.projects[i].root = rootRef
                state.projects[i].inbox = inboxRef
            } catch { try Transfer.moveDirectory(new, current); throw error }
            try save("Renamed", "\(old) → \(new.path)")
        }
        if state.route != nil { start() }
    }
    func archive(_ id: UUID) throws {
        try fence()
        guard let i = state.projects.firstIndex(where: { $0.id == id }) else { return }
        state.projects[i].archived.toggle()
        if state.active == id { state.active = nil }
        try save(state.projects[i].archived ? "Archived" : "Restored", state.projects[i].name)
        if state.route != nil { start() }
    }
    func remove(_ id: UUID) throws {
        try fence()
        guard !state.pending.contains(where: { $0.project == id }) else { throw Issue("This project has pending transfers. Archive it or finish the queue first.") }
        let name = state.projects.first { $0.id == id }?.name ?? ""
        state.projects.removeAll { $0.id == id }
        if state.active == id { state.active = nil }
        try save("Removed from list", name)
        if state.route != nil { start() }
    }
    func release(_ id: UUID) throws {
        guard let i = index(id) else { return }
        let t = state.pending[i]
        guard t.planned == nil else { throw Issue("A verified transfer is in progress. Restore the destination and retry.") }
        let prefix = t.projectLocal == true ? t.project.uuidString + "/" : ""
        state.ignored[prefix + t.name] = t.source.key
        state.pending.remove(at: i)
        samples[id] = nil
        try save("Left in Dropper", t.name)
    }
}

extension Engine {
    func setDirect(_ enabled: Bool) throws {
        try defaultDumper()
        guard let fixed = state.dumper else { throw Issue("Choose a Dropper folder first.") }
        if enabled {
            try assertIndependent()
            guard let id = state.active else { throw Issue("Select a project first.") }
            _ = try prepareInbox(id)
        }
        try fence()
        let previousMode = state.route?.direct ?? false
        if state.route == nil { state.route = try DumperRoute(folder: fixed) }
        state.route?.direct = enabled
        // Persist intent first; start() reconciles both sides after an interrupted exchange.
        try save("Dropper routing", enabled ? "Follow selected project drive" : "Use fixed Dropper")
        do { try reconcileRoute() }
        catch {
            state.route?.direct = previousMode
            try save("Routing change failed", error.localizedDescription)
            start()
            throw error
        }
        start()
    }

    private func prepareInbox(_ id: UUID) throws -> URL {
        guard let i = state.projects.firstIndex(where: { $0.id == id }) else { throw Issue("Project is unavailable.") }
        let project = state.projects[i]
        return try project.root.access { root in
            if let ref = project.inbox {
                let physical = try ref.access { $0 }
                guard physical.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else {
                    throw Issue("The project Dropper has moved outside its project.")
                }
                return physical
            }
            let leaf = project.name.replacingOccurrences(of: #"^(?:\d{4}-\d{2}-\d{2}|\d{8}) "#, with: "", options: .regularExpression)
            let legacy = root.appendingPathComponent(leaf + " – DUMPER", isDirectory: true)
            let inbox = fm.fileExists(atPath: legacy.path) ? legacy : root.appendingPathComponent(leaf + " – DROPPER", isDirectory: true)
            if mkdir(inbox.path, 0o777) != 0 && errno != EEXIST { throw Issue("Cannot create " + inbox.path) }
            let ref = try DirectoryRef(inbox)
            guard ref.volume == project.root.volume else { throw Issue("The project Dropper must be on its project's drive.") }
            try scanDirectory(inbox, owner: id, forceIgnore: true)
            state.projects[i].inbox = ref
            try save()
            return inbox
        }
    }

    private func reconcileRoute() throws {
        guard var route = state.route else { return }
        let docs = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        try route.recoverDropper(in: docs)
        if state.route?.front != route.front {
            state.route = route
            try save("Dropper", "Restored the permanent Dropper shortcut.")
        }
        var target: URL?
        var failure: Error?
        if route.direct, let id = state.active {
            do {
                let inbox = try prepareInbox(id)
                // The kernel must traverse this installation-specific directory
                // before returning to its parent. A lookalike mount without the
                // marker cannot receive writes through an old cached link.
                let marker = inbox.appendingPathComponent(".flatlander-route-" + id.uuidString)
                if mkdir(marker.path, 0o700) != 0 && errno != EEXIST { throw Issue("Cannot bind the recording shortcut to this drive.") }
                _ = try FileStamp(marker, directory: true)
                target = marker.appendingPathComponent("..", isDirectory: true)
            }
            catch { failure = error }
        }
        let physical = try route.apply(target: target)
        if state.dumper?.path != physical.path {
            state.dumper = physical
            try save()
        }
        if production {
            let destination = route.direct ? target?.standardizedFileURL : route.publicURL
            do { try FinderFavorite.update(route: route, target: destination, projects: state.projects) }
            catch { report(error.localizedDescription) }
        }
        if let failure { report("The selected project drive is unavailable. Reconnect it before recording. " + failure.localizedDescription) }
    }

    func openInbox(_ body: (URL) throws -> Void) throws {
        try defaultDumper()
        if state.route?.direct == true {
            guard let id = state.active else { throw Issue("Select a project to open its Dropper.") }
            try body(prepareInbox(id))
        } else { try state.dumper?.access(body) }
    }

    private func finishMovedIfPresent(_ t: Ticket, target: URL) throws -> Bool {
        guard let name = t.planned, let snapshot = t.moveSnapshot else { return false }
        let final = target.appendingPathComponent(name)
        guard let found = try? FileStamp(final) else { return false }
        let marked = (try? Transfer.attribute("com.flatlander.projects.transfer", final)) == Data(t.id.uuidString.utf8)
        if t.liveMove == true {
            guard marked else { return false }
        } else {
            guard found.size == snapshot.size, snapshot.sameItem(found) || marked else { return false }
        }
        try Transfer.sync(target, directory: true)
        try finish(t, target)
        return true
    }

    private func moveLocal(_ initial: Ticket, snapshot: FileStamp, source: URL, target: URL, live: Bool = false) throws {
        var t = initial
        guard let i = index(t.id) else { return }
        try assertIndependent()
        var n = 1
        var name = Workflow.candidate(t.name, folder: t.namingFolder, stamp: t.stamp, sequence: n)
        let token = Data(t.id.uuidString.utf8)
        while Transfer.pathExists(target.appendingPathComponent(name)) {
            if t.planned == name, Transfer.isReservation(target.appendingPathComponent(name), token: token) { break }
            if t.namingFolder == Workflow.folders[2] { throw Issue("A video named " + name + " already exists. Original retained in the project Dropper.") }
            n += 1
            name = Workflow.candidate(t.name, folder: t.namingFolder, stamp: t.stamp, sequence: n)
        }
        let final = target.appendingPathComponent(name)
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Issue("Cannot open the recording for a verified move.") }
        defer { close(fd) }
        guard Transfer.namesOpenFile(source, fd: fd) else { throw SourceStillChanging() }
        if live {
            guard try snapshot.sameItem(FileStamp(source)) else { throw SourceStillChanging() }
        } else {
            guard try FileStamp(source) == snapshot, try !Transfer.hasWriter(source) else { throw SourceStillChanging() }
        }
        // The source and destination are on the same actual device. Journal the rename
        // before publishing. There is no byte-copy stage or source-deletion step.
        if try live || source.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey]).volumeSupportsPersistentIDs == false {
            let marker = "com.flatlander.projects.transfer"
            let token = Data(t.id.uuidString.utf8)
            if (try? Transfer.attribute(marker, source)) != token {
                guard token.withUnsafeBytes({ fsetxattr(fd, marker, $0.baseAddress, token.count, 0, XATTR_CREATE) }) == 0
                else { throw Issue("Cannot mark the file for recoverable movement. Original retained.") }
            }
        }
        t.planned = name
        t.liveMove = live
        t.moveSnapshot = snapshot
        state.pending[i] = t
        try save()
        try Transfer.moveOnVolume(source, final, token: token, sourceFD: fd)
        #if TESTING
        try checkpoint?("renamed")
        #endif
        try Transfer.sync(source.deletingLastPathComponent(), directory: true)
        guard try finishMovedIfPresent(t, target: target) else { throw Issue("Inspect the project folder. The move could not be confirmed.") }
    }
}
