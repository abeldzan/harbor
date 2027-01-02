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
            CommandMenu("Actions") { ContainerCommands(model: model) }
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

        MenuBarExtra("Harbor", systemImage: "sailboat.fill", isInserted: $showMenuBarExtra) {
            HarborMenu().environment(model)
        }
    }
}

/// The VMs outlive Harbor, but not the Mac's session: macOS would kill them, and what they hadn't written yet is lost.
/// Nor if the app was moved or deleted meanwhile: macOS then can't tell whether it may leave anything running.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        let macIsEnding = Desktops.macIsEnding(NSAppleEventManager.shared().currentAppleEvent)
        guard macIsEnding || !FileManager.default.fileExists(atPath: Bundle.main.bundlePath) else { return .terminateNow }
        trace("\(macIsEnding ? "the Mac is shutting down, restarting or logging out" : "the app was moved or deleted"): shutting containers and desktops down")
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

    var sidebar: some View { Sidebar().navigationSplitViewColumnWidth(min: 205, ideal: 232, max: 300) }

    var content: some View {
        let section = model.section ?? .machines
        return Group {
            // What was in the VM before can't be used now. Machines has desktops too, which run without it.
            if !model.vmUp, section != .machines { LinuxVMDown(section: section) } else { list(section) }
        }
        .navigationSplitViewColumnWidth(min: 320, ideal: 370, max: 520)
        // Esc clears the selection, as in Finder.
        .onExitCommand { model.selections[section] = [] }
    }

    @ViewBuilder func list(_ section: SidebarItem) -> some View {
        switch section {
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

    var detailColumn: some View {
        detail
            // A detail column with no toolbar items of its own takes the list's (search, filter) to the window's trailing edge.
            .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }.sharedBackgroundVisibility(.hidden) }
    }

    @ViewBuilder var detail: some View {
        let section = model.section ?? .containers
        let count = model.selections[section]?.count ?? 0
        if section != .machines, !model.vmUp, !(model.vmHangs && count == 1) {
            Color.clear  // the list says why; one that is open stays while Docker hangs, as it may have a terminal
        } else if count > 1 {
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
            if let id = model.selectedPod, let p = model.pods.first(where: { $0.id == id }) { PodDetail(pod: p).id(id) } else { NoSelection(noun: "pod") }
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

/// A tab's switch, in the sidebar's menu and in Settings.
struct FeatureToggle<Title: View>: View {
    @Environment(AppModel.self) private var model
    let feature: Feature
    @ViewBuilder let title: () -> Title

    var body: some View {
        Toggle(isOn: .init(get: { model.features.on.contains(feature) }, set: { model.turn(feature, on: $0) }), label: title)
            .disabled(feature == .kubernetes && model.busy.contains("kubernetes") || feature != .machines && model.busy.contains("service"))
    }
}

extension FeatureToggle where Title == Text {
    init(feature: Feature) { self.init(feature: feature) { Text(feature.title) } }
}

/// In place of a list of what the Linux VM holds, while it's off, starting, or not answering.
struct LinuxVMDown: View {
    @Environment(AppModel.self) private var model
    let section: SidebarItem

    var body: some View {
        Group {
            if model.busy.contains("service") || model.busy.contains("kubernetes") {
                ContentUnavailableView {
                    Label(model.vmDoing, systemImage: "shippingbox")
                } description: {
                    VStack(spacing: 10) {
                        if model.vmEnabled { Text("The first start installs Docker in Harbor's Linux VM, which takes about a minute.") }
                        ProgressView().controlSize(.small)
                    }
                }
            } else {
                let hangs = model.vmHangs
                ContentUnavailableView {
                    Label(hangs ? "Docker isn't answering" : "The Linux VM isn't running", systemImage: hangs ? "exclamationmark.triangle" : "power")
                } description: {
                    Text(hangs ? "Harbor's Linux VM is running, but Docker in it doesn't respond. Restart it to see your \(section.rawValue.lowercased())."
                         : "\(section.feature == .kubernetes ? "Kubernetes" : "Docker") runs in it. Start it to see your \(section.rawValue.lowercased()).")
                } actions: {
                    Button(hangs ? "Restart Linux VM…" : "Start Linux VM") { model.startService() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle(section.rawValue)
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
                Text(model.vmDoing).font(.callout).lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else if model.serviceProblem != nil, model.vmEnabled || model.vmHangs {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(model.vmHangs ? "Linux VM is stuck" : "Linux VM stopped").font(.callout).lineLimit(2)
                Spacer(minLength: 4)
                Button(model.vmStep) { model.startService() }.controlSize(.small)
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

/// View ▸ every page of the tabs that are on, ⌘1 to ⌘9 in the sidebar's order.
struct SectionCommands: View {
    @FocusedValue(\.mainWindow) private var inMain
    let model: AppModel
    var body: some View {
        Divider()
        ForEach(Array(model.pages.enumerated()), id: \.element) { i, item in
            Button(item.rawValue) { model.section = item }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                .disabled(inMain == nil)
        }
        Divider()
    }
}

/// The Actions menu: what the toolbar and the tabs do, for the container or machine that is shown.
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
