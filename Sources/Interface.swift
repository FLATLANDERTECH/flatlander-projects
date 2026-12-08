import SwiftUI
import AppKit
import ServiceManagement
import UserNotifications

final class Model: ObservableObject {
    @Published var state = ProjectState()
    @Published var message: String?
    @Published var busy = false
    @Published var login = SMAppService.mainApp.status
    let engine: Engine
    let queue: DispatchQueue
    var updated: (() -> Void)?
    init() throws {
        let q = DispatchQueue(label: "com.flatlander.projects.service", qos: .utility)
        queue = q
        let store = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        engine = try Engine(directory: store.appendingPathComponent("Flatlander Projects"), queue: q)
        state = engine.state
        engine.changed = { [weak self] in
            guard let self else { return }
            let s = self.engine.state
            DispatchQueue.main.async { self.state = s; self.updated?() }
        }
        engine.warning = { [weak self] msg in DispatchQueue.main.async { self?.message = msg; self?.updated?() } }
        engine.completed = { detail in
            let info = UNMutableNotificationContent()
            info.title = "File transferred"
            info.body = detail
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: info, trigger: nil))
        }
        q.async { [engine] in engine.start() }
    }
    func run(_ body: @escaping (Engine) throws -> Void, done: (() -> Void)? = nil) {
        busy = true
        queue.async {
            do {
                if let issue = self.engine.stopped { throw Issue(issue) }
                try body(self.engine)
                DispatchQueue.main.async { self.busy = false; done?() }
            } catch {
                let msg = error.localizedDescription
                self.engine.report(msg)
                DispatchQueue.main.async { self.busy = false; self.message = msg; self.updated?() }
            }
        }
    }
    func choose(_ title: String, initial: String? = nil, completion: (URL) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.message = title
        if let initial { p.directoryURL = URL(fileURLWithPath: initial) }
        if p.runModal() == .OK, let u = p.url { completion(u) }
    }
    func open(_ directory: DirectoryRef?) {
        guard let directory else { return }
        run { _ in try directory.access { if !NSWorkspace.shared.open($0) { throw Issue("Finder could not open \($0.path).") } } }
    }
    func openDumper() {
        run { e in
            try e.defaultDumper()
            try e.openInbox { if !NSWorkspace.shared.open($0) { throw Issue("Finder could not open the Dropper.") } }
        }
    }
    func setLogin(_ value: Bool) {
        Task { @MainActor in
            do {
                if value { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch { message = error.localizedDescription }
            login = SMAppService.mainApp.status
        }
    }
    func notify(_ enabled: Bool) {
        if !enabled { run { try $0.setNotifications(false) }; return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, error in
            DispatchQueue.main.async {
                if ok { self.run { try $0.setNotifications(true) } }
                else { self.message = error?.localizedDescription ?? "Allow notifications for Flatlander Projects in System Settings." }
            }
        }
    }
    func handover() {
        let a = NSAlert()
        a.messageText = "Switch from the legacy sorter?"
        a.informativeText = "The old project Droppers will stop sorting. The original Ruby helper will be saved alongside its replacement. New files dropped into the permanent Dropper will go to the selected project."
        a.addButton(withTitle: "Switch Sorter")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        run { e in
            guard e.state.active != nil else { throw Issue("Select a project before switching sorters.") }
            try e.defaultDumper()
            try e.state.dumper?.access { _ in }
            try Handover.retire()
            try e.enable(true)
        }
    }
}

struct Notice: View {
    @ObservedObject var model: Model
    var body: some View {
        if let msg = model.message {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(msg).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Button { model.message = nil; model.updated?() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).accessibilityLabel("Dismiss message")
            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

struct NewProjectView: View {
    @ObservedObject var model: Model
    let close: () -> Void
    @State private var name = ""
    @State private var parent: URL?
    @FocusState private var focus: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("Project name", text: $name).textFieldStyle(.roundedBorder).focused($focus)
            LabeledContent("Destination") {
                Button(parent?.lastPathComponent ?? model.state.parent.map { ($0.path as NSString).lastPathComponent } ?? "Choose Folder…") {
                    model.choose("Choose the project storage directory", initial: parent?.path ?? model.state.parent?.path) { parent = $0 }
                }
            }
            if let path = parent?.path ?? model.state.parent?.path { Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            Notice(model: model)
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Create Project") {
                    if parent == nil && model.state.parent == nil {
                        model.choose("Choose the project storage directory") { parent = $0 }
                    }
                    let chosen = parent
                    let input = name
                    model.run({ e in
                        if let chosen { try e.create(input, at: chosen) }
                        else if let ref = e.state.parent { try ref.access { try e.create(input, at: $0) } }
                        else { throw Issue("Choose a destination folder.") }
                    }, done: close)
                }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
            }
        }.padding(22).frame(width: 420).onAppear { focus = true }
    }
}

struct ManageView: View {
    @ObservedObject var model: Model
    @State private var selection: UUID?
    @State private var rename = false
    @State private var newName = ""
    var selected: Project? { model.state.projects.first { $0.id == selection } }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            List(selection: $selection) {
                ForEach([false, true], id: \.self) { archived in
                    Section(archived ? "Archived" : "Active") {
                        ForEach(model.state.projects.filter { $0.archived == archived }) { p in
                            HStack {
                                Image(systemName: p.id == model.state.active ? "checkmark.circle.fill" : (archived ? "archivebox" : "folder"))
                                VStack(alignment: .leading) {
                                    Text(p.name)
                                    Text(p.root.path).font(.caption).foregroundStyle(.secondary)
                                }
                            }.tag(p.id)
                        }
                    }
                }
            }.listStyle(.inset)
            Notice(model: model)
            HStack {
                Button("Add Existing…") { model.choose("Add an existing project") { u in model.run { try $0.add(u) } } }
                if let p = selected {
                    Button("Open") { model.open(p.root) }
                    if !p.archived { Button("Select") { model.run { try $0.select(p.id) } }.disabled(p.id == model.state.active) }
                    Menu("Actions") {
                        Button("Rename…") {
                            newName = p.name.replacingOccurrences(of: #"^(?:\d{4}-\d{2}-\d{2}|\d{8}) "#, with: "", options: .regularExpression)
                            rename = true
                        }
                        Button(p.archived ? "Restore" : "Archive") { model.run { try $0.archive(p.id) } }
                        Button("Remove from App") { model.run { try $0.remove(p.id) }; selection = nil }
                    }
                }
                Spacer()
            }
        }.padding(16).frame(minWidth: 540, minHeight: 300).sheet(isPresented: $rename) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename project folder").font(.headline)
                TextField("Project name", text: $newName)
                HStack { Spacer(); Button("Cancel") { rename = false }; Button("Rename") {
                    if let p = selected { let input = newName; model.run({ try $0.rename(p.id, to: input) }, done: { rename = false }) }
                }.keyboardShortcut(.defaultAction) }
                Notice(model: model)
            }.padding().frame(width: 340)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model
    var body: some View {
        TabView {
            VStack(alignment: .leading, spacing: 12) {
                Form {
                    LabeledContent("Project storage") {
                        Button(model.state.parent?.path ?? "Choose Folder…") {
                            model.choose("Default project storage directory", initial: model.state.parent?.path) { u in model.run { try $0.setParent(u) } }
                        }
                    }
                    LabeledContent("Permanent Dropper") {
                        Menu(model.state.displayDropperPath ?? "Choose Folder…") {
                            Button("Choose Folder…") { model.choose("Choose the permanent Dropper") { u in model.run { try $0.setDumper(u) } } }
                            if model.state.dumper == nil { Button("Use Documents/Dropper") { model.run { try $0.defaultDumper() } } }
                        }
                    }
                    Toggle("Write directly to the selected project’s drive", isOn: Binding(
                        get: { model.state.route?.direct == true },
                        set: { value in model.run { try $0.setDirect(value) } }
                    ))
                    if model.state.route?.direct == true {
                        Toggle("Show OBS recordings in the project while recording", isOn: Binding(
                            get: { model.state.liveOBS == true },
                            set: { value in model.run { try $0.setLiveOBS(value) } }
                        )).help("Moves active OBS Hybrid MOV and Hybrid MP4 recordings to their sorting folder on the same volume.")
                        if let inbox = model.state.projects.first(where: { $0.id == model.state.active })?.inbox {
                            LabeledContent("Recording destination") { Text(inbox.path).textSelection(.enabled) }
                        }
                        Button("Open Previous Local Dropper") { model.open(model.state.dumper) }
                    }
                    Toggle("Launch at login", isOn: Binding(get: { model.login == .enabled || model.login == .requiresApproval }, set: model.setLogin))
                    if model.login == .requiresApproval { Button("Approve in Login Items Settings…") { SMAppService.openSystemSettingsLoginItems() } }
                    Toggle("Automatic file sorting", isOn: Binding(get: { model.state.enabled }, set: { value in model.run { e in if value { try e.defaultDumper() }; try e.enable(value) } }))
                    Toggle("File transfer notifications", isOn: Binding(get: { model.state.notifications }, set: model.notify))
                    if fm.fileExists(atPath: Engine.legacy.path) && (try? Handover.safe()) == nil {
                        Button("Switch from Legacy Sorter…", action: model.handover)
                    }
                }.formStyle(.grouped)
                Notice(model: model)
            }.padding(12).tabItem { Label("General", systemImage: "gearshape") }
            FolderTemplateView(model: model).tabItem { Label("Folder Template", systemImage: "folder") }
            RulesView(model: model).tabItem { Label("Sorting Rules", systemImage: "list.bullet") }
            HistoryView(model: model).tabItem { Label("History", systemImage: "clock") }
        }.padding(10).frame(minWidth: 620, minHeight: 430)
    }
}

struct FolderTemplateView: View {
    @ObservedObject var model: Model
    @State private var draft: [TemplateFolder] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Folders for new projects").font(.headline)
            Text("Rename, add, or remove top-level folders. Each new project keeps the template it was created with.").foregroundStyle(.secondary)
            List {
                ForEach($draft) { $folder in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        TextField("Folder name", text: $folder.name)
                        Button {
                            let id = folder.id
                            draft.removeAll { $0.id == id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel("Remove " + folder.name)
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Add Folder") { draft.append(TemplateFolder(id: UUID().uuidString, name: "")) }
                Spacer()
                Button("Revert Edits") { load() }
                Button("Save Template") {
                    do {
                        let rows = try FolderLayout.validated(draft)
                        error = nil
                        model.run({ try $0.setFolders(rows) }, done: load)
                    } catch { self.error = error.localizedDescription }
                }.disabled(model.busy || draft == model.state.defaultLayout.folders)
            }
            Notice(model: model)
        }.padding(16).onAppear(perform: load)
    }
    private func load() { draft = model.state.defaultLayout.folders; error = nil }
}

struct RulesView: View {
    @ObservedObject var model: Model
    @State private var scope: RuleScope = .original
    @State private var folder = Workflow.folders[2]
    @State private var input = ""
    @State private var error: String?
    var layout: FolderLayout { model.state.layout(for: scope) }
    func load() {
        if !layout.folders.contains(where: { $0.id == folder }) { folder = layout.folders.first?.id ?? "" }
        error = nil
        input = layout.rules.filter { $0.value == folder }.keys.sorted().joined(separator: ", ") }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.state.layout != nil {
                Picker("Apply rules to", selection: $scope) {
                    Text("New projects").tag(RuleScope.newProjects)
                    Text("Projects using the original workflow").tag(RuleScope.original)
                    ForEach(model.state.projects.filter { $0.layout != nil }) { p in
                        Text(p.name).tag(RuleScope.project(p.id))
                    }
                }.onChange(of: scope) { _ in load() }
            }
            Picker("Project folder", selection: $folder) { ForEach(layout.folders) { Text($0.name).tag($0.id) } }.onChange(of: folder) { _ in load() }
            TextField("File extensions, separated by commas", text: $input).textFieldStyle(.roundedBorder)
            Text("Unlisted extensions stay in the Dropper. Rule changes apply to future assignments.").font(.callout).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Restore Original Rules") {
                    let ids = Set(layout.folders.map(\.id))
                    let defaults = Workflow.rules.filter { ids.contains($0.value) }
                    let target = scope
                    model.run({ try $0.setRules(defaults, scope: target) }, done: load)
                }
                Spacer()
                Button("Save Rules") {
                    let entries = input.lowercased().split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
                    var rules = layout.rules.filter { $0.value != folder }
                    for ext in entries {
                        if let other = rules[ext] { let name = layout.folders.first { $0.id == other }?.name ?? other; error = ".\(ext) already belongs to \(name)."; return }
                        rules[ext] = folder
                    }
                    error = nil
                    let final = rules
                    let target = scope
                    model.run({ try $0.setRules(final, scope: target) }, done: load)
                }
            }
            Notice(model: model)
            Spacer()
        }.padding(20).onAppear { scope = model.state.layout == nil ? .original : .newProjects; load() }
    }
}

struct HistoryView: View {
    @ObservedObject var model: Model
    @State private var older: [Entry] = []
    var body: some View {
        VStack(alignment: .leading) {
            List {
                if !model.state.pending.isEmpty {
                    Section("Pending") {
                        ForEach(model.state.pending) { t in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(t.name)
                                    Text(model.state.projects.first { $0.id == t.project }?.name ?? "Unavailable project").font(.caption)
                                    if let error = t.error { Text(error).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                if t.planned == nil { Button("Leave in Dropper") { model.run { try $0.release(t.id) } } }
                            }
                        }
                    }
                }
                Section("Transfer history and errors") {
                    ForEach(model.state.history + older.filter { old in !model.state.history.contains { $0.id == old.id } }) { item in
                        VStack(alignment: .leading) {
                            Text(item.kind + " · " + item.date.formatted()).font(.caption).foregroundStyle(.secondary)
                            Text(item.detail).textSelection(.enabled)
                        }
                    }
                }
            }
            HStack {
                Button("Retry Pending") { model.run { $0.start() } }.disabled(!model.state.enabled)
                Button("Load Earlier Entries") {
                    let offset = model.state.history.count + older.count
                    model.run { e in let rows = try e.journal.history(offset: offset); DispatchQueue.main.async { older += rows } }
                }.disabled(model.state.history.count < 200)
            }
            Notice(model: model)
        }.padding(12)
    }
}
