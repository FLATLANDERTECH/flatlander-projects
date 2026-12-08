import Foundation
import CryptoKit
import Darwin

enum Transfer {
    // lsof runs only for a pending file that has passed the quiet window.
    // A paused Finder copy still has a writable descriptor. Unknown access modes defer.
    static func hasWriter(_ url: URL) throws -> Bool {
        let writers = try writerPIDs(url)
        return !writers.isEmpty
    }

    static func onlyWriters(_ url: URL, belongTo pids: Set<pid_t>) throws -> Bool {
        let writers = try writerPIDs(url)
        return !writers.isEmpty && writers.isSubset(of: pids)
    }

    private static func writerPIDs(_ url: URL) throws -> Set<pid_t> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-Fpfa", "--", url.path]
        let output = Pipe()
        p.standardOutput = output
        p.standardError = output
        try p.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        if p.terminationStatus == 1 && result.isEmpty { return [] }
        guard p.terminationStatus == 0, !result.contains("lsof:") else { throw Issue("Cannot verify open writers for \(url.lastPathComponent).") }
        var writers = Set<pid_t>()
        var pid: pid_t?
        var awaitingAccess = false
        for field in result.split(separator: "\n") {
            switch field.first {
            case "p":
                guard !awaitingAccess else { throw Issue("Incomplete writer information.") }
                pid = pid_t(field.dropFirst())
            case "f":
                guard !awaitingAccess else { throw Issue("Incomplete descriptor information.") }
                awaitingAccess = true
            case "a":
                guard awaitingAccess, let pid else { throw Issue("Unknown file access mode.") }
                awaitingAccess = false
                if field != "ar" {
                    guard field == "aw" || field == "au" else { writers.insert(-1); continue }
                    writers.insert(pid)
                }
            default: break
            }
        }
        if awaitingAccess { writers.insert(-1) }
        return writers
    }

    static func hash(_ url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Issue("Cannot verify \(url.path).") }
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? f.close() }
        var hash = SHA256()
        while let data = try f.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func attributes(_ url: URL) throws -> [String] {
        let count = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard count >= 0 else { throw Issue("Cannot inspect metadata on \(url.path).") }
        if count == 0 { return [] }
        var names = [CChar](repeating: 0, count: count)
        guard listxattr(url.path, &names, count, XATTR_NOFOLLOW) == count else { throw Issue("File metadata changed.") }
        return names.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    static func attribute(_ name: String, _ url: URL) throws -> Data {
        let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0, size <= 32 * 1024 * 1024 else { throw Issue("Cannot safely verify metadata \(name).") }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ getxattr(url.path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }) == size
        else { throw Issue("Cannot read metadata \(name).") }
        return data
    }

    // macOS can reissue the timestamp and agent when it copies a quarantined item.
    // Only normalize those fields for a recognized four-field record with the same event and flags.
    static func equivalentQuarantine(_ source: Data, _ copy: Data) -> Bool {
        if source == copy { return true }
        func identity(_ raw: Data) -> (UInt32, UUID)? {
            guard let text = String(data: raw, encoding: .utf8) else { return nil }
            let fields = text.components(separatedBy: ";")
            guard fields.count == 4, !fields[0].isEmpty, fields[0].allSatisfy(\.isHexDigit),
                  let flags = UInt32(fields[0], radix: 16), !fields[1].isEmpty,
                  fields[1].allSatisfy(\.isHexDigit), UInt64(fields[1], radix: 16) != nil,
                  let event = UUID(uuidString: fields[3]) else { return nil }
            return (flags, event)
        }
        guard let original = identity(source), let destination = identity(copy) else { return false }
        return original == destination
    }

    static func metadataMatches(_ key: String, original: Data, copy: Data) -> Bool {
        switch key {
        case "com.apple.provenance":
            // macOS assigns provenance to the copy. Require the OS-supplied
            // record on both items without rewriting or interpreting its opaque ID.
            return !original.isEmpty && !copy.isEmpty
        case "com.apple.quarantine":
            return equivalentQuarantine(original, copy)
        default:
            return original == copy
        }
    }

    static func verifyMetadata(_ source: URL, _ target: URL) throws {
        for key in try attributes(source) {
            if key == "com.apple.ResourceFork" {
                let suffix = "/..namedfork/rsrc"
                guard try hash(URL(fileURLWithPath: source.path + suffix)) == hash(URL(fileURLWithPath: target.path + suffix))
                else { throw Issue("Resource fork verification failed.") }
            } else {
                let original = try attribute(key, source)
                let copy = try attribute(key, target)
                guard metadataMatches(key, original: original, copy: copy) else {
                    throw Issue("Metadata verification failed for \(key).")
                }
            }
        }
    }

    static func sameVolume(_ source: URL, _ targetFolder: URL) throws -> Bool {
        var file = stat(), folder = stat()
        guard lstat(source.path, &file) == 0, lstat(targetFolder.path, &folder) == 0,
              (file.st_mode & S_IFMT) == S_IFREG, (folder.st_mode & S_IFMT) == S_IFDIR else {
            throw Issue("The source or target folder is unavailable.")
        }
        return file.st_dev == folder.st_dev
    }
    static func pathExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    static func exclusiveMove(_ from: URL, _ to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: to.path])
        }
    }

    private static let reservationKey = "com.flatlander.projects.reservation"

    static func isReservation(_ url: URL, token: Data) -> Bool {
        (try? FileStamp(url).size) == 0 && (try? attribute(reservationKey, url)) == token
    }

    static func namesOpenFile(_ url: URL, fd: Int32) -> Bool {
        var held = stat(), named = stat()
        return fstat(fd, &held) == 0 && lstat(url.path, &named) == 0 &&
            (named.st_mode & S_IFMT) == S_IFREG && named.st_dev == held.st_dev && named.st_ino == held.st_ino
    }

    static func moveOnVolume(_ source: URL, _ destination: URL, token: Data, sourceFD: Int32) throws {
        guard namesOpenFile(source, fd: sourceFD) else { throw Issue("Source changed before move. Original retained.") }
        if !isReservation(destination, token: token) {
            do { try exclusiveMove(source, destination); return }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOTSUP) {}
        }

        // exFAT has neither hard links nor RENAME_EXCL. Reserve the final name
        // with O_EXCL. Keep the reservation locked and confirm its identity
        // immediately before renaming over our own empty entry.
        let flags = O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK
        var fd = open(destination.path, flags | O_CREAT | O_EXCL, 0o600)
        if fd >= 0 {
            guard token.withUnsafeBytes({ fsetxattr(fd, reservationKey, $0.baseAddress, token.count, 0, XATTR_CREATE) }) == 0 else {
                close(fd)
                throw Issue("Cannot label the empty destination reservation. Source retained.")
            }
        } else {
            guard errno == EEXIST, isReservation(destination, token: token) else {
                throw Issue("Destination name is already in use or unavailable. Source retained.")
            }
            fd = open(destination.path, flags)
            guard fd >= 0 else { throw Issue("Destination reservation is busy.") }
        }
        defer { close(fd) }
        guard isReservation(destination, token: token), try !hasWriter(destination) else {
            throw Issue("The destination reservation changed. Source retained.")
        }
        var held = stat(), named = stat()
        guard fstat(fd, &held) == 0, lstat(destination.path, &named) == 0,
              held.st_dev == named.st_dev, held.st_ino == named.st_ino,
              named.st_size == 0, (named.st_mode & S_IFMT) == S_IFREG,
              namesOpenFile(source, fd: sourceFD), rename(source.path, destination.path) == 0 else {
            throw Issue("Could not finish the reserved move. Check the project folder and retry.")
        }
    }

    static func claimMove(_ from: URL, _ to: URL) throws {
        do { try exclusiveMove(from, to) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOTSUP) {
            try fm.moveItem(at: from, to: to)
        }
    }

    static func moveDirectory(_ from: URL, _ to: URL) throws {
        do { try exclusiveMove(from, to) }
        catch let issue as NSError where issue.domain == NSPOSIXErrorDomain && issue.code == Int(ENOTSUP) {
            // Foundation refuses to move into an existing destination. Limit this fallback to same-parent directories.
            _ = try FileStamp(from, directory: true)
            guard from.deletingLastPathComponent() == to.deletingLastPathComponent() else { throw Issue("Rename must stay in the same parent.") }
            try fm.moveItem(at: from, to: to)
        }
    }

    static func sync(_ url: URL, directory: Bool = false) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw Issue("Cannot synchronize \(url.path).") }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw Issue("Volume could not confirm the write to \(url.path).") }
    }

    static func coordinate(_ src: URL, body: () throws -> Void) throws {
        // Hold the actual inode open and exclusively flocked through publication and cleanup.
        // Writers which do not use flock are covered by the descriptor and content checks.
        let fd = open(src.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { throw Issue("Source is locked or unavailable: \(src.lastPathComponent)") }
        defer { close(fd) }
        try body()
    }
}
