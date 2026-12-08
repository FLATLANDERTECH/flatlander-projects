import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var model: Model!
    var status: NSStatusItem!
    var windows: [String: NSWindow] = [:]
    var observers: [NSObjectProtocol] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        do { model = try Model() }
        catch {
            let a = NSAlert(error: error)
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        model.updated = { [weak self] in self?.updateIcon() }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didWakeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.model.run { $0.start() }
            })
        }
        // Allows the installed, running app to present its Settings through its normal Open event.
        if CommandLine.arguments.contains("--settings") { settings() }
    }
    func updateIcon() {
        let problem = model.message != nil || model.state.pending.contains { $0.error != nil }
        let img = NSImage(systemSymbolName: problem ? "folder.badge.questionmark" : "folder.fill", accessibilityDescription: "Flatlander Projects")
        img?.isTemplate = true
        status.button?.image = img
        status.button?.toolTip = problem ? (model.message ?? "Flatlander Projects — files waiting") : "Flatlander Projects"
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, _ symbol: String? = nil) -> NSMenuItem {
            let m = NSMenuItem(title: title, action: action, keyEquivalent: "")
            m.target = self
            if let symbol { m.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(m)
            return m
        }
        _ = item("New Project…", #selector(newProject), "plus")
        menu.addItem(.separator())
        let s = model.state
        for p in s.projects where !p.archived {
            let m = item(p.name, #selector(selectProject(_:)))
            m.representedObject = p.id.uuidString
            m.state = p.id == s.active ? .on : .off
        }
        if !s.projects.filter({ !$0.archived }).isEmpty { menu.addItem(.separator()) }
        item("Open Active Project", #selector(openProject), "folder").isEnabled = s.active != nil
        _ = item("Open Dropper", #selector(openDumper), "tray")
        menu.addItem(.separator())
        _ = item("Manage Projects…", #selector(manage), "folder.badge.gearshape")
        item("Settings…", #selector(settings), "gearshape").keyEquivalent = ","
        if model.message != nil || s.pending.contains(where: { $0.error != nil }) {
            _ = item("Review Sorting Warning…", #selector(review), "exclamationmark.triangle")
        }
        menu.addItem(.separator())
        item("Quit Flatlander Projects", #selector(quit)).keyEquivalent = "q"
    }
    @objc func selectProject(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) { model.run { try $0.select(id) } }
    }
    @objc func openProject() { model.open(model.state.projects.first { $0.id == model.state.active }?.root) }
    @objc func openDumper() { model.openDumper() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func newProject() {
        show("New Project", size: NSSize(width: 440, height: 210), resizable: false,
             view: NewProjectView(model: model, close: { [weak self] in self?.windows["New Project"]?.close() }))
    }
    @objc func manage() { show("Manage Projects", size: NSSize(width: 640, height: 430), view: ManageView(model: model)) }
    @objc func settings() { show("Settings", size: NSSize(width: 680, height: 520), view: SettingsView(model: model)) }
    @objc func review() { show("Transfer History", size: NSSize(width: 660, height: 460), view: HistoryView(model: model)) }
    func show<V: View>(_ title: String, size: NSSize, resizable: Bool = true, view: V) {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = windows[title], existing.isVisible { existing.makeKeyAndOrderFront(nil); return }
        var flags: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if resizable { flags.insert(.resizable) }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: flags, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = title
        w.contentView = NSHostingView(rootView: view)
        w.center()
        w.setFrameAutosaveName("Flatlander " + title)
        windows[title] = w
        w.makeKeyAndOrderFront(nil)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { settings() }; return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.queue.async {
            model.engine.stopWatch()
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

@main enum FlatlanderProjects {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
