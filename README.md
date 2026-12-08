# Flatlander Projects

A Swift and SwiftUI menu bar app for Apple Silicon Macs running macOS 13 or later. The folder symbol in the menu bar opens the project list. All processing and storage are local.

## First use

1. Choose **Manage Projects… → Add Existing…**, or choose **New Project…**. The checkmark indicates the project that will receive new arrivals.
2. Choose **Open Dropper** to create or reuse `~/Documents/Dropper`. To use a different folder, select it in **Settings… → General → Permanent Dropper**. OBS can keep this path as its recording folder.
3. When ready, choose **Settings… → General → Switch from Legacy Sorter…**. The dialog names the change to the existing workflow. Pause or resume the new sorter later with **Automatic file sorting**. Existing items in the Dropper at first activation are left in place. To submit one, move it out, let the app see the removal, and drop it again.
4. Enable **Settings… → General → Write directly to the selected project’s drive** to use the project-directed shortcut described below.
5. **Settings… → History** lists transfers, errors, pending assignments, and their projects. Use **Retry Pending** after fixing a missing subfolder, freeing disk space, or resolving a collision. A duplicate video can also be released with **Leave in Dropper**. Mount and wake notifications trigger automatic reconciliation.

The initial installation starts paused, with login launch and transfer notifications off. An archived project's previously assigned work retains its destination. Removing a project only removes its registration. Projects with outstanding work can be archived while that work finishes.

## Customize new projects

Open **Settings → Folder Template** to rename, add, or remove top-level folders. Choose **Save Template** before creating a project. The original numbered folders are the starting template. Renaming a folder carries its extension assignments and filename behavior forward. Removing a folder also removes its assignments from the new template. Each project created with a custom template keeps its own folder names and rules.

In **Settings → Sorting Rules**, choose **New projects** to assign extensions to a new folder. Choose an existing custom project to edit its rules, or **Projects using the original workflow** for the shared legacy rules. Adding an existing project registers it with the original workflow and preserves its directories.

## Direct recording

Keep OBS pointed at `~/Documents/Dropper`. In direct mode this path is a symbolic link. Selecting a project changes the target to that project’s **Project Name – DROPPER** folder. The OS writes the first and subsequent bytes to the project volume. A recorder with an open file descriptor finishes that file in the original project. The next file opened through the shortcut goes to the new selection. Open Dropper in the menu always opens the current physical destination.

After the file is stable and its writer closes, a same-volume move sends it to the existing numbered folder. Completed videos keep their filename. A conflicting video stays in that project’s Dropper. Files that were waiting in the old local folder retain their previous assignments and use the verified-copy path if they cross volumes. Unknowns stay in the physical Dropper that received them.

The original local Dropper and its contents are preserved during an atomic exchange. **Open Previous Local Dropper** opens it. Turning direct mode off restores that original folder at the public path. Automatic sorting can be paused independently of where OBS writes. With no active project or with its drive offline, new recordings through the shortcut need an available destination. Keep the recording drive connected until recording finishes.

Flatlander updates its **Dropper** Finder favorite to the selected physical inbox. Click the favorite again after switching projects. Finder windows already open on a project continue to show that project. If the destination goes offline the app removes its old sidebar entry and restores it on reconnection.

With direct recording enabled, **Settings → General → Show OBS recordings in the project while recording** can expose a growing recording to a watch folder. It starts off. Flatlander checks OBS’s hybrid recording log and the open writer before moving a Hybrid MOV or Hybrid MP4 on the same volume. The move appears in History as **Routed while recording**. OBS finishes the file on Stop. Other recordings use the usual closed-file rules. A clip’s assigned project is preserved across project switches.

## Default folder template and sorting rules


The project name begins with the local creation date in `yyyy-MM-dd` form, followed by a space. New projects receive the following directories.

```
01-Davinci
02-Socials
03-Raw Video
04-Music
05-Logo's
06-Timelapses
07-Pre Render
08-Photo's
09-Affinity
10-Export
11-Files
12-Thumbnail
13-SRT
```

| Destination | Extensions |
| --- | --- |
| 03-Raw Video | mov, mp4 |
| 04-Music | wav, mp3 |
| 08-Photo's | jpeg, jpg, jpe, jfif, png, heic, heif, hif, tif, tiff, webp, avif, gif, bmp, dng, raf |
| 09-Affinity | af, afphoto, afdesign, afpub |
| 11-Files | step, stp |
| 13-SRT | srt |

Classification ignores extension case. Video keeps its original filename. A conflicting video remains in the Dropper. Other matches receive a local `yyyy-MM-dd_HH-mm-ss ` prefix and, on collision, a suffix beginning with ` (002)` before the original extension. The timestamp and rule are captured at assignment so retries use the same name. Hidden items, directories, symlinks, and unmatched extensions stay in place.

Finder colors rotate through Red, Orange, Yellow, Green, Blue, Purple, and Gray. The first run reads the legacy color index. New project roots receive the next available color, accounting for tagged sibling projects. In direct mode, the app creates or reuses a per-project Dropper on first selection. Pre-existing files in a reused inbox are left in place.

## Implementation

- **App.swift** owns the AppKit status item, native menu, SwiftUI windows, and mount and wake notifications. The app bundle uses `LSUIElement` for menu-bar-only operation.
- **Interface.swift** implements project management, settings, history, and the one-time handover control. Login registration uses `SMAppService.mainApp`.
- **Workflow.swift** contains the original classifications, date and naming formats, Finder tags, and identity-checked bookmarks. When scoped bookmark creation is unavailable, the app can retain a standard bookmark to an already accessible folder. The resolved volume UUID and directory identity must match.
- **Routing.swift** maintains a stable public symlink, a private switchable target, and the reversible exchange with the original directory. A project-specific marker prevents a lookalike mount point from receiving new recordings.
- **Engine.swift** serializes discovery, changes to the selection, and transfers. A vnode dispatch source wakes it on directory changes. A short settling timer runs only while a pending file may still be written. Each switch first inventories the inbox using the previous selection.
- **Transfer.swift** handles open-writer checks, file locks, SHA-256 verification, extended attributes, resource forks, durable writes, and exclusive publication. Transfers run on a background serial queue. A writer that closes its file and later reopens it is indistinguishable during the closed interval from a producer that has finished. For such exporters, write outside the Dropper and move the finished file in.
- **Journal.swift** persists settings, bookmarks, projects, pending assignments, and history in SQLite under `~/Library/Application Support/Flatlander Projects`. A per-user lock excludes a second service instance. Recovery reconciles the recorded publication before cleaning up a claimed source.
- **Handover.swift** recognizes the inspected legacy script and helper by checksum. After user confirmation it atomically exchanges the Ruby helper for an inert script and preserves the original as `Sort-Drop.before-Flatlander-Projects.rb` in the legacy support folder. This leaves unrelated Folder Actions available. Reinstalling an active legacy helper blocks further native sorting.

Cross-volume and fixed-folder transfers follow the verified-copy path. On filesystems supporting exclusive rename, the app publishes a verified private staging file in one rename. On exFAT drives it uses exclusive file creation, a transaction marker and a second verification. A partly written final name may be visible during exFAT publication. Source cleanup requires a matching verified destination. Ambiguous, interrupted copies can remain on disk for recovery. History identifies the pending item and any action needed. An unavailable volume or missing destination folder leaves the original pending. The app never creates a replacement project path for an offline drive.

To return to the old automation after a handover, pause sorting, quit Flatlander Projects, and restore the saved original Ruby helper to its former name in the legacy support folder.

## Build and tests

Run `zsh Build.command` from this directory with Apple's Command Line Tools or Xcode installed. It creates a fresh arm64 app in `build/` after the native engine tests pass and verifies its local ad-hoc code signature. The script accepts an alternative output directory as its first argument. Builds refuse an existing bundle at that destination.

To include the physical cross-volume test, pass `--external-scratch` and an existing temporary directory on a different volume after the output directory. The test creates and removes its own unique child there. Fixtures use the shipped engine with an isolated journal. Test-only interruption hooks are excluded from the application build.

Tests cover the project tree, tags, selection boundaries, unknown and hidden files, duplicate videos, numbered collisions, paused writers, filesystem events, queue recovery, project management, missing folders, and disconnected-volume identity handling. Physical cross-volume tests verify data and metadata after interruption. The disconnected-volume test substitutes a saved volume identity and restores it after restart. It leaves the user's live drives mounted.
