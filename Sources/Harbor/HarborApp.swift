import AppKit
import HarborCore
import SwiftUI

@main
struct HarborApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    init() {
        // Running as a bare SwiftPM binary still gets a Dock icon and focus.
        NSApplication.shared.setActivationPolicy(.regular)
        signal(SIGPIPE, SIG_IGN)
    }

    var body: some Scene {
        WindowGroup("Harbor", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 1020, minHeight: 640)
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(before: .windowList) { OpenActivity() }
            CommandGroup(after: .pasteboard) { SearchCommand(model: model) }
            CommandGroup(after: .sidebar) { SectionCommands(model: model) }
            CommandMenu("Container") { ContainerCommands(model: model) }
        }

        WindowGroup("Logs", id: "project-logs", for: String.self) { $project in
            if let project { ProjectLogsView(project: project).environment(model).frame(minWidth: 640, minHeight: 300) }
        }
        .defaultSize(width: 980, height: 600)

        // A Linux desktop's screen in a window of its own; it can go full screen.
        WindowGroup("Linux", id: "desktop", for: String.self) { $name in
            if let name { DesktopWindow(name: name).environment(model).frame(minWidth: 640, minHeight: 400) }
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarStyle(.unifiedCompact)

        Window("Activity", id: "activity") {
            ActivityView().frame(minWidth: 640, minHeight: 300)
        }
        .defaultSize(width: 980, height: 480)

        Settings {
            SettingsView().environment(model)
        }

        MenuBarExtra("Harbor", systemImage: "shippingbox.fill", isInserted: $showMenuBarExtra) {
            HarborMenu().environment(model)
        }
    }
}

/// The VMs outlive Harbor, but not the Mac's session: macOS would kill them, and what they hadn't written yet is lost.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard Desktops.macIsEnding(NSAppleEventManager.shared().currentAppleEvent) else { return .terminateNow }
        trace("the Mac is shutting down, restarting or logging out: shutting containers and desktops down")
        // macOS waits 45 seconds for this, and then calls the restart off rather than killing anything.
        Task {
            async let containers: Void = VM.stop(forGood: true)
            await Desktops.stopAll()
            await containers
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            // The overview is a page of its own: no list beside it.
            if model.section == .overview {
                NavigationSplitView { sidebar } detail: { OverviewView() }
            } else {
                NavigationSplitView { sidebar } content: { content } detail: { detailColumn }
            }
        }
        .focusedSceneValue(\.mainWindow, true)
        .task {
            if model.openSettingsOnLaunch { openSettings() }
            // HARBOR_UI=activity or logs/<project> (screenshots).
            let ui = ProcessInfo.processInfo.environment["HARBOR_UI"] ?? ""
            if ui == "activity" { openWindow(id: "activity") }
            if ui.hasPrefix("desktop/") { openWindow(id: "desktop", value: String(ui.dropFirst(8))) }
            if ui.hasPrefix("logs/") { openWindow(id: "project-logs", value: String(ui.dropFirst(5))) }
        }
        .alert("Harbor", isPresented: .init(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
        .confirmationDialog(model.deletion?.title ?? "", isPresented: .init(get: { model.deletion != nil }, set: { if !$0 { model.deletion = nil } }),
                            presenting: model.deletion) { d in
            Button(d.button, role: .destructive) { d.run() }
        } message: { Text($0.detail) }
    }

    var sidebar: some View {
        @Bindable var model = model
        return List(selection: $model.section) {
            sidebarRow(.overview)
            Section("Docker") { ForEach([SidebarItem.containers, .volumes, .images, .builds, .networks], content: sidebarRow) }
            Section("Kubernetes") { ForEach([SidebarItem.pods, .services], content: sidebarRow) }
            Section("Linux & Windows") { sidebarRow(.machines, running: model.runningMachines) }
        }
        .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        .safeAreaInset(edge: .bottom, spacing: 0) { StatusFooter() }
    }

    func sidebarRow(_ item: SidebarItem) -> some View { sidebarRow(item, running: item == .containers ? model.runningCount : 0) }

    /// A section, and how many of its things run (nothing when none do).
    func sidebarRow(_ item: SidebarItem, running: Int) -> some View {
        Label { Text(item.rawValue) } icon: { Tile(symbol: item.symbol, color: item.color) }
            .badge(running)
            .help(running == 0 ? item.rawValue : "\(item.rawValue): \(running) running")
            .tag(item)
    }

    var content: some View {
        Group {
            switch model.section ?? .containers {
            case .overview, .containers: ContainersList()
            case .volumes: VolumesList()
            case .images: ImagesList()
            case .builds: BuildsList()
            case .networks: NetworksList()
            case .pods: PodsList()
            case .services: ServicesList()
            case .machines: MachinesList()
            }
        }
        .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 520)
        // Esc clears the selection, as in Finder.
        .onExitCommand { model.selections[model.section ?? .containers] = [] }
    }

    var detailColumn: some View {
        detail
            // A detail column with no toolbar items of its own takes the list's (search, filter) to the window's trailing edge.
            .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }.sharedBackgroundVisibility(.hidden) }
    }

    @ViewBuilder var detail: some View {
        let section = model.section ?? .containers
        let count = model.selections[section]?.count ?? 0
        if count > 1 {
            VStack(spacing: 14) {
                Text("\(count) \(section.rawValue) Selected").font(.title2).foregroundStyle(.secondary)
                if section == .containers {
                    let picked = model.containers.filter { model.selections[.containers]?.contains($0.id) == true }
                    HStack {
                        Button("Start") { picked.filter { !$0.isRunning }.forEach(model.start) }.disabled(picked.allSatisfy(\.isRunning))
                        Button("Stop") { picked.filter(\.isRunning).forEach(model.stop) }.disabled(!picked.contains(where: \.isRunning))
                        Button("Delete…", role: .destructive) { model.confirmDelete(picked) }.disabled(picked.isEmpty)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            single(section)
        }
    }

    @ViewBuilder func single(_ section: SidebarItem) -> some View {
        switch section {
        case .overview, .containers:
            if let c = model.selected {
                ContainerDetail(container: c).id(c.id)
            } else if let p = model.selectedKubePod {
                PodDetail(pod: p).id(p.id)
            } else {
                NoSelection(noun: "container")
            }
        case .images:
            if let i = model.images.first(where: { $0.id == model.selectedImage }) { ImageDetail(image: i) } else { NoSelection(noun: "image") }
        case .volumes:
            if let v = model.volumes.first(where: { $0.name == model.selectedVolume }) { VolumeDetail(volume: v) } else { NoSelection(noun: "volume") }
        case .builds:
            if let b = model.builds?.first(where: { $0.id == model.selectedBuild }) { BuildDetail(build: b) } else { NoSelection(noun: "build") }
        case .networks:
            if let n = model.networks.first(where: { $0.name == model.selectedNetwork }) { NetworkDetail(network: n) } else { NoSelection(noun: "network") }
        case .pods:
            if let id = model.selectedPod, let p = model.pods.first(where: { $0.id == id }) { PodDetail(pod: p) } else { NoSelection(noun: "pod") }
        case .services:
            if let id = model.selectedService, let s = model.services.first(where: { $0.id == id }) { ServiceDetail(service: s) } else { NoSelection(noun: "service") }
        case .machines:
            if let id = model.selections[.machines]?.first, let m = model.machines.first(where: { $0.id == id }) {
                ContainerDetail(container: m).id(m.id)
            } else if let id = model.selections[.machines]?.first, let d = model.desktops.first(where: { "desktop:\($0.name)" == id }) {
                DesktopDetail(desktop: d).id(id)
            } else {
                NoSelection(noun: "machine")
            }
        }
    }
}

struct NoSelection: View {
    let noun: String
    var body: some View {
        Text("No \(noun.capitalized) Selected")
            .font(.title2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown at the bottom of the sidebar only while the Linux VM starts, when it's down, or when Harbor has a new version.
struct StatusFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            Group {
                status
                if let update = model.update { row(update) }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        .animation(Motion.move, value: model.busy.contains("service"))
        .animation(Motion.move, value: model.serviceProblem == nil)
        .animation(Motion.move, value: model.update)
    }

    func row(_ update: Updates.Update) -> some View {
        HStack(spacing: 8) {
            if model.busy.contains("update") {
                ProgressView().controlSize(.small)
                Text("Updating to \(update.version)…").font(.callout).lineLimit(1)
                Spacer(minLength: 4)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Harbor \(update.version)").font(.callout).lineLimit(1)
                    Link("What's New", destination: update.page).font(.caption)
                }
                Spacer(minLength: 4)
                Button(model.updateStep) { model.takeUpdate() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!model.canUpdate)
                    .help(update.installed ? "Harbor quits and opens again. Containers keep running, but docker commands in progress are cut off." : "Harbor \(update.version) is available")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder var status: some View {
        if model.busy.contains("service") {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Starting Linux VM…").font(.callout).lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else if model.serviceProblem != nil {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Linux VM stopped").font(.callout).lineLimit(1)
                Spacer(minLength: 4)
                Button("Start") { model.startService() }.controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

extension FocusedValues {
    /// Set while the main window is the one in use. Its menu commands act on what it shows, so they're off in the others.
    @Entry var mainWindow: Bool?
}

struct SearchCommand: View {
    @FocusedValue(\.mainWindow) private var inMain
    let model: AppModel
    var body: some View {
        Divider()
        Button("Search List") { model.searches += 1 }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(inMain == nil || !model.canSearch)
    }
}

/// View ▸ the sidebar's sections, ⌘1 to ⌘9.
struct SectionCommands: View {
    @FocusedValue(\.mainWindow) private var inMain
    let model: AppModel
    var body: some View {
        Divider()
        ForEach(Array(SidebarItem.allCases.enumerated()), id: \.element) { i, item in
            Button(item.rawValue) { model.section = item }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                .disabled(inMain == nil)
        }
        Divider()
    }
}

/// The Container menu: what the toolbar and the tabs do, for the container or machine that is shown.
struct ContainerCommands: View {
    @FocusedValue(\.mainWindow) private var inMain
    let model: AppModel

    var body: some View {
        let c = inMain == nil ? nil : model.shown
        Group {
            Button(c?.isRunning == true ? "Stop" : "Start") { if let c { c.isRunning ? model.stop(c) : model.start(c) } }
            Button(c.map { "Restart \($0.name)" } ?? "Restart") { if let c { model.restart(c) } }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(c?.isRunning != true)
        }
        .disabled(c.map { model.busy.contains($0.id) } ?? true)
        Button("Open in Browser") { if let url = c?.webURL { NSWorkspace.shared.open(url) } }
            .keyboardShortcut("o", modifiers: [.command, .option])
            .disabled(c?.isRunning != true || c?.webURL == nil)
        Divider()
        ForEach(Array(DetailTab.container.enumerated()), id: \.element) { i, tab in
            Button("Show \(tab.rawValue)") { model.tab = tab }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .option])
                .disabled(c == nil)
        }
    }
}

/// Window ▸ Activity (⌥⌘A): every running container's CPU, memory and network in one table.
struct OpenActivity: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Activity") { openWindow(id: "activity") }.keyboardShortcut("a", modifiers: [.command, .option])
    }
}
