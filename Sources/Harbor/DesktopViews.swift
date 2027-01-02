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
    @State private var page: URL?

    var body: some View {
        @Bindable var model = model
        let d = desktop, state = model.desktopState(d)
        let tabs: [DetailTab] = d.takesCommands ? [.screen, .settings, .terminal] : [.screen, .settings]
        Pages(open: model.desktopTab, tabs: tabs) { tab in
            switch tab {
            case .settings: DesktopSettings(desktop: d, state: state, page: page)
            case .terminal:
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
                SegmentedTabs(selection: $model.desktopTab, tabs: tabs)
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
                if let page {
                    Button { NSWorkspace.shared.open(page) } label: { Label("Open in Browser", systemImage: "safari") }.help("Open \(d.name)'s web page")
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
        // A server's page comes a while after its machine starts, or once its system is installed.
        .task(id: "\(d.name) \(d.address) \(state == .running)") {
            page = nil
            guard state == .running else { return }
            var wait = 3
            while !Task.isCancelled {
                let found = await Task.detached { Desktops.webPage(d) }.value
                if Task.isCancelled { return }
                page = found
                wait = found == nil ? min(wait * 2, 20) : 60
                try? await Task.sleep(for: .seconds(wait))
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
        if state.isOn, desktop.screen == false, !model.isBusy(desktop) {
            ContentUnavailableView {
                Label("\(desktop.name) has no screen", systemImage: "display")
            } description: {
                Text("It's turned off in Settings, under System.")
            } actions: {
                Button("Turn On and Restart") { model.turnOnScreen(desktop) }
            }
        } else if state.isOn, desktop.screen != false {
            DesktopScreen(desktop: desktop, allShortcuts: allShortcuts, controlling: !model.watching.contains(desktop.name),
                          onAgent: { model.watching.insert(desktop.name) }, onPaste: { model.paste($0, on: desktop) }, onGone: { model.scheduleRefresh() }) { window in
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
