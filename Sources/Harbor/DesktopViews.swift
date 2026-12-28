import HarborCore
import SwiftUI

/// Machines with a desktop (`Desktops`), in the Machines list beside the ones without.
struct DesktopRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let desktop: Desktop
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let d = desktop, state = model.desktopState(d)
        ItemRow(title: d.name, subtitle: "\(d.systemName) · \(subtitle(state))", dimmed: state != .running, busy: model.isBusy(d), emulated: d.isX86, desktop: true) {
            DesktopBadge(desktop: d, state: state)
        } actions: {
            if state == .running {
                RowAction("macwindow", "Open \(d.name) in a window") { openWindow(id: "desktop", value: d.name) }
                RowAction("stop.fill", "Shut down \(d.name)") { model.stop(d) }
            } else if state == .stopped {
                RowAction("play.fill", "Start \(d.name)") { model.start(d) }
            }
            RowAction("trash", "Delete \(d.name)", action: onDelete)
        }
        .contextMenu {
            if state == .running {
                Button("Open in Window") { openWindow(id: "desktop", value: d.name) }
                Button("Shut Down") { model.stop(d) }
                Button("Restart") { model.restart(d) }
            } else if state == .stopped {
                Button("Start") { model.start(d) }.disabled(model.isBusy(d))
            }
            Divider()
            Button("Copy Domain") { copy(d.domain) }
            Button("Copy IP Address") { copy(d.address) }.disabled(d.address.isEmpty)
            Divider()
            Button("Export…") { model.export(d) }.disabled(state != .stopped || model.isBusy(d)).help(state == .stopped ? "" : "Shut it down to export it")
            Button("Rename…", action: onRename).disabled(state != .stopped || model.isBusy(d)).help(state == .stopped ? "" : "Shut it down to rename it")
            Button("Delete…", role: .destructive, action: onDelete).disabled(state == .stopped && model.isBusy(d))
        }
    }

    func subtitle(_ state: Desktops.State) -> String {
        switch state {
        case .running: desktop.domain
        case .stopped: model.doing(desktop)?.lowercased() ?? "stopped"
        case .installing(let stage): stage
        case .incomplete: "not installed"
        }
    }
}

struct DesktopBadge: View {
    let desktop: Desktop
    let state: Desktops.State
    var size: CGFloat = Metrics.rowIcon

    var body: some View {
        ImageBadge(image: Desktops.systems.first { $0.id == desktop.system }?.logo ?? desktop.system, size: size, dim: !state.isOn,
                   dot: state == .running && size == Metrics.rowIcon ? .green : nil, symbol: "desktopcomputer", isSystem: !desktop.isISO)
    }
}

struct DesktopDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let desktop: Desktop

    var body: some View {
        @Bindable var model = model
        let d = desktop, state = model.desktopState(d)
        Group {
            switch model.desktopTab {
            case .info, .settings: DesktopSettings(desktop: d, state: state)
            case .terminal where d.takesCommands:
                if state == .running {
                    ProcessTerminal(title: d.name) { await Desktops.waitUntilUp(d) ? Desktops.shell(d) : nil }
                        .padding(.leading, 8)
                        .padding(.top, 4)
                        .background(Color(nsColor: .textBackgroundColor))
                } else {
                    DesktopStopped(desktop: d, state: state)
                }
            default:
                if model.openDesktops.contains(d.name) {
                    ContentUnavailableView {
                        Label("\(d.name) is in its own window", systemImage: "macwindow")
                    } actions: {
                        Button("Show Window") { openWindow(id: "desktop", value: d.name) }
                    }
                } else {
                    DesktopPane(desktop: d)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                SegmentedTabs(selection: $model.desktopTab, tabs: d.takesCommands ? [.screen, .settings, .terminal] : [.screen, .settings])
            }
            ToolbarItemGroup {
                if model.isBusy(d) {
                    ProgressView().controlSize(.small)
                } else if state == .running {
                    Button { model.stop(d) } label: { Label("Shut Down", systemImage: "stop.fill") }.help("Shut down \(d.name)")
                    Button { model.restart(d) } label: { Label("Restart", systemImage: "arrow.clockwise") }.help("Restart \(d.name)")
                } else if state == .stopped {
                    Button { model.start(d) } label: { Label("Start", systemImage: "play.fill") }.help("Start \(d.name)")
                }
                if state.isOn {
                    Button { openWindow(id: "desktop", value: d.name) } label: { Label("Open in Window", systemImage: "macwindow.on.rectangle") }
                        .help("Show \(d.name)'s screen in a window of its own")
                    Button {
                        model.fullScreenDesktop = d.name
                        openWindow(id: "desktop", value: d.name)
                    } label: { Label("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") }
                        .help("Show \(d.name)'s screen on all of the Mac's screen (⌃⌘F leaves it)")
                }
            }
        }
    }
}

/// A desktop's screen, or why there is none.
struct DesktopPane: View {
    @Environment(AppModel.self) private var model
    @AppStorage("desktopShortcuts") private var allShortcuts = false
    let desktop: Desktop

    var body: some View {
        let state = model.desktopState(desktop)
        if state.isOn {
            DesktopScreen(desktop: desktop, allShortcuts: allShortcuts, controlling: !model.watching.contains(desktop.name),
                          onAgent: { model.watching.insert(desktop.name) }, onGone: { model.scheduleRefresh() }) { window in
                guard model.fullScreenDesktop == desktop.name else { return }
                model.fullScreenDesktop = nil
                if !window.styleMask.contains(.fullScreen) { DispatchQueue.main.async { window.toggleFullScreen(nil) } }
            }
                .id(desktop.name)
                .toolbar {
                    Toggle(isOn: Binding(get: { !model.watching.contains(desktop.name) },
                                         set: { if $0 { model.watching.remove(desktop.name) } else { model.watching.insert(desktop.name) } })) {
                        Label("Control", systemImage: "cursorarrow.click.2")
                    }
                    .help(model.watching.contains(desktop.name)
                          ? "Use \(desktop.name) with your mouse and keyboard. Now they don't reach it, so you can watch without getting in the way."
                          : "Watch \(desktop.name) without your mouse and keyboard reaching it. An AI agent acting on it turns this off.")
                }
                .overlay(alignment: .bottom) {
                    if case .installing(let stage) = state {
                        Label("\(stage)…", systemImage: "arrow.down.circle")
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .padding(16)
                    }
                }
        } else {
            DesktopStopped(desktop: desktop, state: state)
        }
    }
}

struct DesktopStopped: View {
    @Environment(AppModel.self) private var model
    let desktop: Desktop
    let state: Desktops.State

    var body: some View {
        let d = desktop
        if model.isBusy(d) {
            ProgressView("\(model.doing(d) ?? "Starting") \(d.name)…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if case .installing = state {
            ContentUnavailableView("\(d.name) is being installed", systemImage: "arrow.down.circle", description: Text("You can use it when that's done."))
        } else if state == .incomplete {
            ContentUnavailableView("\(d.name) was not installed", systemImage: "exclamationmark.triangle",
                                   description: Text("Its installation was interrupted. Delete it and make it again."))
        } else {
            ContentUnavailableView {
                Label("\(d.name) is stopped", systemImage: "stop.circle")
            } description: {
                Text("Start \(d.name) to use it.")
            } actions: {
                Button("Start") { model.start(d) }
            }
        }
    }
}

/// A desktop's settings, which it takes when it next starts, and what it is.
struct DesktopSettings: View {
    @Environment(AppModel.self) private var model
    let desktop: Desktop
    let state: Desktops.State
    @State private var changed = false
    /// The drives to choose from, while the question is there.
    @State private var drives: [(drive: Drive, volumes: [String])]?
    @State private var bridges: [(id: String, name: String)] = []

    var body: some View {
        let d = desktop
        Form {
            Section {
                DetailHeader(title: d.name, subtitle: d.systemName) { DesktopBadge(desktop: d, state: state, size: Metrics.headerIcon) }
            }
            Section {
                Picker("Processors", selection: setting(\.cpus)) {
                    ForEach(1...ProcessInfo.processInfo.activeProcessorCount, id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Memory", selection: setting(\.memoryMiB)) {
                    ForEach(Set(Desktops.memorySizes + [d.memoryMiB / 1024]).sorted(), id: \.self) { Text("Up to \($0) GB").tag($0 * 1024) }
                }
            } header: {
                Text("Resources")
            } footer: {
                if state != .stopped { restartNote }
            }
            Section {
                Toggle("Start when Harbor opens", isOn: .init(get: { d.autostart == true }, set: { on in change { $0.autostart = on ? true : nil } }))
            } footer: {
                Text("That's when you log in, if Open at login is on in Harbor's settings. To have \(d.name) back after a power cut without you there, the Mac also has to log in by itself (System Settings, Users & Groups).")
            }
            Section {
                Picker("Network", selection: setting(\.bridge)) {
                    Text("Behind this Mac").tag(String?.none)
                    ForEach(bridges, id: \.id) { Text("Your network, by \($0.name)").tag(String?.some($0.id)) }
                    if let b = d.bridge, !bridges.contains(where: { $0.id == b }) { Text("Your network, by \(b) (not there now)").tag(String?.some(b)) }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(d.bridge == nil ? "Only this Mac reaches it. On your network, your router gives it an address of its own and every device there reaches it."
                         : "Your router gives it an address of its own, and every device on your network reaches it, so set good passwords in it. By Wi-Fi, that's whichever network the Mac is on. Containers' names and host.harbor.local don't work in it. While it runs, the Mac doesn't go to sleep by itself.")
                    if state != .stopped { restartNote }
                }
            }
            Section {
                ForEach(d.drives ?? [], id: \.self) { drive in
                    HStack {
                        Image(systemName: "externaldrive").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(drive.name)
                            Text("\(drive.size), \(drive.serial)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        Button { change(restart: true) { $0.drives?.removeAll { $0 == drive } } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Take \(drive.name) away from \(d.name)")
                            .accessibilityLabel("Take \(drive.name) away from \(d.name)")
                    }
                }
                Button("Add a Drive…") {
                    let taken = Set(model.desktops.flatMap { $0.drives ?? [] })
                    Task { drives = await Task.detached { Drives.list().filter { !taken.contains($0.drive) } }.value }
                }
            } header: {
                Text("Drives")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("External drives \(d.name) has whole and for itself, such as a NAS's hard drives. macOS asks for an administrator's password each time it starts with one, also when it starts by itself. Shut \(d.name) down before you restart the Mac or shut it down: that cuts its power, and what it hasn't written yet is lost.")
                    if state != .stopped { restartNote }
                }
            }
            .confirmationDialog(drives?.isEmpty == true ? "No drive to add" : "Which drive should \(d.name) have?", isPresented: .init(get: { drives != nil }, set: { if !$0 { drives = nil } }), presenting: drives) { found in
                ForEach(found, id: \.drive) { drive, volumes in
                    Button("\(drive.name), \(drive.size), \(drive.serial)\(volumes.isEmpty ? "" : ": \(volumes.formatted())")") { change(restart: true) { $0.drives = ($0.drives ?? []) + [drive] } }
                }
            } message: { found in
                Text(found.isEmpty ? "Connect an external drive that no other machine has. Drives that don't tell their serial number, or have sectors of 4096 bytes, can't be used."
                     : "\(d.name) gets the whole drive, and can erase what's on it. While \(d.name) runs, the Mac can't use the drive. Many USB docks and enclosures only tell a serial number of their own: don't put another drive of the same size in one.")
            }
            if d.isISO {
                if Desktops.hasISO(d) {
                    Section {
                        LabeledContent("ISO", value: d.systemName)
                        Button("Eject") { model.eject(d) }.disabled(state != .stopped || model.isBusy(d))
                    } footer: {
                        Text("\(d.name) starts from it until a system is on its disk. Once that's done, shut \(d.name) down and eject it.")
                    }
                }
            }
            Section {
                ForEach(Desktops.shareTags(d), id: \.path) { share in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(share.path).lineLimit(1).truncationMode(.middle)
                            Text(Desktops.sharePlace(d, share.tag)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        Button { change { $0.shares?.removeAll { $0 == share.path } } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Stop sharing \(share.path)")
                            .accessibilityLabel("Stop sharing \(share.path)")
                    }
                }
                Button("Share a Folder…") { addFolders() }
            } header: {
                Text("Shared Folders")
            } footer: {
                Text("Only the folders here are shared, and \(d.name) has them as soon as they are. \(d.isWindows ? "File Explorer shows them in the drive Mac (Z:), in This PC" : d.isISO ? "The first command below shows them in it, until it restarts" : "Files in Linux shows them in the drive Mac").")
            }
            if d.isISO {
                Section {
                    command("See the shared folders", Desktops.mountShares)
                    command("Use the Mac's video hardware", Desktops.installVideo)
                } header: {
                    Text("To Run in Its Terminal")
                } footer: {
                    Text("Harbor didn't set this system up, so these are up to you. The second gives programs that use VA-API the Mac's decoder and encoder for H.264 and HEVC, and its decoder for VP9 and, on M3 and later, AV1.")
                }
            }
            Section {
                LabeledContent("Status", value: status)
                LabeledContent("Domain") { Text(d.domain).textSelection(.enabled) }
                LabeledContent("IP") {
                    if d.address.isEmpty { Text(state == .running ? "Waiting for your router" : "Your router gives it one") } else { Text(d.address).monospacedDigit().textSelection(.enabled) }
                }
                if !d.user.isEmpty { LabeledContent("User") { Text(d.user).textSelection(.enabled) } }
                LabeledContent("Architecture", value: d.isX86 ? "x86-64, emulated (slower than native)" : "arm64")
                if d.isWindows { LabeledContent("Graphics", value: d.gpu == true ? "The Mac's GPU (Windows runs in test mode)" : "No GPU") }
                LabeledContent("Disk") {
                    if let disk = Desktops.diskUse(d) {
                        Text("\(ByteCountFormatter.string(fromByteCount: disk.used, countStyle: .file)) used of \(ByteCountFormatter.string(fromByteCount: disk.size, countStyle: .binary))")
                    }
                }
                if d.sharesFiles { LabeledContent("Mac's files", value: "/Users and /Volumes") }
            }
        }
        .formStyle(.grouped)
        .task { bridges = await Task.detached { Desktops.bridges() }.value }
    }

    private func command(_ title: String, _ line: String) -> some View {
        LabeledContent(title) {
            HStack {
                Text(line).font(.caption.monospaced()).lineLimit(1).truncationMode(.tail).textSelection(.enabled).help(line)
                Button { copy(line) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy the command")
                    .accessibilityLabel("Copy the command")
            }
        }
    }

    @ViewBuilder var restartNote: some View {
        HStack {
            Text("\(desktop.name) takes changes when Harbor starts it, not when it restarts by itself.")
            if changed, state == .running {
                Button("Restart Now") { model.restart(desktop); changed = false }.buttonStyle(.link)
            }
        }
    }

    private func setting<T>(_ key: WritableKeyPath<Desktop, T>) -> Binding<T> {
        Binding(get: { desktop[keyPath: key] }, set: { new in change(restart: true) { $0[keyPath: key] = new } })
    }

    /// `restart`: it takes the change when it next starts.
    private func change(restart: Bool = false, _ edit: (inout Desktop) -> Void) {
        // hb and AI agents change it too.
        var d = Desktops.list().first { $0.name == desktop.name } ?? desktop
        edit(&d)
        model.save(d)
        if restart { changed = true }
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Folders to share with \(desktop.name)"
        guard panel.runModal() == .OK else { return }
        change { _ = try? $0.share(panel.urls.map(\.path)) }
    }

    var status: String {
        switch state {
        case .running: "Running"
        case .stopped: "Stopped"
        case .installing(let stage): stage
        case .incomplete: "Not installed"
        }
    }
}

/// A desktop's window of its own.
struct DesktopWindow: View {
    @Environment(AppModel.self) private var model
    @AppStorage("desktopShortcuts") private var allShortcuts = false
    let name: String

    var body: some View {
        Group {
            if let d = model.desktops.first(where: { $0.name == name }) {
                DesktopPane(desktop: d)
                    .toolbar {
                        Toggle(isOn: $allShortcuts) { Label("Send All Shortcuts to \(d.isWindows ? "Windows" : "Linux")", systemImage: "command") }
                            .help("Shortcuts macOS uses itself, such as ⌘Space and ⌘Tab, go to \(d.isWindows ? "Windows" : "Linux") while its screen has the keyboard")
                            .onChange(of: allShortcuts) { if allShortcuts { askForShortcuts() } }
                    }
            } else {
                NoSelection(noun: "machine")
            }
        }
        .navigationTitle(name)
        .windowToolbarFullScreenVisibility(.onHover)  // full screen is all screen; the toolbar comes with the menu bar
        .onAppear { model.openDesktops.insert(name) }
        .onDisappear { model.openDesktops.remove(name) }
    }

    /// macOS has its own question for this permission, shown while it isn't given.
    func askForShortcuts() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

extension Desktops.State {
    /// Its machine runs, so there is a screen.
    var isOn: Bool { if case .installing = self { true } else { self == .running } }
}
