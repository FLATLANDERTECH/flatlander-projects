import Foundation
import Darwin

// The inspected Folder Action invokes this exact Ruby file for every dropped item.
// An atomic swap keeps the original helper at a known recovery path; the retired helper exits immediately.
enum Handover {
    static let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Flatlander Video Projects")
    static let helper = dir.appendingPathComponent("Sort-Drop.rb")
    static let backup = dir.appendingPathComponent("Sort-Drop.before-Flatlander-Projects.rb")
    static let retired = Data("# Flatlander Projects owns sorting. Original helper: Sort-Drop.before-Flatlander-Projects.rb\nexit 0\n".utf8)
    static let scriptHash = "add83fd2fad1d478935055418fb9cb680f890e85d0a5da5494cc2a2c83516892"
    static let helperHash = "2f7b4fcc86a912b29ac406b16bd8c02f9e8961649c3e3fb795feaf48b8a6767f"

    static func safe() throws {
        if !fm.fileExists(atPath: Engine.legacy.path) && !fm.fileExists(atPath: helper.path) { return }
        guard try Transfer.hash(Engine.legacy) == scriptHash,
              try Data(contentsOf: helper) == retired else {
            throw Issue("The legacy Folder Action is active or has changed. Use Switch from Legacy Sorter in Settings.")
        }
    }
    static func checkInFlight() throws {
        guard fm.fileExists(atPath: Engine.legacy.path) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", "^([^ ]*/)?ruby[[:space:]].*/Flatlander Video Projects/Sort-Drop[.]rb([[:space:]]|$)"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 1 else { throw Issue("A legacy transfer may still be running. Wait for it to finish and enable sorting again.") }
    }
    static func retire() throws {
        if (try? safe()) != nil { return }
        guard try Transfer.hash(Engine.legacy) == scriptHash, try Transfer.hash(helper) == helperHash else {
            throw Issue("The installed legacy automation differs from the inspected backup. Handover stopped.")
        }
        try checkInFlight()
        try retired.write(to: backup, options: .withoutOverwriting)
        guard renamex_np(helper.path, backup.path, UInt32(RENAME_SWAP)) == 0 else {
            if (try? Data(contentsOf: backup)) == retired { try? fm.removeItem(at: backup) }
            throw Issue("Cannot switch ownership of the legacy helper.")
        }
        try Transfer.sync(dir, directory: true)
        try safe()
    }
}
