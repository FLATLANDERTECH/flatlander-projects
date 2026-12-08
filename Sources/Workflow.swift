import Foundation
import Darwin

let fm = FileManager.default

struct Issue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Workflow {
    static let folders = ["01-Davinci", "02-Socials", "03-Raw Video", "04-Music", "05-Logo's",
                          "06-Timelapses", "07-Pre Render", "08-Photo's", "09-Affinity", "10-Export",
                          "11-Files", "12-Thumbnail", "13-SRT"]
    static let groups = [2: "mov mp4", 3: "wav mp3",
                         7: "jpeg jpg jpe jfif png heic heif hif tif tiff webp avif gif bmp dng raf",
                         8: "af afphoto afdesign afpub", 10: "step stp", 12: "srt"]
    static let rules: [String: String] = Dictionary(uniqueKeysWithValues: groups.flatMap { index, list in
        list.split(separator: " ").map { (String($0), folders[index]) }
    })
    static func stamp(_ date: Date = Date(), time: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .current
        f.dateFormat = time ? "yyyy-MM-dd_HH-mm-ss" : "yyyy-MM-dd"
        return f.string(from: date)
    }
    static func name(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != ".", value != "..", !value.hasPrefix("."),
              value.rangeOfCharacter(from: CharacterSet(charactersIn: "/:").union(.controlCharacters)) == nil
        else { throw Issue("Enter a visible folder name on one line without a slash or colon.") }
        return value
    }
    static func candidate(_ name: String, folder: String, stamp: String, sequence: Int) -> String {
        if folder == folders[2] { return name }
        let ns = name as NSString
        let suffix = sequence == 1 ? "" : String(format: " (%03d)", sequence)
        return "\(stamp) \(ns.deletingPathExtension)\(suffix).\(ns.pathExtension)"
    }

    static let colors = [("Red", 6), ("Orange", 7), ("Yellow", 5), ("Green", 2),
                         ("Blue", 4), ("Purple", 3), ("Gray", 1)]
    static let tagKey = "com.apple.metadata:_kMDItemUserTags"
    static func tags(_ url: URL) throws -> [String] {
        let size = getxattr(url.path, tagKey, nil, 0, 0, XATTR_NOFOLLOW)
        if size < 0, errno == ENOATTR { return [] }
        guard size > 0 else { throw Issue("Cannot read Finder tags on \(url.path).") }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, tagKey, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read == size, let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        else { throw Issue("Cannot decode Finder tags on \(url.path).") }
        return values
    }
    static func color(root: URL, last: Int, registered: [DirectoryRef]) throws -> Int {
        var used = Set<Int>()
        let known = Set(registered.map(\.path))
        for sibling in try fm.contentsOfDirectory(at: root.deletingLastPathComponent(), includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles]) where sibling != root {
            let parts = sibling.lastPathComponent.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, String(parts[0]).range(of: #"^(?:\d{4}-\d{2}-\d{2}|\d{8})$"#, options: .regularExpression) != nil,
                  (try? FileStamp(sibling, directory: true)) != nil,
                  known.contains(sibling.path) || fm.fileExists(atPath: sibling.appendingPathComponent(String(parts[1]) + " – DUMPER").path)
            else { continue }
            used.formUnion(try tags(sibling).compactMap { Int($0.components(separatedBy: "\n").last ?? "") })
        }
        let order = (1...7).map { (max(-1, min(6, last)) + $0) % 7 }
        let index = order.first { !used.contains(colors[$0].1) } ?? order[0]
        let entry = "\(colors[index].0)\n\(colors[index].1)"
        var values = try tags(root)
        if !values.contains(entry) { values.append(entry) }
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        guard data.withUnsafeBytes({ setxattr(root.path, tagKey, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }) == 0
        else { throw Issue("Finder could not apply the project color on this volume.") }
        return index
    }
}

// Device numbers can change on remount. DirectoryRef verifies the volume separately.
struct FileStamp: Codable, Equatable {
    let inode: UInt64
    let birthSeconds: Int
    let birthNanos: Int
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    init(_ url: URL, directory: Bool = false) throws {
        var s = stat()
        guard lstat(url.path, &s) == 0, (s.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG)
        else { throw Issue("Unavailable or unexpected file type: \(url.path)") }
        inode = UInt64(s.st_ino)
        birthSeconds = s.st_birthtimespec.tv_sec
        birthNanos = s.st_birthtimespec.tv_nsec
        size = s.st_size
        modifiedSeconds = s.st_mtimespec.tv_sec
        modifiedNanos = s.st_mtimespec.tv_nsec
    }
    func sameItem(_ other: FileStamp) -> Bool {
        inode == other.inode && birthSeconds == other.birthSeconds && birthNanos == other.birthNanos
    }
    var key: String { "\(inode).\(birthSeconds).\(birthNanos)" }
}

struct DirectoryRef: Codable {
    var path: String
    var scoped: Bool?
    var bookmark: Data
    var volume: String
    var identity: FileStamp
    var volumeRelativePath: [String]?
    init(_ url: URL) throws {
        let u = url.standardizedFileURL
        identity = try FileStamp(u, directory: true)
        guard let uuid = try u.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        else { throw Issue("This volume does not provide a persistent identifier: \(u.path)") }
        path = u.path
        volume = uuid
        let values = try u.resourceValues(forKeys: [.volumeURLKey, .volumeSupportsPersistentIDsKey])
        if values.volumeSupportsPersistentIDs == false, let mount = values.volume {
            volumeRelativePath = Array(u.pathComponents.dropFirst(mount.pathComponents.count))
        }
        if let data = try? u.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            scoped = true
            bookmark = data
        } else {
            scoped = false
            bookmark = try u.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }
    func access<T>(_ body: (URL) throws -> T) throws -> T {
        var stale = false
        var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        if scoped != false { options.insert(.withSecurityScope) }
        let u = try URL(resolvingBookmarkData: bookmark, options: options,
                        relativeTo: nil, bookmarkDataIsStale: &stale)
        let scoped = u.startAccessingSecurityScopedResource()
        defer { if scoped { u.stopAccessingSecurityScopedResource() } }
        let values = try u.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey])
        let current = try FileStamp(u, directory: true)
        // exFAT synthesizes inode numbers per mount. Bind to the original volume,
        // relative directory and creation instant when persistent file IDs are unavailable.
        let sameLocation = volumeRelativePath != nil && values.volume.map { mount in
            Array(u.pathComponents.dropFirst(mount.pathComponents.count)) == volumeRelativePath
        } == true && current.birthSeconds == identity.birthSeconds && current.birthNanos == identity.birthNanos
        guard values.volumeUUIDString == volume, identity.sameItem(current) || sameLocation
        else { throw Issue("Reconnect the original volume for \(path).") }
        return try body(u)
    }
}

// The ID keeps a folder's rules and naming policy attached when its display name changes.
struct TemplateFolder: Codable, Equatable, Identifiable {
    let id: String
    var name: String
}

struct FolderLayout: Codable, Equatable {
    var folders: [TemplateFolder]
    var rules: [String: String]

    static func original(rules: [String: String]) -> Self {
        Self(folders: Workflow.folders.map { TemplateFolder(id: $0, name: $0) }, rules: rules)
    }

    static func validated(_ draft: [TemplateFolder]) throws -> [TemplateFolder] {
        var names = Set<String>()
        guard !draft.isEmpty else { throw Issue("Add at least one project folder.") }
        return try draft.map { row in
            let name = try Workflow.name(row.name)
            guard name.utf8.count <= 255, !name.hasSuffix("."),
                  name.rangeOfCharacter(from: CharacterSet(charactersIn: #"<>"\|?*"#)) == nil,
                  !name.lowercased().hasSuffix(" – dumper"), !name.lowercased().hasSuffix(" – dropper") else {
                throw Issue("Choose a portable folder name. Project inbox names are reserved.")
            }
            guard names.insert(name.lowercased().precomposedStringWithCanonicalMapping).inserted else {
                throw Issue("Each folder needs a unique name: " + name)
            }
            return TemplateFolder(id: row.id, name: name)
        }
    }
}

enum RuleScope: Hashable {
    case original, newProjects, project(UUID)
}

struct Project: Codable, Identifiable {
    var id = UUID()
    var root: DirectoryRef
    var layout: FolderLayout?
    var inbox: DirectoryRef?
    var archived = false
    var name: String { (root.path as NSString).lastPathComponent }
}

struct Ticket: Codable, Identifiable {
    var id = UUID()
    let name: String
    var source: FileStamp
    let project: UUID
    let folder: String
    let stamp: String
    var folderKey: String?
    var namingFolder: String { folderKey ?? folder }
    var projectLocal: Bool?
    func ownsLiveSource(_ url: URL, stamp: FileStamp) -> Bool {
        guard liveMove == true, projectLocal == true, planned != nil, moveSnapshot != nil,
              source.birthSeconds == stamp.birthSeconds, source.birthNanos == stamp.birthNanos else { return false }
        return (try? Transfer.attribute("com.flatlander.projects.transfer", url)) == Data(id.uuidString.utf8)
    }
    var liveMove: Bool?
    var moveSnapshot: FileStamp?
    var planned: String?
    var staged: FileStamp?
    var published: FileStamp?
    var digest: String?
    var error: String?
}

struct Entry: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var kind: String
    var detail: String
}

struct ProjectState: Codable {
    var projects: [Project] = []
    var active: UUID?
    var parent: DirectoryRef?
    var dumper: DirectoryRef?
    var route: DumperRoute?
    var dumperPath: String? { route?.front ?? dumper?.path }
    var displayDropperPath: String? {
        guard let path = dumperPath else { return nil }
        let alias = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("Dropper").path
        return (try? fm.destinationOfSymbolicLink(atPath: alias)) == path ? alias : path
    }
    var enabled = false
    var liveOBS: Bool?
    var notifications = false
    var layout: FolderLayout?
    var rules = Workflow.rules
    var defaultLayout: FolderLayout { layout ?? .original(rules: rules) }
    func layout(for scope: RuleScope) -> FolderLayout {
        switch scope {
        case .newProjects: return defaultLayout
        case .original: return .original(rules: rules)
        case .project(let id): return projects.first { $0.id == id }?.layout ?? .original(rules: rules)
        }
    }
    var lastColor = -1
    var pending: [Ticket] = []
    var ignored: [String: String] = [:]
    var history: [Entry] = []
}
