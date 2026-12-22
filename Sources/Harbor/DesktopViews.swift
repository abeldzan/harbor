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
                Button("Start") { model.start(d) }
            }
            Divider()
            Button("Copy Domain") { copy(d.domain) }
            Button("Copy IP Address") { copy(d.address) }
            Divider()
            Button("Rename…", action: onRename).disabled(state != .stopped).help(state == .stopped ? "" : "Shut it down to rename it")
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }

    func subtitle(_ state: Desktops.State) -> String {
        switch state {
        case .running: desktop.domain
        case .stopped: "stopped"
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
                   dot: state == .running && size == Metrics.rowIcon ? .green : nil, symbol: "desktopcomputer", isSystem: true)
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
            case .terminal where !d.isWindows:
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
                SegmentedTabs(selection: $model.desktopTab, tabs: d.isWindows ? [.screen, .settings] : [.screen, .settings, .terminal])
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
            ProgressView("Starting \(d.name)…").frame(maxWidth: .infinity, maxHeight: .infinity)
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
                ForEach(Desktops.shareTags(d), id: \.path) { share in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(share.path).lineLimit(1).truncationMode(.middle)
                            Text(d.isWindows ? "Z:\\\(share.tag)" : "/media/\(d.user)/Mac/\(share.tag)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        Button { setShares((d.shares ?? []).filter { $0 != share.path }) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Stop sharing \(share.path)")
                            .accessibilityLabel("Stop sharing \(share.path)")
                    }
                }
                Button("Share a Folder…") { addFolders() }
            } header: {
                Text("Shared Folders")
            } footer: {
                Text("Only the folders here are shared, and \(d.name) has them as soon as they are. \(d.isWindows ? "File Explorer shows them in the drive Mac (Z:), in This PC" : "Files in Linux shows them in the drive Mac").")
            }
            Section {
                LabeledContent("Status", value: status)
                LabeledContent("Domain") { Text(d.domain).textSelection(.enabled) }
                LabeledContent("IP") { Text(d.address).monospacedDigit().textSelection(.enabled) }
                LabeledContent("User") { Text(d.user).textSelection(.enabled) }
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
    }

    @ViewBuilder var restartNote: some View {
        HStack {
            Text("\(desktop.name) takes changes when it restarts.")
            if changed, state == .running {
                Button("Restart Now") { model.restart(desktop); changed = false }.buttonStyle(.link)
            }
        }
    }

    private func setting<T>(_ key: WritableKeyPath<Desktop, T>) -> Binding<T> {
        Binding(get: { desktop[keyPath: key] }, set: {
            var d = desktop
            d[keyPath: key] = $0
            model.save(d)
            changed = true
        })
    }

    /// Not through `setting`: a desktop gets and loses folders while it runs.
    private func setShares(_ paths: [String]) {
        var d = desktop
        d.shares = paths.isEmpty ? nil : paths
        model.save(d)
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Folders to share with \(desktop.name)"
        guard panel.runModal() == .OK else { return }
        let had = desktop.shares ?? []
        setShares(had + panel.urls.map(\.path).filter { !had.contains($0) })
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
