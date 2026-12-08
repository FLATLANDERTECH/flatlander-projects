import Foundation
import Darwin

// The optional OBS fixture feeds synthetic silence directly to the same installed
// recording helper used by the user's YT_SOLO profile. No capture devices are opened.
private func mux(_ url: URL) throws -> (Process, FileHandle)? {
    let binary = "/Applications/OBS.app/Contents/MacOS/obs-ffmpeg-mux"
    guard fm.isExecutableFile(atPath: binary) else { return nil }
    let p = Process()
    let pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: binary)
    p.arguments = [url.path, "0", "1", "pcm_s16le", "Fixture", "768", "48000", "1024", "0", "1", "", ""]
    p.standardInput = pipe
    try p.run()
    for i in -1..<48 {
        var packet = Data()
        func append<T: FixedWidthInteger>(_ val: T) {
            var little = val.littleEndian
            withUnsafeBytes(of: &little) { packet.append(contentsOf: $0) }
        }
        append(Int64(max(i, 0) * 1024))
        append(Int64(max(i, 0) * 1024))
        append(UInt32(i < 0 ? 0 : 2048))
        append(UInt32(0))
        append(UInt32(1)) // audio
        append(UInt32(1)) // keyframe + struct padding
        if i >= 0 { packet.append(Data(repeating: 0, count: 2048)) }
        try pipe.fileHandleForWriting.write(contentsOf: packet)
    }
    return (p, pipe.fileHandleForWriting)
}

func directRouting(external: URL?) throws {
    let dir = fm.temporaryDirectory.appendingPathComponent("fp-route-" + UUID().uuidString)
    let parent = (external ?? dir).appendingPathComponent(UUID().uuidString)
    let link = dir.appendingPathComponent("Dumper")
    let db = dir.appendingPathComponent("Journal")
    try fm.createDirectory(at: link, withIntermediateDirectories: true)
    try fm.createDirectory(at: parent, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: parent); try? fm.removeItem(at: dir) }
    let q = DispatchQueue(label: "route-test")
    var service: Engine? = try Engine(directory: db, queue: q, production: false)
    func drain(_ e: Engine) { for _ in 0..<4 { e.tick(); usleep(20000) } }
    var firstID: UUID!
    var secondID: UUID!
    var firstRoot: URL!
    var secondRoot: URL!
    let clipName = "writing.mov"
    try q.sync {
        let e = service!
        e.quiet = 0.005
        try e.setDumper(link)
        try e.create("First", at: parent)
        firstID = e.state.active
        firstRoot = URL(fileURLWithPath: e.state.projects[0].root.path)
        try e.create("Second", at: dir)
        secondID = e.state.active
        secondRoot = URL(fileURLWithPath: e.state.projects[1].root.path)
        try e.select(firstID)
        try e.enable(true)
        let originalIdentity = try FileStamp(link, directory: true)
        try Data("keep".utf8).write(to: link.appendingPathComponent("unknown.xyz"))
        try Data("legacy assignment".utf8).write(to: link.appendingPathComponent("legacy.srt"))
        try e.setDirect(true)
        let original = URL(fileURLWithPath: e.state.dumper!.path)
        try expect(try originalIdentity.sameItem(FileStamp(original, directory: true)), "original folder identity preserved")
        try expect(fm.fileExists(atPath: original.appendingPathComponent("unknown.xyz").path), "old contents preserved")
        let inboxA = URL(fileURLWithPath: e.state.projects[0].inbox!.path)
        try expect(link.resolvingSymlinksInPath().standardizedFileURL.path == inboxA.resolvingSymlinksInPath().standardizedFileURL.path, "shortcut points at A")
        let fileA = inboxA.appendingPathComponent(clipName)
        let outputA = firstRoot.appendingPathComponent("03-Raw Video/" + clipName)
        let obsA = try mux(link.appendingPathComponent("obs-one.mov"))
        try Data("begin".utf8).write(to: link.appendingPathComponent(clipName))
        let handle = try FileHandle(forWritingTo: fileA)
        try handle.seekToEnd()
        let held = open(fileA.path, O_RDONLY)
        defer { close(held) }
        try e.select(secondID)
        let inboxB = URL(fileURLWithPath: e.state.projects[1].inbox!.path)
        try expect(link.resolvingSymlinksInPath().path == inboxB.resolvingSymlinksInPath().path, "same shortcut now points at B")
        try Data("second".utf8).write(to: link.appendingPathComponent(clipName))
        let obsB = try mux(link.appendingPathComponent("obs-two.mov"))
        drain(e)
        try expect(fm.fileExists(atPath: fileA.path) && !fm.fileExists(atPath: outputA.path), "paused writer stays on first drive")
        try expect(try String(contentsOf: secondRoot.appendingPathComponent("03-Raw Video/" + clipName), encoding: .utf8) == "second", "equal names in different projects")
        try handle.write(contentsOf: Data(" end".utf8))
        try handle.close()
        for writer in [obsA, obsB].compactMap({ $0 }) {
            try writer.1.close()
            writer.0.waitUntilExit()
            try expect(writer.0.terminationStatus == 0, "OBS muxer finished recording")
        }
        drain(e)
        try expect(try String(contentsOf: outputA, encoding: .utf8) == "begin end", "first project kept final bytes")
        var before = stat(), after = stat()
        try expect(fstat(held, &before) == 0 && lstat(outputA.path, &after) == 0 && before.st_dev == after.st_dev && before.st_ino == after.st_ino, "rename retained original open file identity")
        if obsA != nil && obsB != nil {
            for (project, name) in [(firstRoot!, "obs-one.mov"), (secondRoot!, "obs-two.mov")] {
                let data = try Data(contentsOf: project.appendingPathComponent("03-Raw Video/" + name))
                try expect(data.count > 98_000 && data.range(of: Data("moov".utf8)) != nil, "finalized OBS movie in assigned project")
            }
            print("PASS installed OBS recording helper followed the stable shortcut for two finalized synthetic movies")
        }
        try expect(try files(firstRoot, 12).contains { $0.hasSuffix(" legacy.srt") }, "legacy ticket survived conversion")
        try Data("duplicate".utf8).write(to: link.appendingPathComponent(clipName))
        drain(e)
        try expect(try String(contentsOf: link.appendingPathComponent(clipName), encoding: .utf8) == "duplicate", "duplicate retained")
        let ticket = e.state.pending.first { $0.name == clipName && $0.project == secondID }!
        try e.release(ticket.id)
        try Data("captions".utf8).write(to: link.appendingPathComponent("test.srt"))
        e.checkpoint = { if $0 == "renamed" { throw Issue("simulated restart") } }
        e.tick(); usleep(20000); e.tick()
        try expect(e.state.pending.contains { $0.moveSnapshot != nil }, "durable intent before restart")
        e.stopWatch()
    }
    q.sync { service = nil }
    service = try Engine(directory: db, queue: q, production: false)
    try q.sync {
        let e = service!
        e.quiet = 0.005
        e.start()
        drain(e)
        try expect(e.state.pending.isEmpty && e.state.active == secondID, "recovered move and selection")
        try e.select(nil)
        do { try Data().write(to: link.appendingPathComponent("invalid.mov")); throw Issue("Unexpected write with no selection") }
        catch let err as Issue { throw err } catch {}
        try e.select(firstID)
        try e.archive(firstID)
        try expect(!fm.fileExists(atPath: link.path), "archiving active project closed route")
        try e.select(secondID)
        try e.rename(secondID, to: "Renamed Second")
        let renamedRoot = URL(fileURLWithPath: e.state.projects[1].root.path)
        let physical = try e.state.projects[1].inbox!.access { $0 }
        try expect(link.resolvingSymlinksInPath().path == physical.resolvingSymlinksInPath().path, "project rename preserved the route")
        // A volume or root with the same visible name must not accept recordings
        // while the original is missing, even before the mount notification arrives.
        let unavailable = renamedRoot.deletingLastPathComponent().appendingPathComponent("offline-fixture")
        try fm.moveItem(at: renamedRoot, to: unavailable)
        let imitation = renamedRoot.appendingPathComponent(physical.lastPathComponent)
        try fm.createDirectory(at: imitation, withIntermediateDirectories: true)
        do { try Data().write(to: link.appendingPathComponent("wrong.mov")); throw Issue("Wrong drive accepted a recording") }
        catch let err as Issue { throw err } catch {}
        try fm.removeItem(at: renamedRoot)
        try fm.moveItem(at: unavailable, to: renamedRoot)
        e.start()
        try expect(fm.fileExists(atPath: link.path), "reconnected recording path")
        try e.setDirect(false)
        try expect(try String(contentsOf: link.appendingPathComponent("unknown.xyz"), encoding: .utf8) == "keep", "rollback returned original Dumper")
        try e.select(secondID)
        try e.setDirect(true)
        try expect(link.resolvingSymlinksInPath().path == URL(fileURLWithPath:e.state.projects[1].inbox!.path).resolvingSymlinksInPath().path, "repeatable reactivation")
        e.stopWatch()
    }
    print("PASS direct routing, open writers, project-local identity-preserving moves, duplicates, restart, archive, rollback")
}
