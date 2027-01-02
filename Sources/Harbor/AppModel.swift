import Foundation
import HarborCore
import Observation
import SwiftUI

enum SidebarItem: String, Hashable, CaseIterable, Identifiable {
    case overview = "Overview"
    case containers = "Containers", volumes = "Volumes", images = "Images", builds = "Builds", networks = "Networks"
    case pods = "Pods", services = "Services"
    case machines = "Machines"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .containers: "shippingbox"
        case .volumes: "externaldrive"
        case .images: "square.stack.3d.up"
        case .builds: "hammer"
        case .networks: "point.3.connected.trianglepath.dotted"
        case .pods: "cube"
        case .services: "dot.radiowaves.left.and.right"
        case .machines: "desktopcomputer"
        }
    }
    /// Its icon's colour, in the sidebar and in Overview.
    var color: Color {
        switch self {
        case .overview: .gray
        case .containers: .blue
        case .volumes: .orange
        case .images: .purple
        case .builds: .brown
        case .networks: .green
        case .pods: .indigo
        case .services: .teal
        case .machines: .teal
        }
    }
    var feature: Feature? { Feature.allCases.first { $0.pages.contains(self) } }
}

extension Feature {
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .machines: "desktopcomputer"
        case .docker: "shippingbox"
        case .kubernetes: "helm"
        }
    }
    var color: Color {
        switch self {
        case .machines: .teal
        case .docker: .blue
        case .kubernetes: .indigo
        }
    }
    /// What its tab holds, in order.
    var pages: [SidebarItem] {
        switch self {
        case .machines: [.machines]
        case .docker: [.containers, .images, .volumes, .networks, .builds]
        case .kubernetes: [.pods, .services]
        }
    }
}

enum DetailTab: String, CaseIterable, Identifiable {
    case info = "Info", stats = "Stats", logs = "Logs", terminal = "Terminal", files = "Files", screen = "Screen", settings = "Settings"
    var id: String { rawValue }
    /// A container's tabs: only a desktop has a screen.
    static let container: [DetailTab] = [.info, .stats, .logs, .terminal, .files]
}

@MainActor
@Observable
final class AppModel {
    let engine = Engine.shared
    var containers: [ContainerView] = []
    var images: [ImageRow] = []
    var volumes: [VolumeRow] = []
    /// What each takes on disk, by name, read while the Volumes section is shown.
    var volumeSizes: [String: Int] = [:]
    var networks: [NetworkRow] = []
    /// BuildKit's build history, read while the Builds section is shown (nil until then).
    var builds: [BuildRow]?
    /// The Kubernetes cluster (nil when it's off), and its pods and services while the Kubernetes sections are shown.
    var kube: Kubernetes.Status?
    var pods: [PodRow] = []
    var services: [ServiceRow] = []
    /// The ports that answer HTTP, by container or service (`Harbor.readWebPorts`).
    var webPorts: [String: Int] = [:]
    /// What the Linux VM and the desktops take of this Mac's memory, in bytes.
    var memoryUsed = 0
    var loaded = false
    /// The containers and machines were read: they come seconds before the rest.
    var listed = false

    var section: SidebarItem? = .overview {
        didSet {
            if let section, let f = section.feature { lastPage[f] = section }
            if oldValue != section { Task { await refresh() } }
        }
    }
    /// The page each tab was left on, which it opens again.
    @ObservationIgnored private var lastPage: [Feature: SidebarItem] = [:]
    func open(_ f: Feature) { section = lastPage[f] ?? f.pages[0] }

    /// The tabs: their order, and which are on.
    var features = Features.saved {
        didSet {
            guard features != oldValue else { return }
            Features.saved = features
            if let f = section?.feature, !features.on.contains(f) { section = .overview }
        }
    }
    /// The pages that can be opened, as the View menu numbers them.
    var pages: [SidebarItem] { [.overview] + features.shown.flatMap(\.pages) }

    /// Turning one off also stops what nothing else needs.
    func turn(_ f: Feature, on: Bool) {
        guard features.on.contains(f) != on else { return }
        switch (f, on) {
        case (.machines, _):
            features.on.formSymmetricDifference([f])
        case (.docker, true):
            features.on.insert(f)
            if !vmEnabled { startService() }
        case (.docker, false):
            var without = features
            without.on.remove(f)
            if without.needsVM(linuxMachines: hasLinuxMachines) || stopService("Turn Docker off?") { features = without }
        case (.kubernetes, true):
            features.on.insert(f)
            setKubernetes(true)
        case (.kubernetes, false):
            if kube != nil, !confirm("Turn Kubernetes off?", "Its pods stop. What you deployed is kept, and comes back when you turn it on again.", "Turn Off") { return }
            features.on.remove(f)
            setKubernetes(false)
        }
    }

    /// Unknown counts as yes, until they're listed: their VM mustn't be stopped.
    private var hasLinuxMachines: Bool { vmEnabled && (!listed || !machines.isEmpty) }

    /// Why one that's off isn't off altogether, if so.
    func stillRuns(_ f: Feature) -> String? {
        guard !features.on.contains(f) else { return nil }
        switch f {
        case .machines:
            return runningMachines > 0 ? "Hidden. \(count(runningMachines, "machine")) still \(runningMachines == 1 ? "runs" : "run")." : nil
        case .docker:
            guard vmEnabled else { return nil }
            return "Hidden. It still runs\(features.on.contains(.kubernetes) ? ", as Kubernetes needs it" : hasLinuxMachines ? ", as your Linux machines need it" : "")."
        case .kubernetes:
            return nil
        }
    }
    /// Each list's selected rows: shift-, ⌘-click or drag over rows to select several.
    var selections: [SidebarItem: Set<String>] = [:]
    /// A list's selected row when exactly one is selected (what its detail pane shows).
    var selectedID: String? { get { single(.containers) } set { select(.containers, newValue) } }
    var selectedImage: String? { get { single(.images) } set { select(.images, newValue) } }
    var selectedVolume: String? { get { single(.volumes) } set { select(.volumes, newValue) } }
    var selectedNetwork: String? { get { single(.networks) } set { select(.networks, newValue) } }
    var selectedBuild: String? { get { single(.builds) } set { select(.builds, newValue) } }
    var selectedPod: String? { get { single(.pods) } set { select(.pods, newValue) } }
    var selectedService: String? { get { single(.services) } set { select(.services, newValue) } }

    private func single(_ list: SidebarItem) -> String? {
        let s = selections[list] ?? []
        return s.count == 1 ? s.first : nil
    }
    private func select(_ list: SidebarItem, _ id: String?) { selections[list] = id.map { [$0] } ?? [] }

    func selection(_ list: SidebarItem) -> Binding<Set<String>> {
        Binding { self.selections[list] ?? [] } set: { self.selections[list] = $0 }
    }

    /// What a context-menu action on row `id` applies to: the whole selection when the row is in it, else that row.
    func targets(_ list: SidebarItem, _ id: String) -> Set<String> {
        let s = selections[list] ?? []
        return s.contains(id) ? s : [id]
    }

    /// Drops deleted rows from a selection.
    func deselect(_ list: SidebarItem, _ id: String) { selections[list]?.remove(id) }
    var tab: DetailTab = .info
    /// The Terminal tab opens the Debug Shell instead of `docker exec`.
    var debugShell = false

    var serviceProblem: String?
    var daemonNote: String?
    var error: String?
    var busy: Set<String> = []

    /// A newer version of Harbor.
    var update: Updates.Update?
    /// What's next for it: Homebrew installs it, then Harbor restarts as it. Without Homebrew, its page opens.
    var updateStep: String { update?.installed == true ? "Restart" : Updates.homebrewed ? "Update" : "View" }
    /// Restarting would cut off what the app is in the middle of.
    var canUpdate: Bool { busy.isEmpty && desktopProgress.isEmpty }

    func takeUpdate() {
        guard let update else { return }
        if update.installed {
            do { try Updates.relaunch() } catch { self.error = String(describing: error); return }
            NSApp.terminate(nil)
        } else if Updates.homebrewed {
            act("update") {
                let installed = try await Updates.install()
                await MainActor.run { self.update = installed }
            }
        } else {
            NSWorkspace.shared.open(update.page)
        }
    }

    /// A deletion waiting for a yes; the main window asks.
    struct Deletion {
        let title: String, detail: String, button: String
        let run: @MainActor () -> Void
    }
    var deletion: Deletion?

    /// Asks before deleting `items`, which can't be undone. `detail` says what is lost.
    func confirmDelete<T>(_ items: [T], _ noun: String, name: (T) -> String, detail: String, _ delete: @escaping @MainActor (T) -> Void) {
        guard let first = items.first else { return }
        let what = items.count == 1 ? noun.capitalized : "\(items.count) \(noun.capitalized)s"
        deletion = Deletion(title: items.count == 1 ? "Delete \(name(first))?" : "Delete \(count(items.count, noun))?",
                            detail: detail, button: "Delete \(what)") { items.forEach(delete) }
    }
    func confirmDelete(_ cs: [ContainerView]) {
        let running = cs.contains(where: \.isRunning) ? (cs.count == 1 ? "It's running, and is stopped first. " : "Running ones are stopped first. ") : ""
        confirmDelete(cs, "container", name: \.name, detail: "\(running)Files outside volumes are lost. Volumes are kept.", remove)
    }
    func confirmDelete(_ ps: [PodRow]) {
        confirmDelete(ps, "pod", name: \.name, detail: "Pods owned by a deployment are recreated. Others are gone for good.", deletePod)
    }

    /// Counts Edit ▸ Search List: the list's search opens, or takes the keyboard again.
    var searches = 0
    var canSearch: Bool { ![nil, .overview, .networks, .machines].contains(section) }

    /// The container or machine the menu bar's Actions menu acts on: the one shown.
    var shown: ContainerView? {
        switch section {
        case .containers: selected
        case .machines: machines.first { $0.id == single(.machines) }
        default: nil
        }
    }

    var selected: ContainerView? { containers.first { $0.id == selectedID } }
    /// The VM runs; while it doesn't, `containers` is what was there before.
    var vmUp: Bool { serviceProblem == nil && !busy.contains("service") }
    /// Off while nothing that's turned on needs it, which isn't a problem to warn about.
    var vmEnabled = VM.enabled { didSet { VM.enabled = vmEnabled } }
    var vmDoing: String { doing["service"] ?? "Starting Linux VM…" }
    /// The VM runs but Docker in it doesn't answer: starting it does nothing, only a restart helps.
    var vmHangs: Bool { serviceProblem != nil && VM.isRunning }
    var vmStep: String { vmHangs ? "Restart…" : "Start" }
    var runningCount: Int { vmUp ? containers.filter { $0.isRunning && $0.machine == nil }.count : 0 }
    /// Desktops run in VMs of their own, also while they're being installed.
    var runningMachines: Int { (vmUp ? machines.filter(\.isRunning).count : 0) + desktops.filter { desktopState($0).isOn }.count }
    /// Linux machines: containers the Containers list leaves out.
    var machines: [ContainerView] { containers.filter { $0.machine != nil }.sorted { $0.name < $1.name } }

    /// Linux machines with a desktop, which run in VMs of their own, and what each is doing.
    /// The ones that are still being prepared show as `desktopProgress`.
    var desktops: [Desktop] = []
    private var desktopStates: [String: Desktops.State] = [:]
    /// What making a desktop is up to before its machine runs: "Downloading Ubuntu: 40%".
    var desktopProgress: [String: String] = [:]
    /// The logos of machines and desktops being made, by name.
    var pendingLogos: [String: String] = [:]
    /// The ones shown in windows of their own.
    var openDesktops: Set<String> = []
    /// The one whose window goes full screen when it opens.
    var fullScreenDesktop: String?
    /// Desktops this Mac's mouse and keyboard don't reach, to watch them: one is put here when an AI agent acts on it.
    var watching: Set<String> = []
    var desktopTab: DetailTab = .screen

    private var doing: [String: String] = [:]

    func desktopState(_ d: Desktop) -> Desktops.State { desktopStates[d.name] ?? .stopped }
    func isBusy(_ d: Desktop) -> Bool { busy.contains("desktop:\(d.name)") }
    /// What a busy desktop is being, if not started.
    func doing(_ d: Desktop) -> String? { doing["desktop:\(d.name)"] }

    private func refreshDesktops() async {
        let (list, states) = await Task.detached {
            let l = Desktops.list()
            return (l, Dictionary(uniqueKeysWithValues: l.map { ($0.name, Desktops.state($0)) }))
        }.value
        for name in desktopProgress.keys where states[name]?.isOn == true { desktopProgress[name] = nil }
        let ready = list.filter { desktopProgress[$0.name] == nil }
        if ready != desktops { desktops = ready }
        if states != desktopStates { desktopStates = states }
    }

    func start(_ d: Desktop) { act("desktop:\(d.name)") { try await Desktops.start(d) } }
    /// Saves its settings, which it takes when it next starts.
    func save(_ d: Desktop) {
        do { try Desktops.save(d) } catch { self.error = String(describing: error); return }
        if let k = desktops.firstIndex(where: { $0.name == d.name }) { desktops[k] = d }
        Task.detached { DriveHelper.forgetUnused() }
    }
    func stop(_ d: Desktop) { act("desktop:\(d.name)") { await Desktops.stop(d) } }
    func restart(_ d: Desktop) {
        act("desktop:\(d.name)") {
            await Desktops.stop(d)
            try await Desktops.start(d)
        }
    }
    /// Gives one without a screen its screen back, for which one that runs is restarted.
    func turnOnScreen(_ d: Desktop) {
        let runs = desktopState(d) == .running
        act("desktop:\(d.name)") {
            guard var now = Desktops.list().first(where: { $0.name == d.name }) else { return }
            now.screen = nil
            try Desktops.save(now)
            if runs { await Desktops.stop(now); try await Desktops.start(now) }
        }
    }
    /// Takes its ISO out, for which one that runs is restarted.
    func eject(_ d: Desktop) {
        let runs = desktopState(d) == .running
        act("desktop:\(d.name)") {
            if runs { await Desktops.stop(d) }
            try Desktops.eject(d)
            if runs { try await Desktops.start(d) }
        }
    }
    func move(_ disk: Desktops.Disk, of d: Desktop, to folder: URL?) {
        act("desktop:\(d.name)", "Moving its disk") { try Desktops.moveDisk(d.name, disk.id, to: folder) }
    }
    /// Types `line` where the keyboard goes on its screen, and shows that; whoever is there presses Return.
    func type(_ line: String, on d: Desktop) {
        desktopTab = .screen
        paste(line, on: d)
    }
    /// Types `text` on its screen, for a system that doesn't take the Mac's clipboard. One at a time: two would mix.
    func paste(_ text: String, on d: Desktop) {
        guard !typing else { return }
        typing = true
        Task {
            do { try await Task.detached { try DesktopControl(d).paste(text) }.value } catch { self.error = String(describing: error) }
            typing = false
        }
    }
    @ObservationIgnored private var typing = false
    func export(_ d: Desktop) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(d.name).\(Desktops.copyExtension)"
        panel.allowedContentTypes = [.init(filenameExtension: Desktops.copyExtension)!]  // importDesktop only takes these
        panel.message = "\(d.name) with its disk, to keep or to import in Harbor on another Mac. Whoever has the file can read what's on the disk."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        act("desktop:\(d.name)", "Exporting") { try await Desktops.export(d, to: url) }
    }
    func importDesktop() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: Desktops.copyExtension)!]
        panel.message = "Choose a machine that Harbor exported."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let base = url.deletingPathExtension().lastPathComponent.lowercased()
        // Its file's name, so that a second copy of one is a matter of naming the file.
        let name = Desktops.isValidName(base) ? base : nil
        act("import:\(url.path)") { try await Desktops.importCopy(url, name: name) }
    }
    func remove(_ d: Desktop) {
        deselect(.machines, "desktop:\(d.name)")
        act("desktop:\(d.name)", "Deleting") { try await Desktops.delete(d) }
    }

    func createDesktop(_ name: String, _ system: Desktops.System, password: String, memoryGiB: Int, diskGiB: Int, x86: Bool, gpu: Bool) {
        makeDesktop(name, logo: system.logo) {
            try await Desktops.create(name: name, system: system, user: Desktops.defaultUser, password: password, memoryGiB: memoryGiB, diskGiB: diskGiB, x86: x86, gpu: gpu, progress: $0)
        }
    }

    func createDesktop(_ name: String, iso: URL, memoryGiB: Int, diskGiB: Int, in folder: URL?, bridge: String?, autostart: Bool) {
        makeDesktop(name, logo: Desktops.ownISO.logo) {
            try await Desktops.create(name: name, iso: iso, memoryGiB: memoryGiB, diskGiB: diskGiB, in: folder, bridge: bridge, autostart: autostart, progress: $0)
        }
    }

    /// Makes a desktop, which takes minutes: its row shows how far it is, and its screen the installer.
    private func makeDesktop(_ name: String, logo: String, _ make: @escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> Void) {
        desktopProgress[name] = "Preparing"
        pendingLogos[name] = logo
        Task {
            // The installer says what it's doing in a file.
            let watch = Task {
                var shown = false
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    await refreshDesktops()
                    if !shown, desktopProgress[name] == nil {
                        shown = true
                        selections[.machines] = ["desktop:\(name)"]
                        desktopTab = .screen
                    }
                }
            }
            do {
                try await make { line in
                    Task { @MainActor in if self.desktopProgress[name] != nil { self.desktopProgress[name] = line } }
                }
            } catch { self.error = String(describing: error) }
            watch.cancel()
            desktopProgress[name] = nil
            await refreshDesktops()
        }
    }

    /// Whether `ref` came from a registry; only those get a logo looked up, so names of images built here stay on this Mac.
    func isPulled(_ ref: String, imageID: String? = nil) -> Bool {
        let key = Logos.key(ref)
        return images.contains { $0.pulled && ($0.id == imageID || $0.tags.contains { Logos.key($0) == key }) }
    }

    init() {
        // HARBOR_UI=section/name/tab opens a screen directly (used for screenshots).
        if let ui = ProcessInfo.processInfo.environment["HARBOR_UI"] {
            openSettingsOnLaunch = ui.hasPrefix("settings")
            let parts = ui.split(separator: "/").map(String.init)
            section = parts.first.flatMap { SidebarItem(rawValue: $0.capitalized) } ?? .containers
            pendingSelection = parts.count > 1 ? parts[1] : nil
            if parts.count > 2, let t = DetailTab(rawValue: parts[2].capitalized) { tab = t; desktopTab = t }
        }
        // Runs for the app's lifetime, not a window's: the menu bar menu stays current with every window closed.
        Task { await boot() }
        Task {
            while true {
                // Offline, what was found before stays.
                if let found = try? await Updates.check(), found != update { update = found }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    private var pendingSelection: String?
    var openSettingsOnLaunch = false

    /// Compose projects first, then standalone containers.
    var groups: (running: [ContainerGroup], stopped: [ContainerGroup]) {
        var byGroup: [String: [ContainerView]] = [:]
        var singles: [ContainerView] = []
        for c in containers where c.machine == nil {
            if let p = c.project { byGroup[p, default: []].append(c) } else { singles.append(c) }
        }
        var groups = byGroup.map { ContainerGroup(project: $0.key, containers: $0.value.sorted { $0.name < $1.name }) }
        groups.sort { $0.title < $1.title }
        groups += singles.sorted { $0.name < $1.name }.map { ContainerGroup(project: nil, containers: [$0]) }
        return (groups.filter(\.anyRunning), groups.filter { !$0.anyRunning })
    }

    /// buildx keeps each builder's layer cache in a `buildx_buildkit_<builder>_state` volume.
    static func isBuildKitCache(_ volume: String) -> Bool {
        volume.hasPrefix("buildx_buildkit_") && volume.hasSuffix("_state")
    }

    /// What the UI shows of a container; a refresh that doesn't change this isn't a change.
    static func signature(_ c: ContainerView) -> String {
        [c.id, c.name, c.state, c.statusText, c.ipAddress ?? "", c.image,
         c.portRows.joined(separator: ","), "\(c.mountRows.count)", "\(c.labels.count)", "\(c.webPort ?? 0)"]
            .joined(separator: "|")
    }

    private func boot() async {
        if Daemon.isSocketLive() {
            daemonNote = "Using the harbord already serving \(Harbor.socketPath)"
        } else {
            // The first start installs the Linux VM (about a minute); later starts take under a second.
            if VM.enabled { busy.insert("service") }
            Task.detached {
                do {
                    try await Daemon.run { name, starting, problem in
                        await MainActor.run {
                            if starting { self.busy.insert("desktop:\(name)") } else { self.busy.remove("desktop:\(name)") }
                            if let problem { self.error = problem }
                            self.scheduleRefresh()
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.busy.remove("service")
                        self.error = "Harbor could not start its Linux VM: \(error)"
                    }
                }
            }
        }
        // Docker events come in bursts (a `docker run` fires ~6); coalesce them into one container refresh.
        let events = engine.events()
        Task { for await _ in events { scheduleRefresh() } }
        // A window that comes back into view shows what changed meanwhile without waiting for the next round.
        Task {
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didChangeOcclusionStateNotification).map({ _ in }) where isSeen && loaded { await refresh(everything: isStale) }
        }
        while true {
            // Docker events drive refreshes; this catches what they don't (uptimes, health, pods) every 10 s, and
            // images, volumes and networks every 30 s while a window can be seen. Polling faster keeps the VM busy.
            await refresh(everything: isSeen && isStale)
            try? await Task.sleep(for: .seconds(10))
        }
    }

    private var refreshScheduled = false
    private var lastFullRefresh = Date.distantPast
    private var isStale: Bool { Date().timeIntervalSince(lastFullRefresh) > 30 }
    @ObservationIgnored private var lastSizes = Date.distantPast
    /// Whether any window can be seen. The menu bar's menu only shows containers and machines.
    private var isSeen: Bool { NSApp.occlusionState.contains(.visible) }

    func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            refreshScheduled = false
            await refresh()
        }
    }

    /// Reads what the UI shows. The engine also serves docker requests, so the app reads only what's on screen:
    /// containers always, and the visible resource section (all of them when `everything`).
    func refresh(everything: Bool = false) async {
        await refreshDesktops()
        let memory = await Task.detached { Int((([VM.sample()].compactMap { $0 }) + Desktops.samples().map(\.sample)).reduce(0) { $0 + Double($1.memory) }) }.value
        // In tenths of a gigabyte, as it's shown.
        if abs(memory - memoryUsed) > 50_000_000 { memoryUsed = memory }
        serviceProblem = await engine.serviceProblem()
        guard serviceProblem == nil else { return }
        if doing["service"] == nil { busy.remove("service") }  // one that is to stop still answers at first
        let all = everything || !loaded
        if all { lastFullRefresh = Date() }
        let page = isSeen ? section : nil  // one that nobody sees isn't read
        // Assign only real changes, without animation: replacing equal data made the list replay
        // its row-reload slide on every refresh.
        var quiet = Transaction()
        quiet.disablesAnimations = true
        // buildx's BuildKit builders are plumbing, and Kubernetes' containers show as pods (and its system ones in
        // the Kubernetes group): docker ps lists them, the app's container list doesn't.
        let web = Harbor.readWebPorts()
        if web != webPorts { webPorts = web }
        let c = try? await engine.containers().filter { !$0.name.hasPrefix("buildx_buildkit_") && !$0.isKubernetes && $0.labels["dev.harbor.debug"] == nil }
            .map { c in var c = c; c.webPort = web[c.id]; return c }
        if let c, c.map(Self.signature) != containers.map(Self.signature) {
            // One that started, stopped, came or went glides to its place, so the eye can follow it.
            let moved = loaded && Set(c.filter(\.isRunning).map(\.id)) != Set(containers.filter(\.isRunning).map(\.id))
            withTransaction(moved && Motion.move != nil ? Transaction(animation: Motion.move) : quiet) { containers = c }
        }
        if c != nil, !listed { listed = true }
        // Images and volumes' sizes take seconds to add up: containers don't wait for them, nor they for each other.
        let wantsImages = all || page == .images, wantsVolumes = all || page == .volumes
        async let images_ = wantsImages ? try? engine.imageRows() : nil
        async let volumes_ = wantsVolumes ? try? engine.volumeRows() : nil
        let i = await images_, v = await volumes_?.filter { !Self.isBuildKitCache($0.name) }
        let n = all || page == .networks ? try? await engine.networkRows() : nil
        // Read with the CLI in the VM (a process per read), so only while it's on screen.
        let b = page == .builds ? await Builds.list() : nil
        let showingKube = page == .pods || page == .services || (page == .overview || all) && (features.on.contains(.kubernetes) || !loaded)
        let k = all || showingKube ? await Kubernetes.status() : kube
        let running = k?.isRunning == true && showingKube && !busy.contains("kubernetes")
        let p = running ? await Kubernetes.pods() : nil
        let s = running ? await Kubernetes.services() : nil
        withTransaction(quiet) {
            if let i, i != images { images = i }
            if let v, v != volumes { volumes = v }
            if let n, n != networks { networks = n }
            if let b, b != builds { builds = b }
            if k != kube { kube = k }
            // Also one that hb or an earlier version turned on.
            if k != nil, !busy.contains("kubernetes"), !features.on.contains(.kubernetes) { features.on.insert(.kubernetes) }
            if k?.isRunning != true, !pods.isEmpty || !services.isEmpty { pods = []; services = [] }
            if let p, p != pods { pods = p }
            if let s, s != services { services = s }
        }
        loaded = true
        if let want = pendingSelection {
            pendingSelection = nil
            switch section {
            case .images: selectedImage = images.first { $0.tags.contains(want) || $0.name == want }?.id
            case .volumes: selectedVolume = want
            case .networks: selectedNetwork = want
            case .builds: selectedBuild = builds?.first { $0.id == want || $0.service == want }?.id
            case .pods: selectedPod = pods.first { $0.name == want }?.id
            case .services: selectedService = services.first { $0.name == want }?.id
            case .machines: selections[.machines] = Set(machines.filter { $0.name == want }.map(\.id) + desktops.filter { $0.name == want }.map { "desktop:\($0.name)" })
            default: selectedID = containers.first { $0.name == want }?.id
            }
        }
        if page == .volumes, everything || Date().timeIntervalSince(lastSizes) > 30 {
            lastSizes = Date()  // before it's read, so that Docker's events meanwhile don't start another
            if let sizes = try? await engine.volumeSizes(), sizes != volumeSizes { volumeSizes = sizes }
        }
    }

    /// Runs an action, shows its error, then refreshes.
    func act(_ key: String, _ doing: String? = nil, _ work: @escaping @Sendable () async throws -> Void) {
        busy.insert(key)
        self.doing[key] = doing
        Task {
            do { try await work() } catch { self.error = String(describing: error) }
            busy.remove(key)
            self.doing[key] = nil
            await refresh(everything: true)
        }
    }

    func start(_ c: ContainerView) { act(c.id) { [engine] in try await engine.start(c.id) } }
    func stop(_ c: ContainerView) { act(c.id) { [engine] in try await engine.stop(c.id) } }
    func restart(_ c: ContainerView) { act(c.id) { [engine] in try await engine.restart(c.id, timeout: nil) } }
    func remove(_ c: ContainerView) {
        deselect(.containers, c.id)
        act(c.id) { [engine] in try await engine.remove(c.id, force: true) }
    }

    /// Creates a machine (pulling its image the first time), then selects it.
    func createMachine(_ name: String, _ distro: Machines.Distro, x86: Bool) {
        pendingLogos[name] = distro.logo
        let asleep = !vmEnabled
        vmEnabled = true
        act("new-machine:\(name)") {
            if asleep { try await VM.start() }
            try await Machines.create(name: name, distro: distro, x86: x86)
            await MainActor.run { self.pendingSelection = name }
        }
    }

    /// A machine or a desktop, by name; a desktop has to be shut down.
    func renameMachine(_ name: String, to new: String) {
        guard new != name else { return }
        guard !containers.contains(where: { $0.name == new }), !desktops.contains(where: { $0.name == new }) else {
            error = "There is already a machine or container named \(new)."
            return
        }
        if let d = desktops.first(where: { $0.name == name }) {
            if selections[.machines]?.remove("desktop:\(name)") != nil { selections[.machines]?.insert("desktop:\(new)") }
            act("desktop:\(name)") { try await Desktops.rename(d, to: new) }
        } else if let m = machines.first(where: { $0.name == name }) {
            act(m.id) { try await Machines.rename(name, to: new) }
        }
    }

    func removeMachine(_ m: ContainerView) {
        deselect(.machines, m.id)
        act(m.id) {
            try await Machines.remove(m.name)
            try await Machines.deleteSnapshots(m.name)
            await MainActor.run {
                // Nothing else needed the VM.
                if !self.features.needsVM(linuxMachines: self.machines.contains { $0.id != m.id }) { self.stopService("Turn Docker off too?") }
            }
        }
    }

    func stopAll(_ g: ContainerGroup) { for c in g.containers where c.isRunning { stop(c) } }
    func startAll(_ g: ContainerGroup) { for c in g.containers where !c.isRunning { start(c) } }
    func removeAll(_ g: ContainerGroup) { for c in g.containers { remove(c) } }

    /// Starts the cluster (creating it the first time) or stops it, keeping its workloads.
    func setKubernetes(_ on: Bool) {
        let asleep = !vmEnabled
        if on { vmEnabled = true }
        act("kubernetes") {
            if on {
                if asleep { try await VM.start() }
                try await Kubernetes.enable()
            } else {
                try await Kubernetes.stop()
                await MainActor.run {
                    self.kube = nil  // not to be taken for one that was just turned on
                    if !self.features.needsVM(linuxMachines: self.hasLinuxMachines) { self.stopService("Turn Docker off too?") }
                }
            }
        }
    }

    /// Deletes the cluster and starts a fresh one.
    func resetKubernetes() {
        act("kubernetes") {
            try await Kubernetes.delete()
            try await Kubernetes.enable()
        }
    }

    func deletePod(_ p: PodRow) {
        deselect(.pods, p.id)
        act(p.id) { try await Kubernetes.deletePod(p) }
    }

    func startService() {
        guard !vmHangs else { confirmRestart(); return }
        vmEnabled = true
        act("service") { try await VM.start() }
    }

    /// Stops the Linux VM for as long as nothing needs it. False if containers run in it and are to stay.
    @discardableResult func stopService(_ title: String) -> Bool {
        let running = containers.filter { $0.isRunning && $0.machine == nil }.count
        if vmUp, running > 0 {
            guard confirm(title, "\(count(running, "container")) will stop. Your containers, images and volumes are kept.", "Turn Off") else { return false }
        }
        vmEnabled = false
        act("service", "Stopping the Linux VM…") { await VM.stop() }
        return true
    }

    /// Whether it restarts.
    @discardableResult func confirmRestart() -> Bool {
        guard confirm("Restart the Linux VM?", "Running containers stop, and those with a restart policy start again. Builds in progress are canceled.", "Restart") else { return false }
        restartVM()
        return true
    }

    /// Return cancels: a stray keystroke must not stop every container.
    private func confirm(_ title: String, _ text: String, _ action: String) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let button = alert.addButton(withTitle: action)
        button.keyEquivalent = ""
        button.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Restarts the Linux VM, applying the CPU and memory settings.
    func compressDisk() { act("service") { try await VM.compressDisk() } }

    func restartVM() {
        act("service", "Restarting Linux VM…") {
            await VM.stop()
            try await VM.start()
        }
    }
}

struct ContainerGroup: Identifiable {
    let project: String?
    let containers: [ContainerView]
    var id: String { project.map { "group:\($0)" } ?? containers[0].id }
    var title: String { project ?? containers[0].name }
    var anyRunning: Bool { containers.contains { $0.isRunning } }
}

struct HarborUIError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
