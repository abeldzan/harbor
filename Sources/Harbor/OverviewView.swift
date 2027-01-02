import AppKit
import Charts
import HarborCore
import SwiftUI

/// What Harbor is running, at a glance: what needs a look, and what each tab runs, in the sidebar's order.
struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage("overviewAgent") private var agent = Agent.claudeCode
    @AppStorage("overviewAgentOpen") private var agentOpen = false
    /// The tabs that show all of what runs.
    @State private var showAll: Set<Feature> = []
    /// Past this many, only the first ones show: hiding a row or two isn't worth a click.
    private static let few = 5, most = 7

    var body: some View {
        let troubles = troubles
        Form {
            Section {
                HStack(spacing: 16) {
                    DetailHeader(title: "Harbor", subtitle: status) { Boat(sailing: starting) }
                    Spacer(minLength: 0)
                    if up || model.runningMachines > 0 {
                        LoadMeters().transition(.opacity)
                    }
                    if model.serviceProblem != nil, !starting, model.vmEnabled || model.vmHangs {
                        Button(model.vmStep) { model.startService() }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                .animation(Motion.move, value: up)
            }
            if !troubles.isEmpty {
                Section("Needs Attention") {
                    ForEach(troubles.prefix(5)) { row($0) }
                    if troubles.count > 5 { Text("And \(troubles.count - 5) more").foregroundStyle(.secondary) }
                }
            }
            ForEach(model.features.shown) { section($0) }
            agents
        }
        .formStyle(.grouped)
        .navigationTitle("Overview")
    }

    /// What one tab runs, under its name, which opens it.
    func section(_ f: Feature) -> some View {
        let items = running(f), all = showAll.contains(f)
        return Section {
            ForEach(all || items.count <= Self.most ? items : Array(items.prefix(Self.few))) { row($0) }
            if items.count > Self.most {
                Button(all ? "Show Fewer" : "Show All \(items.count)") { withAnimation(Motion.move) { showAll.formSymmetricDifference([f]) } }
                    .buttonStyle(.link)
            }
            if items.isEmpty { Text(idle(f)).foregroundStyle(.secondary) }
        } header: {
            Button { model.open(f) } label: {
                HStack(spacing: 8) {
                    Text(f.title)
                    Spacer()
                    Text(rest(f)).fontWeight(.regular).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(RowLinkStyle())
            .help("Open \(f.title)")
        }
    }

    /// How many more there are that don't run.
    func rest(_ f: Feature) -> String {
        let stopped = switch f {
        case .machines: (up ? model.machines.count : 0) + model.desktops.count - model.runningMachines
        case .docker: up ? model.containers.filter { $0.machine == nil && !$0.isRunning }.count : 0
        case .kubernetes: 0
        }
        return stopped > 0 ? "\(stopped) stopped" : ""
    }

    func idle(_ f: Feature) -> String {
        switch f {
        case .machines: return model.desktops.isEmpty && (!up || model.machines.isEmpty) ? "No machines yet" : "No machine is running"
        case .docker: return up ? "No container is running" : starting || !model.loaded ? "Starting…" : "Not running"
        case .kubernetes: return model.busy.contains("kubernetes") || model.kube?.state == "starting" || !model.loaded ? "Starting…" : up && model.kube != nil ? "Nothing is deployed" : "Not running"
        }
    }

    // MARK: State

    var starting: Bool { model.busy.contains("service") }
    /// The VM answers, and what's in it is known.
    var up: Bool { model.listed && model.vmUp }

    var status: String {
        if starting { return model.vmDoing }
        if model.serviceProblem != nil { return model.vmHangs ? "The Linux VM isn't answering" : model.vmEnabled ? "The Linux VM is stopped" : machinesRun }
        guard model.listed else { return "Connecting…" }
        let on = model.features.on, pods = model.pods.filter { !$0.isSystem && $0.isHealthy }.count
        let counts = [on.contains(.machines) ? (model.runningMachines, "machine") : (0, ""), on.contains(.docker) ? (model.runningCount, "container") : (0, ""),
                      on.contains(.kubernetes) ? (pods, "pod") : (0, "")].filter { $0.0 > 0 }.map { count($0.0, $0.1) }
        return counts.isEmpty ? "Nothing is running" : "\(counts.formatted()) running"
    }

    /// Without the Linux VM, only desktops run.
    private var machinesRun: String { model.runningMachines == 0 ? "Nothing is running" : "\(count(model.runningMachines, "machine")) running" }

    /// The namespaces of the person's own pods, as the Pods section groups them.
    var namespaces: [(name: String, pods: [PodRow])] {
        Dictionary(grouping: model.pods.filter { !$0.isSystem }, by: \.namespace).map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
    }

    // MARK: Rows

    /// Something that runs, or that should and doesn't: where a click leads, and what can be done from here.
    struct Item: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: AnyView
        var warning = false
        var busy = false
        var pages: [Page] = []
        var logs: (@MainActor () -> Void)?
        var shell: (@MainActor () -> Void)?
        let show: @MainActor () -> Void
    }

    struct Page: Hashable {
        let name: String
        let url: URL
    }

    func running(_ f: Feature) -> [Item] {
        switch f {
        case .docker: up ? model.groups.running.map(item) : []
        case .machines: (up ? model.machines.filter(\.isRunning).map(item) : []) + model.desktops.filter { model.desktopState($0).isOn }.map(item)
        case .kubernetes: !up ? [] : namespaces.map { ns in
                let ready = ns.pods.filter(\.isHealthy).count
                return Item(id: "namespace:\(ns.name)", title: ns.name,
                            subtitle: ready == ns.pods.count ? count(ready, "pod") : "\(ready) of \(count(ns.pods.count, "pod")) ready",
                            icon: AnyView(StackedBadges(images: ns.pods.compactMap { $0.images.first.map { ($0, "") } }, symbol: SidebarItem.pods.symbol)),
                            pages: pages(ns.name)) { show(ns.pods.first { !$0.isHealthy } ?? ns.pods[0], .info) }
            }
        }
    }

    func item(_ m: ContainerView) -> Item {
        let system = Machines.distros.first { $0.id == m.machine }
        return Item(id: m.id, title: m.name, subtitle: "\(system?.name ?? m.image) · \(m.domain)",
                    icon: AnyView(ImageBadge(image: system?.logo ?? m.image, imageID: m.imageID, dot: .green, isSystem: system != nil)),
                    busy: model.busy.contains(m.id), pages: page(m), shell: { show(m, .terminal) }, show: { show(m, .info) })
    }

    func item(_ d: Desktop) -> Item {
        let state = model.desktopState(d)
        var doing = d.domain
        if case .installing(let stage) = state { doing = stage }
        return Item(id: "desktop:\(d.name)", title: d.name, subtitle: "\(d.systemName) · \(doing)", icon: AnyView(DesktopBadge(desktop: d, state: state)),
                    busy: model.isBusy(d)) {
            model.section = .machines
            model.selections[.machines] = ["desktop:\(d.name)"]
        }
    }

    /// A Compose project, or a container on its own.
    func item(_ g: ContainerGroup) -> Item {
        let on = g.containers.filter(\.isRunning)
        guard let project = g.project else {
            let c = g.containers[0]
            return Item(id: c.id, title: c.name, subtitle: c.image,
                           icon: AnyView(ImageBadge(image: c.image, imageID: c.imageID, dim: !c.isRunning, dot: c.dot)),
                           busy: model.busy.contains(c.id), pages: page(c), logs: { show(c, .logs) }, show: { show(c, .info) })
        }
        let all = count(g.containers.count, "container")
        let state = on.isEmpty ? "\(all), stopped" : on.count == g.containers.count ? all : "\(on.count) of \(all) running"
        return Item(id: g.id, title: project, subtitle: "Compose · \(state)",
                        icon: AnyView(StackedBadges(images: g.containers.map { ($0.image, $0.imageID) }, dim: on.isEmpty)),
                        busy: g.containers.contains { model.busy.contains($0.id) },
                        // Copies of a scaled service share a name.
                        pages: on.flatMap(page).reduce(into: []) { if !$0.contains($1) { $0.append($1) } },
                        logs: { openWindow(id: "project-logs", value: project) }, show: { show(on.first ?? g.containers[0], .info) })
    }

    /// What isn't as it should be now. Code 137 is left out: it's also what Stop leaves in a program that ignores SIGTERM.
    /// A container that failed hours ago isn't news, and a new pod takes a moment to be ready.
    var troubles: [Item] {
        guard up else { return [] }
        let on = model.features.on
        let containers = !on.contains(.docker) ? [] : model.containers.filter { c in
            c.isRunning ? c.dot == .orange : c.failed && c.exitCode != 137 && ["second", "minute"].contains { c.statusText.contains($0) }
        }.map { c in
            Item(id: "trouble:\(c.id)", title: c.name,
                 subtitle: c.state == "restarting" ? "Keeps restarting" : c.isRunning ? "Its health check fails" : c.statusText.replacing("Exited (\(c.exitCode))", with: "Exited with code \(c.exitCode),"),
                 icon: AnyView(ImageBadge(image: c.image, imageID: c.imageID, dim: !c.isRunning, dot: c.dot)), warning: true, logs: { show(c, .logs) }) { show(c, .info) }
        }
        let pods = !on.contains(.kubernetes) ? [] : model.pods.filter { !$0.isHealthy && ($0.created ?? .distantPast).timeIntervalSinceNow < -60 }.map { p in
            Item(id: "trouble:\(p.id)", title: p.name, subtitle: "\(p.namespace) · \(p.status == "Running" ? "\(p.ready) ready" : p.status)",
                 icon: AnyView(ImageBadge(image: p.images.first ?? "", dot: .orange, symbol: SidebarItem.pods.symbol)), warning: true, logs: { show(p, .logs) }) { show(p, .info) }
        }
        return containers + pods
    }

    /// Its web page, when it was found to answer HTTP: a database has none.
    func page(_ c: ContainerView) -> [Page] { c.isRunning && c.webPort != nil ? c.webURL.map { [Page(name: c.service ?? c.name, url: $0)] } ?? [] : [] }

    /// The web pages of a namespace's services: each one's first address that answers HTTP. One that's only known to use
    /// port 443 is more often a webhook than a page.
    func pages(_ namespace: String) -> [Page] {
        model.services.filter { $0.namespace == namespace && !$0.isSystem }.compactMap { s in
            s.urls(webPorts: model.webPorts).flatMap(\.urls).first { $0.hasPrefix("http") && !$0.hasSuffix(":443") }.flatMap(URL.init).map { Page(name: s.name, url: $0) }
        }
    }

    func show(_ c: ContainerView, _ tab: DetailTab) {
        let list: SidebarItem = c.machine == nil ? .containers : .machines
        model.selections[list] = [c.id]
        model.tab = tab
        model.section = list
    }

    func show(_ p: PodRow, _ tab: DetailTab) {
        model.selectedPod = p.id
        model.tab = tab
        model.section = .pods
    }

    func row(_ i: Item) -> some View {
        HStack(spacing: 8) {
            Button(action: i.show) {
                HStack(spacing: 14) {
                    i.icon.frame(width: Metrics.rowIcon, height: Metrics.rowIcon, alignment: .leading)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(i.title).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 4) {
                            if i.warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Warning") }
                            Text(i.subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        .font(.subheadline)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(RowLinkStyle())
            .help("Show \(i.title)")
            if i.busy { ProgressView().controlSize(.small) }
            if let shell = i.shell { RowAction("terminal", "Open a shell in \(i.title)", action: shell) }
            if let logs = i.logs { RowAction("text.alignleft", "Show \(i.title)'s logs", action: logs) }
            if i.pages.count == 1 {
                Button("Open") { NSWorkspace.shared.open(i.pages[0].url) }
                    .help(i.pages[0].url.absoluteString).accessibilityLabel("Open \(i.title) in Browser")
            } else if !i.pages.isEmpty {
                Menu("Open") { ForEach(i.pages, id: \.self) { p in Button(p.name) { NSWorkspace.shared.open(p.url) }.help(p.url.absoluteString) } }
                    .fixedSize().help("Open one of \(i.title)'s \(i.pages.count) web pages").accessibilityLabel("Open a page of \(i.title)")
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Agents

    /// Set up once: a line, with the rest a click away.
    var agents: some View {
        let hb = Daemon.hbPath, prompt = prompt(hb)
        return Section {
            HStack(spacing: 8) {
                Button { withAnimation(Motion.move) { agentOpen.toggle() } } label: {
                    HStack(spacing: 14) {
                        Tile(symbol: "sparkles", color: .cyan, size: Metrics.rowIcon)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Use Harbor from an AI agent")
                            Text("Paste the prompt into Claude Code, Codex or another, and it sets itself up.").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).rotationEffect(.degrees(agentOpen ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowLinkStyle())
                .accessibilityValue(agentOpen ? "Expanded" : "Collapsed")
                CopyButton(text: prompt, title: "Copy Prompt").fixedSize()
            }
            .padding(.vertical, 2)
            if agentOpen {
                Text(prompt).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Or add it yourself", selection: $agent) {
                        ForEach(Agent.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(agent.place).foregroundStyle(.secondary)
                    CommandBox(text: agent.setup(hb), copyLabel: "Copy", monospaced: true)
                }
                .padding(.vertical, 4)
            }
        } footer: {
            if agentOpen {
                Text("Agents get Harbor's tools: list, run, logs, machines, snapshots and desktops' screens. A machine has your Mac's /Users, so a command an agent runs there can change your files.\(Daemon.hbInstalled ? "" : " Install the hb command in Settings ▸ General, so these keep working if Harbor moves.")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    func prompt(_ hb: String) -> String {
        """
        Set up Harbor for yourself. Harbor runs Docker, Kubernetes, Linux machines and desktops on this Mac, and its \
        command is \(hb). Add an MCP server named harbor to your own configuration, for all my projects, that runs \
        `\(hb) mcp` over stdio. Its guide tool says how to use the others. Then check that \
        it works: run `\(hb) ls` and tell me what's running.
        """
    }
}

/// The Linux VM's CPU over the last minutes and its memory; a click opens Activity, which says what uses them.
private struct LoadMeters: View {
    @Environment(\.openWindow) private var openWindow
    @State private var history: [Point] = []
    @State private var last: [String: StatsSample] = [:]

    struct Point: Identifiable {
        let id: Int
        let cpu: Double
    }
    private static let kept = 40

    var body: some View {
        Button { openWindow(id: "activity") } label: {
            HStack(spacing: 20) {
                meter("CPU", history.last.map { $0.cpu.formatted(.percent.precision(.fractionLength(0))) }) {
                    Chart(history) { p in
                        AreaMark(x: .value("Time", p.id), y: .value("CPU", p.cpu)).foregroundStyle(Color.accentColor.opacity(0.2).gradient)
                        LineMark(x: .value("Time", p.id), y: .value("CPU", p.cpu)).foregroundStyle(Color.accentColor)
                    }
                    .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
                    .chartXScale(domain: ((history.last?.id ?? 0) - Self.kept + 1)...max(1, history.last?.id ?? 0))
                    // Small use still shows, without an idle VM's noise looking like work.
                    .chartYScale(domain: 0...max(0.2, history.map(\.cpu).max() ?? 0))
                }
                let used = last.values.reduce(0) { $0 + Double($1.memory) }, mac = Double(ProcessInfo.processInfo.physicalMemory)
                meter("Memory", last.isEmpty ? nil : "\(gigabytes(used)) of \(gigabytes(mac)) GB") {
                    let share = min(1, used / mac)
                    ProgressView(value: share).tint(share > 0.9 ? .orange : .accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RowLinkStyle())
        .help("What the Linux VM and the desktops use of this Mac's CPU and memory together. Click for each one's share.")
        .accessibilityHint("Opens Activity")
        .task { await poll() }
    }

    func meter(_ title: String, _ value: String?, @ViewBuilder _ mark: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(value ?? "—").monospacedDigit()  // not animated: rolling digits cost more CPU than the reading
            }
            .font(.caption)
            .lineLimit(1)
            mark().frame(height: 22).accessibilityHidden(true)
        }
        .frame(width: 130)
    }

    func gigabytes(_ n: Double) -> String { (n / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1))) }

    /// Every 3 s while the window can be seen.
    func poll() async {
        while !Task.isCancelled {
            if NSApp.occlusionState.contains(.visible) {
                let now = await Task.detached {
                    Dictionary(uniqueKeysWithValues: (VM.sample().map { [("", $0)] } ?? []) + Desktops.samples().map { ($0.desktop.name, $0.sample) })
                }.value
                let cpu = now.reduce(0) { sum, vm in sum + (last[vm.key].map { vm.value.rate(\.cpuUsec, since: $0) } ?? 0) } / 1_000_000
                if !last.isEmpty { history = (history + [Point(id: (history.last?.id ?? 0) + 1, cpu: min(1, cpu / Double(ProcessInfo.processInfo.activeProcessorCount)))]).suffix(Self.kept) }
                last = now
            }
            try? await Task.sleep(for: .seconds(history.isEmpty ? 1 : 3))
        }
    }
}

/// The agents with a known way to add an MCP server, and the rest (their MCP settings file).
enum Agent: String, CaseIterable, Identifiable {
    case claudeCode = "Claude Code", codex = "Codex", vsCode = "VS Code", other = "Cursor and others"
    var id: String { rawValue }

    var place: String {
        switch self {
        case .claudeCode: "In Terminal. Every project gets Harbor's tools and its skill."
        case .codex: "In Terminal."
        case .vsCode: "In Terminal. VS Code adds it to your profile."
        case .other: "In the agent's MCP settings, such as Cursor's ~/.cursor/mcp.json."
        }
    }

    func setup(_ hb: String) -> String {
        switch self {
        case .claudeCode: "claude mcp add -s user harbor -- \(hb) mcp"
        case .codex: "codex mcp add harbor -- \(hb) mcp"
        case .vsCode: #"code --add-mcp '{"name":"harbor","type":"stdio","command":"\#(hb)","args":["mcp"]}'"#
        case .other: #"{ "mcpServers": { "harbor": { "command": "\#(hb)", "args": ["mcp"] } } }"#
        }
    }
}

/// Text to paste somewhere else, selectable, with a Copy button.
struct CommandBox: View {
    let text: String
    let copyLabel: String
    let monospaced: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(text)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            CopyButton(text: text, title: copyLabel).fixedSize()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.6)))
    }
}

/// The app's icon, a boat: it rides the swell while the Linux VM starts, and comes to rest once it runs.
private struct Boat: View {
    let sailing: Bool
    @State private var swell = 0.0

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable()
            .rotationEffect(.degrees(swell * 4), anchor: .bottom)
            .offset(y: abs(swell) * -1.5)
            .onChange(of: sailing, initial: true) {
                if sailing, Motion.move != nil {
                    swell = -1
                    withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { swell = 1 }
                } else if swell != 0 {
                    withAnimation(.smooth(duration: 0.8)) { swell = 0 }
                }
            }
            .accessibilityHidden(true)
    }
}
