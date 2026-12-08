import CoreServices
import Foundation

// Finder bookmarks resolve links to their physical folders. Maintain the one
// Dumper entry in Finder's list, keeping its position and other favorites.
enum FinderFavorite {
    static func update(route: DumperRoute, target: URL?, projects: [Project]) throws {
        let key = "com.flatlander.projects.dumper" as CFString
        let owner = route.control.path
        let priorLabel = route.publicURL.lastPathComponent
        let label = priorLabel == "Dumper" ? "Dropper" : priorLabel
        guard let list = LSSharedFileListCreate(nil, kLSSharedFileListFavoriteItems.takeUnretainedValue(), nil)?.takeRetainedValue(),
              let entries = LSSharedFileListCopySnapshot(list, nil)?.takeRetainedValue() as? [LSSharedFileListItem] else {
            throw Issue("Finder favorites could not be opened.")
        }
        let known = Set(projects.compactMap { $0.inbox?.path } + [route.front, route.original.path,
            URL(fileURLWithPath: owner).appendingPathComponent("Previous Dumper").path])
        var matches: [LSSharedFileListItem] = []
        var current: LSSharedFileListItem?
        var occupied = false
        for entry in entries {
            let url = LSSharedFileListItemCopyResolvedURL(entry, 3, nil)?.takeRetainedValue() as URL?
            let path = url?.standardizedFileURL.path
            let name = LSSharedFileListItemCopyDisplayName(entry).takeRetainedValue() as String?
            let tagged = (LSSharedFileListItemCopyProperty(entry, key)?.takeRetainedValue() as? String) == owner
            if tagged || ((name == label || name == priorLabel) && path.map(known.contains) == true) {
                matches.append(entry)
                if tagged, name != "Dumper", let target, path == target.path { current = entry }
            } else if let target, path == target.path { occupied = true }
        }
        if let target, current == nil {
            guard !occupied else { throw Issue("Finder already has a separate favorite for this project inbox. Remove that sidebar entry to let Flatlander manage Dropper.") }
            let properties = ["com.flatlander.projects.dumper": owner] as CFDictionary
            guard let inserted = FPInsertFavorite(list, matches.first, label as CFString, target as CFURL, properties) else {
                throw Issue("Finder could not point the Dropper favorite at " + target.path)
            }
            current = inserted
        }
        for entry in matches {
            if let current, LSSharedFileListItemGetID(entry) == LSSharedFileListItemGetID(current) { continue }
            guard LSSharedFileListItemRemove(list, entry) == noErr else { throw Issue("Finder could not remove the previous Dropper favorite.") }
        }
    }
}
