import Foundation
import Darwin

// The public link has a stable inode. Only its private second hop changes.
struct DumperRoute: Codable {
    var front: String
    let control: DirectoryRef
    let original: DirectoryRef
    var direct: Bool
    var publicURL: URL { URL(fileURLWithPath: front) }

    init(folder: DirectoryRef) throws {
        original = folder
        front = folder.path
        direct = true
        let u = URL(fileURLWithPath: front)
        let controlURL = u.deletingLastPathComponent().appendingPathComponent(".flatlander-routing-" + UUID().uuidString)
        guard u.pathComponents.count > 2,
              try u.resourceValues(forKeys: [.isVolumeKey]).isVolume != true else { throw Issue("Choose a Dropper folder inside a volume.") }
        try fm.createDirectory(at: controlURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        control = try DirectoryRef(controlURL)
    }

    // Recover installations where Documents/Dropper was an alias to the now
    // removed public Dumper link. The preserved local folder proves ownership.
    mutating func recoverDropper(in documents: URL) throws {
        let old = documents.appendingPathComponent("Dumper")
        let drop = documents.appendingPathComponent("Dropper")
        guard direct, front == old.path || front == drop.path,
              !Transfer.pathExists(publicURL) else { return }
        try control.access { dir in
            let previous = dir.appendingPathComponent("Previous Dumper")
            guard try original.identity.sameItem(FileStamp(previous, directory: true)) else {
                throw Issue("The original Dropper could not be verified.")
            }
            let current = dir.appendingPathComponent("Current")
            let link = try? fm.destinationOfSymbolicLink(atPath: drop.path)
            if link == old.path {
                let temp = dir.appendingPathComponent(UUID().uuidString)
                try fm.createSymbolicLink(atPath: temp.path, withDestinationPath: current.path)
                guard renamex_np(temp.path, drop.path, UInt32(RENAME_SWAP)) == 0 else {
                    _ = unlink(temp.path)
                    throw Issue("Could not repair Documents/Dropper.")
                }
                guard (try? fm.destinationOfSymbolicLink(atPath: temp.path)) == old.path else {
                    _ = renamex_np(temp.path, drop.path, UInt32(RENAME_SWAP))
                    throw Issue("Documents/Dropper changed during recovery.")
                }
                _ = unlink(temp.path)
            } else if link != current.path {
                try fm.createSymbolicLink(atPath: drop.path, withDestinationPath: current.path)
            }
        }
        front = drop.path
    }

    func apply(target: URL?) throws -> DirectoryRef {
        try control.access { dir in
            let current = dir.appendingPathComponent("Current")
            let previous = dir.appendingPathComponent("Previous Dumper")
            // Target through a regular file when unavailable. A writer which tries
            // mkdir -p cannot manufacture an inbox at the wrong mount point.
            let barrier = dir.appendingPathComponent("Unavailable")
            if !fm.fileExists(atPath: barrier.path) { try Data().write(to: barrier, options: .withoutOverwriting) }
            _ = try FileStamp(barrier)
            let destination = target ?? barrier.appendingPathComponent("No selected drive")
            if (try? fm.destinationOfSymbolicLink(atPath: current.path)) != destination.path {
                if fm.fileExists(atPath: current.path), (try? fm.destinationOfSymbolicLink(atPath: current.path)) == nil {
                    throw Issue("Unexpected item at the private routing link.")
                }
                let temp = dir.appendingPathComponent(UUID().uuidString)
                try fm.createSymbolicLink(atPath: temp.path, withDestinationPath: destination.path)
                defer { _ = unlink(temp.path) }
                guard rename(temp.path, current.path) == 0 else { throw Issue("Cannot switch the project destination.") }
            }
            let linked = (try? fm.destinationOfSymbolicLink(atPath: front)) == current.path
            let physical = linked ? previous : publicURL
            guard try original.identity.sameItem(FileStamp(physical, directory: true)) else {
                throw Issue("The Dropper at \(physical.path) has been replaced. Its contents were left in place.")
            }
            if direct != linked {
                if !linked {
                    if (try? fm.destinationOfSymbolicLink(atPath: previous.path)) != current.path {
                        try fm.createSymbolicLink(atPath: previous.path, withDestinationPath: current.path)
                    }
                }
                // Atomic exchange preserves every item and existing open descriptor
                // in the original folder, even if the app terminates during migration.
                guard renamex_np(front, previous.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw Issue("The shortcut location must support atomic exchange. Choose a local macOS folder.")
                }
            }
            return try DirectoryRef(direct ? previous : publicURL)
        }
    }
}
