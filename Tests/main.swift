import Foundation
import Darwin

func expect(_ ok: @autoclosure () throws -> Bool, _ msg: String) throws {
    if try !ok() { throw Issue("FAIL: " + msg) }
}
func files(_ root: URL, _ index: Int) throws -> [String] {
    try fm.contentsOfDirectory(atPath: root.appendingPathComponent(Workflow.folders[index]).path).filter { !$0.hasPrefix(".") }
}
func run() throws {
    let base = fm.temporaryDirectory.appendingPathComponent("flatlander-tests-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: base) }
    let queue = DispatchQueue(label: "fixture.sort")
    let stateDir = base.appendingPathComponent("Journal")
    let drop = base.appendingPathComponent("Permanent")
    try fm.createDirectory(at: drop, withIntermediateDirectories: false)
    var service: Engine? = try Engine(directory: stateDir, queue: queue, production: false)
    func engine() -> Engine { service! }
    func tick() { engine().tick() }
    func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: drop.appendingPathComponent(name)) }
    func drain() { for _ in 0..<3 { tick(); usleep(15_000) } }
    try queue.sync {
        let e = engine()
        e.quiet = 0.005
        do { _ = try Journal(stateDir); throw Issue("FAIL: second instance acquired lock") }
        catch let error as Issue where error.message.contains("holds the lock") {}
        try e.setDumper(drop)
        try e.enable(true)
        try write("unassigned.png", "keep")
        try e.create("Alpha", at: base)
        let a = e.state.projects[0]
        let rootA = URL(fileURLWithPath: a.root.path)
        try expect(Set(try fm.contentsOfDirectory(atPath: rootA.path)) == Set(Workflow.folders), "folder structure")
        try expect(a.name == Workflow.stamp() + " Alpha", "date and naming")
        try expect(try Workflow.tags(rootA).contains("Red\n6"), "initial Finder color")
        try write("old.MOV", "A")
        try e.create("Beta", at: base)
        let b = e.state.projects[1]
        let rootB = URL(fileURLWithPath: b.root.path)
        try expect(try Workflow.tags(rootB).contains("Orange\n7"), "rotating Finder tags")
        try write("new.MP4", "B")
        try write(".hidden.jpg", "keep")
        try write("unknown.xyz", "keep")
        drain()
        try expect(try files(rootA, 2) == ["old.MOV"], "project switch bound old arrival: \(e.state.pending)")
        try expect(try files(rootB, 2) == ["new.MP4"], "new arrival")
        try expect(fm.fileExists(atPath: drop.appendingPathComponent("unassigned.png").path), "unassigned arrival")
        print("PASS project creation, Finder colors, selection boundary, single service, no-project arrivals")
        try write("new.MP4", "duplicate")
        drain()
        try expect(try String(contentsOf: rootB.appendingPathComponent("03-Raw Video/new.MP4"), encoding: .utf8) == "B", "video overwrite")
        try expect(try String(contentsOf: drop.appendingPathComponent("new.MP4"), encoding: .utf8) == "duplicate", "video duplicate retention")
        try write("sample.STEP", "step")
        tick()
        let ticket = e.state.pending.first { $0.name == "sample.STEP" }!
        let original = rootB.appendingPathComponent("11-Files/\(ticket.stamp) sample.STEP")
        try Data("prior".utf8).write(to: original)
        drain()
        try expect(try files(rootB, 10).contains("\(ticket.stamp) sample (002).STEP"), "safe numbered suffix")
        try expect(try String(contentsOf: original, encoding: .utf8) == "prior", "numbered collision overwrote an existing file")
        print("PASS duplicate videos and timestamped collision suffixes")
        let partial = drop.appendingPathComponent("writing.mov")
        try write("writing.mov", "first")
        let handle = try FileHandle(forWritingTo: partial)
        try handle.seekToEnd()
        drain()
        try expect(fm.fileExists(atPath: partial.path) && !(try files(rootB, 2)).contains("writing.mov"), "paused open writer")
        try handle.write(contentsOf: Data(" second".utf8))
        try handle.close()
        drain()
        try expect(try String(contentsOf: rootB.appendingPathComponent("03-Raw Video/writing.mov"), encoding: .utf8) == "first second", "full contents after writer closes")
        try expect(fm.fileExists(atPath: drop.appendingPathComponent(".hidden.jpg").path) && fm.fileExists(atPath: drop.appendingPathComponent("unknown.xyz").path), "hidden or unknown moved")
        print("PASS incomplete writes, hidden files and unknown types")
        try e.select(a.id)
        try write("restart.srt", "captions")
        try e.select(b.id)
        try expect(e.state.pending.contains { $0.name == "restart.srt" && $0.project == a.id }, "persistent assignment before restart")
        e.stopWatch()
    }
    queue.sync { service = nil }
    service = try Engine(directory: stateDir, queue: queue, production: false)
    try queue.sync {
        let e = engine()
        e.quiet = 0.005
        try expect(e.state.active == e.state.projects[1].id, "selection survived restart")
        drain()
        let rootA = URL(fileURLWithPath: e.state.projects[0].root.path)
        try expect(try files(rootA, 12).contains { $0.hasSuffix(" restart.srt") }, "restart routed to original project")
        try expect(e.state.history.contains { $0.kind == "Transferred" && $0.detail.contains("writing.mov") }, "persistent history")
        print("PASS restart, pending destination and transfer history")
        let rootB = URL(fileURLWithPath: e.state.projects[1].root.path)
        let target = rootB.appendingPathComponent("04-Music")
        let absent = rootB.appendingPathComponent("unavailable")
        try fm.moveItem(at: target, to: absent)
        try write("offline.wav", "music")
        drain()
        try expect(fm.fileExists(atPath: drop.appendingPathComponent("offline.wav").path), "missing destination retention")
        try expect(e.state.pending.contains { $0.name == "offline.wav" && $0.error != nil }, "missing destination warning")
        try fm.moveItem(at: absent, to: target)
        drain()
        try expect(try files(rootB, 3).contains { $0.hasSuffix(" offline.wav") }, "reconnect retry")
        print("PASS unavailable destination and recovery")
        let id = e.state.projects[0].id
        try e.rename(id, to: "Renamed")
        let renamed = URL(fileURLWithPath: e.state.projects[0].root.path)
        try expect(try files(renamed, 2).contains("old.MOV"), "rename preserved project")
        try e.archive(id)
        try expect(e.state.projects[0].archived, "archive")
        try e.archive(id)
        try e.remove(id)
        try expect(fm.fileExists(atPath: renamed.path), "remove deleted project")
        try e.add(renamed)
        print("PASS safe rename, archive, restore, remove and import")
        try e.select(e.state.projects.last!.id)
        try write("event.mov", "event")
        e.start()
    }
    // Exercise a real directory-write event after startup reconciliation.
    usleep(150_000)
    try write("after-start.mp4", "event")
    let until = Date().addingTimeInterval(12)
    while Date() < until, fm.fileExists(atPath: drop.appendingPathComponent("after-start.mp4").path) { usleep(50_000) }
    try queue.sync {
        let e = engine()
        let root = URL(fileURLWithPath: e.state.projects.last!.root.path)
        try expect(try files(root, 2).contains("after-start.mp4"), "directory event")
        e.stopWatch()
        print("PASS event-driven monitor")
    }
}
#if TESTING
func recovery(externalParent: URL? = nil) throws {
    let q = DispatchQueue(label: "fixture.recovery")
    let local = fm.temporaryDirectory.appendingPathComponent("fp-recovery-" + UUID().uuidString)
    let destination = (externalParent ?? local).appendingPathComponent("fp-vol-" + UUID().uuidString)
    let drop = local.appendingPathComponent("Dumper")
    let journal = local.appendingPathComponent("Journal")
    try fm.createDirectory(at: drop, withIntermediateDirectories: true)
    try fm.createDirectory(at: destination, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: destination); try? fm.removeItem(at: local) }
    var service: Engine? = try Engine(directory: journal, queue: q, production: false)
    func drain(_ engine: Engine) { for _ in 0..<3 { engine.tick(); usleep(20_000) } }
    try q.sync {
        let e = service!
        e.quiet = 0.005
        try e.setDumper(drop)
        try e.create("Recovery", at: destination)
        try e.enable(true)
        if externalParent != nil {
            try expect(try DirectoryRef(drop).volume != e.state.projects[0].root.volume, "expected two different volumes")
        }
        let originalRecord = Data([1, 2, 0, 199, 200, 117, 27, 122, 208, 138, 52])
        let copiedRecord = Data([1, 2, 0, 228, 62, 218, 107, 78, 80, 63, 168])
        try expect(Transfer.metadataMatches("com.apple.provenance", original: originalRecord, copy: copiedRecord), "copy-specific macOS provenance")
        try expect(!Transfer.metadataMatches("com.apple.provenance", original: originalRecord, copy: Data()), "empty provenance accepted")
        try expect(!Transfer.metadataMatches("com.flatlander.test", original: originalRecord, copy: copiedRecord), "changed user metadata accepted")
        print("PASS OBS provenance records and strict user metadata verification")
        let event = UUID().uuidString
        let original = Data("0081;6b096f1e;sharingd;\(event)".utf8)
        let normalized = Data("0081;6b0a4732;;\(event)".utf8)
        try expect(Transfer.equivalentQuarantine(original, normalized), "quarantine event retained")
        for rejected in ["0080;6b0a4732;;\(event)", "0081;6b0a4732;;\(UUID())", "0081;zz;;\(event)", ""] {
            try expect(!Transfer.equivalentQuarantine(original, Data(rejected.utf8)), "changed or malformed quarantine accepted")
        }
        let photo = drop.appendingPathComponent("airdrop.PNG")
        try Data("photo fixture".utf8).write(to: photo)
        func setRecord(_ u: URL, _ data: Data) throws {
            try expect(data.withUnsafeBytes { setxattr(u.path, "com.apple.quarantine", $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) } == 0, "fixture quarantine")
        }
        try setRecord(photo, original)
        try e.scan()
        let ticket = e.state.pending.first { $0.name == "airdrop.PNG" }!
        let folder = URL(fileURLWithPath: e.state.projects[0].root.path).appendingPathComponent("08-Photo's")
        let partial = folder.appendingPathComponent(".flatlander-\(ticket.id).partial")
        try fm.copyItem(at: photo, to: partial)
        try setRecord(partial, normalized)
        drain(e)
        let final = folder.appendingPathComponent(ticket.stamp + " airdrop.PNG")
        try expect(try Data(contentsOf: final) == Data("photo fixture".utf8), "resumed AirDrop photo")
        try expect(try Transfer.equivalentQuarantine(original, Transfer.attribute("com.apple.quarantine", final)), "final quarantine")
        let contents = try fm.contentsOfDirectory(atPath: folder.path)
        try expect(!fm.fileExists(atPath: photo.path) && !contents.contains { $0.hasSuffix(".interrupted") }, "verified stage reuse")
        print("PASS quarantined photo, normalized metadata and verified partial reuse")
        for stage in ["published", "claimed"] {
            let name = stage + ".mov"
            let source = drop.appendingPathComponent(name)
            try Data(repeating: 42, count: 160_000).write(to: source)
            let metadata = Data("fixture metadata".utf8)
            try expect(metadata.withUnsafeBytes { setxattr(source.path, "com.flatlander.test", $0.baseAddress, metadata.count, 0, 0) } == 0, "test metadata")
            e.checkpoint = { point in if point == stage { throw Issue("Injected process interruption at " + stage) } }
            drain(e)
            guard let ticket = e.state.pending.first(where: { $0.name == name }), ticket.error?.contains("Injected") == true else {
                throw Issue("Fault injection did not reach " + stage + ": " + String(describing: e.state.pending))
            }
            let held = stage == "claimed" ? drop.appendingPathComponent(".flatlander-\(ticket.id).hold/" + name) : source
            try expect(fm.fileExists(atPath: held.path), "interrupted source retained")
            e.checkpoint = nil
        }
        e.stopWatch()
    }
    q.sync { service = nil }
    service = try Engine(directory: journal, queue: q, production: false)
    try q.sync {
        let e = service!
        e.quiet = 0.005
        drain(e)
        try expect(e.state.pending.isEmpty, "restart after publication or claim: \(e.state.pending)")
        let root = URL(fileURLWithPath: e.state.projects[0].root.path)
        for name in ["published.mov", "claimed.mov"] {
            let final = root.appendingPathComponent("03-Raw Video/" + name)
            try expect(try Data(contentsOf: final) == Data(repeating: 42, count: 160_000), "verified destination contents")
            try expect(try Transfer.attribute("com.flatlander.test", final) == Data("fixture metadata".utf8), "verified metadata")
        }
        try expect(try files(root, 2).count == 2, "duplicate publications")
        e.stopWatch()
    }
    // Exercise the same persisted-volume check used after an unplug or a replacement disk
    // reuses a mount point. Never eject a user's working disk.
    q.sync { service = nil }
    var reference: DirectoryRef!
    do {
        let journalDB = try Journal(journal)
        var state = try journalDB.load()!
        reference = state.projects[0].root
        state.projects[0].root.volume = UUID().uuidString
        try journalDB.save(state, entry: nil)
    }
    service = try Engine(directory: journal, queue: q, production: false)
    try q.sync {
        let e = service!
        e.quiet = 0.005
        let input = drop.appendingPathComponent("offline.mp4")
        try Data("waiting on original volume".utf8).write(to: input)
        drain(e)
        try expect(fm.fileExists(atPath: input.path), "offline source retained")
        try expect(e.state.pending.contains { $0.name == "offline.mp4" && ($0.error ?? "").contains("Reconnect") }, "offline warning")
        try e.select(nil)
        e.stopWatch()
    }
    q.sync { service = nil }
    do {
        let journalDB = try Journal(journal)
        var state = try journalDB.load()!
        state.projects[0].root = reference
        try journalDB.save(state, entry: nil)
    }
    service = try Engine(directory: journal, queue: q, production: false)
    try q.sync {
        let e = service!
        e.quiet = 0.005
        drain(e)
        try expect(e.state.active == nil && e.state.pending.isEmpty, "reconnected pending assignment")
        let output = URL(fileURLWithPath: reference.path).appendingPathComponent("03-Raw Video/offline.mp4")
        try expect(try String(contentsOf: output, encoding: .utf8) == "waiting on original volume", "reconnect contents")
        e.stopWatch()
    }
    print("PASS simulated disconnected or substituted volume, restart, reconnect to original project")
    print("PASS publication and cleanup interruption recovery, checksums, metadata" + (externalParent == nil ? "" : " across physical volumes"))
}
func templateTests() throws {
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let drop = base.appendingPathComponent("Dumper")
    try fm.createDirectory(at: drop, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let q = DispatchQueue(label: "template.test")
    let db = base.appendingPathComponent("journal")
    try q.sync {
        let e = try Engine(directory: db, queue: q, production: false)
        defer { e.stopWatch() }
        try e.setDumper(drop)
        try e.create("Original", at: base)
        let original = e.state.projects[0]
        let media = TemplateFolder(id: Workflow.folders[2], name: "Footage")
        let cad = TemplateFolder(id: UUID().uuidString, name: "CAD")
        do {
            try e.setFolders([media, TemplateFolder(id: cad.id, name: "footage")])
            throw Issue("FAIL: duplicate template name accepted")
        } catch let issue as Issue where issue.message.contains("unique") {}
        try e.setFolders([media, cad])
        var rules = e.state.defaultLayout.rules
        rules["step"] = cad.id
        try e.setRules(rules, scope: .newProjects)
        try e.create("Custom", at: base)
        let custom = e.state.projects[1]
        let root = URL(fileURLWithPath: custom.root.path)
        try expect(Set(try fm.contentsOfDirectory(atPath: root.path)) == ["Footage", "CAD"], "custom project structure")
        try e.setFolders([TemplateFolder(id: media.id, name: "Incoming")])
        try expect(e.state.defaultLayout.rules["step"] == nil, "removed destination excluded")
        try e.enable(true)
        e.quiet = 0.005
        for name in ["clip.mov", "part.step"] { try Data(name.utf8).write(to: drop.appendingPathComponent(name)) }
        for _ in 0..<4 { e.tick(); usleep(15000) }
        try expect(fm.fileExists(atPath: root.appendingPathComponent("Footage/clip.mov").path), "renamed video folder retains original filename")
        try expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("CAD").path).contains(where: { $0.hasSuffix(" part.step") }), "new folder sorts with saved rules")
        let unmatched = drop.appendingPathComponent("keep.png")
        try Data("stay here".utf8).write(to: unmatched)
        try e.select(original.id)
        try Data("old".utf8).write(to: drop.appendingPathComponent("old.mov"))
        for _ in 0..<4 { e.tick(); usleep(15000) }
        try expect(fm.fileExists(atPath: URL(fileURLWithPath: original.root.path).appendingPathComponent("03-Raw Video/old.mov").path), "original project still sorts")
        try expect(fm.fileExists(atPath: unmatched.path), "project switching cannot claim an unmatched file from another template")
    }
    let restored = try Engine(directory: db, queue: q, production: false)
    try expect(restored.state.projects[1].layout?.folders.count == 2 && restored.state.defaultLayout.folders.first?.name == "Incoming", "template snapshots survive restart")
    print("PASS custom folders, invalid duplicates, rule inheritance, original projects, and persisted templates")
}
#endif
do {
    try run()
    #if TESTING
    try templateTests()
    try directRouting(external: nil)
    try recovery()
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--external-scratch" {
        try directRouting(external: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
        try recovery(externalParent: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
    }
    #endif
} catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
