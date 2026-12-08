import AppKit
import Foundation

enum OBSRecording {
    // Match the hybrid muxer's own record-start message and the actual open
    // writer. A copied movie, ordinary MP4 output, or another writer fails closed.
    static func isLive(_ source: URL, front: String) -> Bool {
        guard ["mov", "mp4"].contains(source.pathExtension.lowercased()) else { return false }
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").map(\.processIdentifier)
        guard !pids.isEmpty else { return false }
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obs-studio/logs")
        guard let logs = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
              let latest = logs.filter({ $0.pathExtension == "txt" }).max(by: { $0.lastPathComponent < $1.lastPathComponent }),
              let handle = try? FileHandle(forReadingFrom: latest) else { return false }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: end - min(end, 262144))) != nil,
              let data = try? handle.read(upToCount: 262144) else { return false }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        guard let last = lines.last(where: { $0.contains("Writing Hybrid MP4/MOV file '") || $0.contains("] Writing file '") || $0.contains("==== Recording Stop") }),
              let range = last.range(of: "Writing Hybrid MP4/MOV file '"), last.hasSuffix("'...") else { return false }
        let path = String(last[range.upperBound...].dropLast(4))
        let publicFile = URL(fileURLWithPath: front).appendingPathComponent(source.lastPathComponent)
        guard path == publicFile.path || path == source.path || URL(fileURLWithPath: path).resolvingSymlinksInPath() == source.resolvingSymlinksInPath() else { return false }
        return (try? Transfer.onlyWriters(source, belongTo: Set(pids))) == true
    }
}
