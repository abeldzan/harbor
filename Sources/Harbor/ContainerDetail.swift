import AppKit
import Charts
import HarborCore
import SwiftUI

struct ContainerDetail: View {
    @Environment(AppModel.self) private var model
    let container: ContainerView

    var body: some View {
        @Bindable var model = model
        Pages(open: model.tab, tabs: DetailTab.container) { tab in
            switch tab {
            case .info: InfoView(c: container)
            case .files:
                if container.isRunning {
                    FilesView(root: .container(container.id), title: container.name)
                } else {
                    stoppedState("Files", "Start \(container.name) to browse its files.")
                }
            case .stats: StatsView(c: container)
            case .logs: LogsView(c: container)
            case .terminal:
                if container.isRunning, container.machine != nil {
                    MachineTerminal(machine: container)
                        .padding(.leading, 8)
                        .padding(.top, 4)
                        .background(Color(nsColor: .textBackgroundColor))
                } else if container.isRunning {
                    VStack(spacing: 0) {
                        Picker("Shell", selection: $model.debugShell) {
                            Text("Shell").tag(false)
                            Text("Debug Shell").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .help("Debug Shell: curl, vim, strace, tcpdump and more beside the container, even one without a shell")
                        .padding(8)
                        Divider()
                        Shells(container: container, debug: model.debugShell)
                            .padding(.leading, 8)
                            .padding(.top, 4)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                } else {
                    stoppedState("Terminal", "Start \(container.name) to open a shell in it.")
                }
            case .screen, .settings: EmptyView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                SegmentedTabs(selection: $model.tab)
            }
            ToolbarItemGroup {
                let c = container
                if model.busy.contains(c.id) {
                    ProgressView().controlSize(.small)
                } else if c.isRunning {
                    Button { model.stop(c) } label: { Label("Stop", systemImage: "stop.fill") }.help("Stop \(c.name)")
                    Button { model.restart(c) } label: { Label("Restart", systemImage: "arrow.clockwise") }.help("Restart \(c.name)")
                } else {
                    Button { model.start(c) } label: { Label("Start", systemImage: "play.fill") }.help("Start \(c.name)")
                }
                if c.isRunning, let url = c.webURL {
                    Button { NSWorkspace.shared.open(url) } label: { Label("Open in Browser", systemImage: "safari") }
                        .help("Open \(c.domain)")
                }
            }
        }
    }

    func stoppedState(_ title: String, _ hint: String) -> some View {
        ContentUnavailableView {
            Label("\(container.name) is stopped", systemImage: "stop.circle")
        } description: {
            Text(hint)
        } actions: {
            Button("Start") { model.start(container) }
        }
    }
}

/// A container's two shells, each kept while the other is open.
private struct Shells: View {
    @Environment(\.isOpenPage) private var isOpen
    let container: ContainerView
    let debug: Bool

    var body: some View {
        Pages(open: debug, tabs: [false, true]) { debug in
            Group {
                if debug {
                    DebugTerminal(containerID: container.id, name: container.name)
                } else {
                    ContainerTerminal(containerID: container.id, name: container.name)
                }
            }
            .environment(\.isOpenPage, isOpen && debug == self.debug)
        }
    }
}

// MARK: Info

struct InfoView: View {
    let c: ContainerView

    var body: some View {
        Form {
            Section {
                DetailHeader(title: c.name, subtitle: c.image) {
                    let system = Machines.distros.first { $0.id == c.machine }
                    ImageBadge(image: system?.logo ?? c.image, imageID: c.imageID, size: Metrics.headerIcon, dim: !c.isRunning, isSystem: system != nil)
                }
            }
            Section {
                LabeledContent("Status") {
                    // Ticks on its own; the model only republishes containers when something real changes.
                    TimelineView(.periodic(from: .now, by: 15)) { _ in Text(c.statusText) }
                }
                LabeledContent("ID") { Text(c.shortID).monospaced().textSelection(.enabled).copyable(c.id) }
                if let arch = c.architecture {
                    LabeledContent("Architecture", value: c.isEmulated ? "\(arch), emulated (slower than native)" : arch)
                }
            }
            Section {
                LabeledContent(c.customDomains.isEmpty ? "Domain" : "Domains") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Group {
                            if c.isRunning, let url = c.webURL { Link(c.domain, destination: url) } else { Text(c.domain).foregroundStyle(.secondary) }
                        }
                        .copyable(c.domain)
                        ForEach(c.customDomains, id: \.name) { d in
                            if c.isRunning, let url = URL(string: "http://\(d.name)") { Link(d.name, destination: url) } else { Text(d.name).foregroundStyle(.secondary) }
                        }
                    }
                }
                LabeledContent("IP") {
                    if c.isRunning, let ip = c.ipAddress { Text(ip).monospacedDigit().textSelection(.enabled).copyable(ip) } else { Text("Not running") }
                }
            }
            if !c.endpoints.isEmpty {
                Section {
                    ForEach(c.endpoints, id: \.port) { e in
                        LabeledContent {
                            VStack(alignment: .trailing, spacing: 4) {
                                ForEach(c.addresses(e), id: \.self) { AddressRow(address: $0, web: e.proto == "tcp" && c.isRunning) }
                            }
                        } label: {
                            Text(verbatim: "\(e.port)").monospacedDigit()
                            Text(e.hostPorts.isEmpty ? e.proto.uppercased() : "\(e.proto.uppercased()) · published")
                        }
                    }
                } header: {
                    Text("Ports")
                } footer: {
                    Text("The domain reaches every port of the container; localhost reaches published ports.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !c.mountRows.isEmpty {
                Section("Mounts") {
                    ForEach(c.mountRows, id: \.self) { m in
                        LabeledContent {
                            Text(m.destination).textSelection(.enabled)
                        } label: {
                            Label {
                                Text(m.source).lineLimit(1).truncationMode(.head)
                                    .foregroundStyle(m.isVolume ? Color.accentColor : .primary)
                            } icon: {
                                Image(systemName: m.isVolume ? "externaldrive" : m.source == "tmpfs" ? "memorychip" : "folder")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            LabelsSection(labels: c.labels)
        }
        .formStyle(.grouped)
    }
}

// MARK: Stats

struct StatPoint: Identifiable {
    let time: Date
    let cpu: Double
    let memoryMiB: Double
    var id: Date { time }
}

struct StatsView: View {
    @Environment(\.isOpenPage) private var isOpen
    let c: ContainerView
    @State private var points: [StatPoint] = []
    @State private var last: StatsSample?

    var body: some View {
        if !c.isRunning {
            ContentUnavailableView("\(c.name) is stopped", systemImage: "chart.xyaxis.line", description: Text("Stats appear while the container runs."))
        } else {
            Form {
                Section {
                    LabeledContent("CPU") { Text(points.last.map { String(format: "%.1f%%", $0.cpu) } ?? "Measuring…").monospacedDigit().contentTransition(.numericText()).eased(points.last?.cpu) }
                    LabeledContent("Memory") { Text(last.map { "\(memory($0.memory)) of \(memory($0.memoryLimit))" } ?? "—").monospacedDigit().contentTransition(.numericText()).eased(last?.memory) }
                    LabeledContent("Network") { Text(last.map { "↓ \(memory($0.rx))   ↑ \(memory($0.tx))" } ?? "—").monospacedDigit() }
                    LabeledContent("Processes") { Text(last.map { "\($0.processes)" } ?? "—").monospacedDigit() }
                }
                Section("CPU") { chart(\.cpu, unit: "%", color: .accentColor, atLeast: 5) }
                Section("Memory") { chart(\.memoryMiB, unit: "MiB", color: .teal, atLeast: 16) }
            }
            .formStyle(.grouped)
            .task(id: isOpen) { if isOpen { await poll() } }
        }
    }

    @ViewBuilder func chart(_ value: KeyPath<StatPoint, Double>, unit: String, color: Color, atLeast: Double) -> some View {
        if points.count < 2 {
            Text("Collecting samples…").font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 130)
        } else {
            Chart(points) { p in
                AreaMark(x: .value("Time", p.time), y: .value(unit, p[keyPath: value]))
                    .foregroundStyle(color.opacity(0.18).gradient)
                    .interpolationMethod(.monotone)
                LineMark(x: .value("Time", p.time), y: .value(unit, p[keyPath: value]))
                    .foregroundStyle(color)
                    .interpolationMethod(.monotone)
            }
            .chartYAxis { AxisMarks(position: .leading) { v in
                AxisGridLine()
                AxisValueLabel { if let d = v.as(Double.self) { Text("\(d.formatted(.number.precision(.fractionLength(0...1)))) \(unit)") } }
            } }
            .chartXAxis { AxisMarks(values: .stride(by: .second, count: 30)) { _ in AxisGridLine() } }
            // An idle container would otherwise get an axis of 0, 0, 0, 0.
            .chartYScale(domain: 0...max(atLeast, points.map { $0[keyPath: value] }.max() ?? 0))
            .frame(maxWidth: .infinity, minHeight: 130, maxHeight: 130)
            .padding(.vertical, 6)
        }
    }

    func poll() async {
        while !Task.isCancelled {
            if NSApp.occlusionState.contains(.visible), let s = try? await Engine.shared.sample(c) {
                if let p = last {
                    points.append(StatPoint(time: s.time, cpu: s.rate(\.cpuUsec, since: p) / 10_000, memoryMiB: Double(s.memory) / 1_048_576))
                    if points.count > 120 { points.removeFirst(points.count - 120) }
                }
                last = s
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func memory(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .memory) }
}

// MARK: Logs

struct LogLine: Identifiable {
    let id: Int
    let time: Date?
    let stderr: Bool
    let text: String
    /// The Compose service it came from, in a project's combined log.
    var source: String? = nil
}

struct LogsView: View {
    enum Source { case container(ContainerView), pod(PodRow) }
    let source: Source
    init(c: ContainerView) { source = .container(c) }
    init(pod: PodRow) { source = .pod(pod) }
    var sourceID: String {
        switch source {
        case .container(let c): c.id
        case .pod(let p): p.id
        }
    }
    var sourceName: String {
        switch source {
        case .container(let c): c.name
        case .pod(let p): p.name
        }
    }
    @State private var lines: [LogLine] = []
    @State private var loaded = false
    @State private var search = ""
    @State private var follow = true
    @State private var showTimes = true
    @State private var cleared = 0
    @State private var starts = 0
    @State private var next = 0
    /// The time of the last line read, shown or cleared.
    @State private var seen: Date?
    @AppStorage(FontPrefs.Key.logsFamily) private var fontFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.logsSize) private var fontSize = FontPrefs.defaultLogsSize
    @AppStorage(FontPrefs.Key.logsSpacing) private var lineSpacing = FontPrefs.defaultLineSpacing
    /// Changes whenever the rendered text must be rebuilt rather than appended to.
    var generation: Int { search.hashValue ^ (showTimes ? 1 : 0) ^ (cleared << 1) }

    var body: some View {
        VStack(spacing: 0) {
            LogTextView(
                lines: visible, showTimes: showTimes, follow: $follow, generation: generation,
                font: FontPrefs.font(fontFamily, fontSize), lineSpacing: lineSpacing)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay { emptyState }
            Divider()
            // A filter bar under the text, like Xcode's console, keeps the window toolbar for the container itself.
            HStack(spacing: 6) {
                SearchField(text: $search, prompt: "Filter", small: true).frame(maxWidth: 240)
                Spacer()
                if lines.contains(where: { $0.time != nil }) {
                    Toggle(isOn: $showTimes) { Label("Timestamps", systemImage: "clock") }.help("Show timestamps")
                }
                Toggle(isOn: $follow) { Label("Follow", systemImage: "arrow.down.to.line") }.help("Scroll to new output as it arrives. Scrolling up turns it off, back to the end turns it on.")
                Button {
                    lines = []
                    cleared += 1
                } label: { Label("Clear", systemImage: "trash") }
                    .help("Clear the view (the logs are kept)")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .padding(.horizontal, 8)
            .frame(height: 30)
        }
        .task(id: "\(sourceID) \(starts)") { await tail() }
        // Not at once: it would show for an instant before the first lines.
        .task {
            try? await Task.sleep(for: .seconds(0.6))
            loaded = true
        }
        // The log starts again when the container does. When it stops, what's shown stays.
        .onChange(of: isRunning) { if isRunning { starts += 1 } }
    }

    var isRunning: Bool { if case .container(let c) = source { c.isRunning } else { true } }

    @ViewBuilder var emptyState: some View {
        if loaded && lines.isEmpty {
            ContentUnavailableView(
                "No output yet", systemImage: "text.alignleft",
                description: Text("\(sourceName) hasn't written anything to stdout or stderr. New lines appear here as they arrive."))
        } else if !lines.isEmpty && visible.isEmpty {
            ContentUnavailableView.search(text: search)
        }
    }

    var visible: [LogLine] { search.isEmpty ? lines : lines.filter { $0.text.localizedCaseInsensitiveContains(search) } }

    func append(_ new: [LogLine]) {
        lines += new
        // More while someone reads up in it. A thousand go at a time, since each trim makes the text anew.
        let keep = follow ? 5000 : 20000
        if lines.count > keep + 1000 {
            lines.removeFirst(lines.count - keep)
            cleared += 1
        }
    }

    /// Docker's log stream (stream + timestamp per line); it ends when the container stops.
    func tail() async {
        guard case .container(let c) = source else { return await tailPod() }
        var wait = 1.0
        // Again when it ends and the container runs: a restart too quick for `isRunning` to show.
        while !Task.isCancelled {
            // Each stream starts with the last 1000 lines: those already read stay as they are, under the reader.
            let read = seen
            var wrote = false
            for await batch in Engine.shared.logs(c) {
                let new = batch.filter { e in read.map { (e.time ?? .distantFuture) > $0 } ?? true }
                guard !new.isEmpty else { continue }
                wrote = true
                seen = ([seen] + new.map(\.time)).compactMap { $0 }.max()
                append(new.map { e in
                    next += 1
                    return LogLine(id: next, time: e.time, stderr: e.stream == "stderr", text: Self.stripANSI(e.text))
                })
            }
            // A container whose log can't be read ends at once, every time: ask less and less often.
            wait = wrote ? 1 : min(wait * 2, 30)
            try? await Task.sleep(for: .seconds(wait))
            guard let now = try? await Engine.shared.resolve(c.id), now.isRunning else { return }
        }
    }

    /// kubectl's log stream; it ends when the pod's containers stop.
    func tailPod() async {
        guard case .pod(let p) = source else { return }
        for await batch in Kubernetes.logs(p) {
            append(batch.map { e in
                next += 1
                return LogLine(id: next, time: e.time, stderr: false, text: Self.stripANSI(e.text))
            })
        }
    }

    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }
}

/// An address to reach a port: selectable, with Copy and, for TCP, Open in Browser.
struct AddressRow: View {
    let address: String
    let web: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(address).monospacedDigit().textSelection(.enabled).lineLimit(1).truncationMode(.head)
            CopyButton(text: address)
            if web, let url = URL(string: address.contains("://") ? address : "http://\(address)") {
                Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "safari") }
                    .buttonStyle(.borderless)
                    .help("Open in Browser")
                    .accessibilityLabel("Open \(address) in Browser")
            }
        }
    }
}
