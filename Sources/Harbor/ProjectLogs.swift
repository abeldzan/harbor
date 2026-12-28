import HarborCore
import SwiftUI

/// Every service of a Compose project in one log, in time order and each line tagged with its service, like
/// `docker compose logs -f`; a picker narrows it to one service.
struct ProjectLogsView: View {
    @Environment(AppModel.self) private var model
    let project: String
    @State private var lines: [LogLine] = []
    @State private var service = ""
    @State private var search = ""
    @State private var follow = true
    @State private var showTimes = true
    @State private var reordered = 0
    @AppStorage(FontPrefs.Key.logsFamily) private var fontFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.logsSize) private var fontSize = FontPrefs.defaultLogsSize
    @AppStorage(FontPrefs.Key.logsSpacing) private var lineSpacing = FontPrefs.defaultLineSpacing

    var containers: [ContainerView] { model.containers.filter { $0.project == project } }
    var services: [String] { Array(Set(containers.map { $0.service ?? $0.name })).sorted() }
    var visible: [LogLine] {
        lines.filter { (service.isEmpty || $0.source == service) && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search)) }
    }
    /// Running containers; the log restarts when one starts or stops.
    var key: String { containers.filter(\.isRunning).map(\.id).sorted().joined() }

    var body: some View {
        VStack(spacing: 0) {
            LogTextView(
                lines: visible, showTimes: showTimes, follow: $follow,
                generation: search.hashValue ^ service.hashValue ^ (showTimes ? 1 : 0) ^ (reordered << 1),
                font: FontPrefs.font(fontFamily, fontSize), lineSpacing: lineSpacing)
                .background(Color(nsColor: .textBackgroundColor))
            Divider()
            HStack(spacing: 6) {
                Picker("Service", selection: $service) {
                    Text("All Services").tag("")
                    Divider()
                    ForEach(services, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                SearchField(text: $search, prompt: "Filter", small: true).frame(maxWidth: 240)
                Spacer()
                Toggle(isOn: $showTimes) { Label("Timestamps", systemImage: "clock") }.help("Show timestamps")
                Toggle(isOn: $follow) { Label("Follow", systemImage: "arrow.down.to.line") }.help("Scroll to new output as it arrives. Scrolling up turns it off, back to the end turns it on.")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .padding(.horizontal, 8)
            .frame(height: 32)
        }
        .navigationTitle("\(project) Logs")
        .task(id: key) { await tail() }
    }

    func tail() async {
        lines = []
        var next = 0
        await withTaskGroup(of: Void.self) { group in
            for c in containers where c.isRunning {
                let source = c.service ?? c.name
                group.addTask {
                    for await batch in Engine.shared.logs(c) {
                        await MainActor.run {
                            let new = batch.map { e in
                                next += 1
                                return LogLine(id: next, time: e.time, stderr: e.stream == "stderr", text: LogsView.stripANSI(e.text), source: source)
                            }
                            append(new)
                        }
                    }
                }
            }
        }
    }

    /// Streams arrive one container at a time (each starts with its last 1000 lines): lines older than the newest
    /// shown are merged into place, which re-renders the pane.
    func append(_ new: [LogLine]) {
        guard let first = new.first else { return }
        let late = (first.time ?? .distantFuture) < (lines.last?.time ?? .distantPast)
        lines += new
        if late {
            lines.sort { ($0.time ?? .distantPast, $0.id) < ($1.time ?? .distantPast, $1.id) }
            reordered += 1
        }
        if lines.count > 11000 { lines.removeFirst(lines.count - 10000); reordered += 1 }
    }
}
