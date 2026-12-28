import AppKit
import HarborCore
import SwiftUI

// MARK: Builds

/// How a build ended, in words, a symbol and a colour (never colour alone).
extension BuildRow {
    var statusText: String {
        switch status {
        case "Completed": "Completed"
        case "Running": "Building"
        case "Error": "Failed"
        case "Canceled": "Canceled"
        default: status
        }
    }
    var statusSymbol: String {
        switch status {
        case "Completed": "checkmark"
        case "Error": "xmark"
        case "Canceled": "stop.fill"
        default: "hammer"
        }
    }
    var statusColor: Color {
        switch status {
        case "Completed": .green
        case "Error": .red
        case "Running": .blue
        default: .gray
        }
    }
}

/// 3.2s, 48s, 4m 26s, 1h 5m.
func elapsed(_ t: TimeInterval) -> String {
    let s = Int(t.rounded())
    if t < 10 { return String(format: "%.1fs", t) }
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \(s % 3600 / 60)m"
}

struct BuildsList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""

    var body: some View {
        @Bindable var model = model
        let all = model.builds ?? []
        let rows = all.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        List(selection: model.selection(.builds)) {
            ForEach(rows) { row($0) }
        }
        .listSearch($search, prompt: "Search Builds")
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .onDeleteCommand { confirmDelete(all.filter { model.selections[.builds]?.contains($0.id) == true && !$0.isRunning }) }
        .overlay {
            if model.builds?.isEmpty == true {
                ContentUnavailableView {
                    Label("No builds", systemImage: "hammer")
                } description: {
                    Text("Images you build with `docker build` or Compose appear here.")
                }
            } else if !all.isEmpty && rows.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if model.builds == nil {
                ProgressView()
            }
        }
        .navigationTitle("Builds")
        .navigationSubtitle(model.builds.map { count($0.count, "build") } ?? "")
    }

    func row(_ b: BuildRow) -> some View {
        ItemRow(title: b.service, subtitle: subtitle(b), busy: b.isRunning || model.busy.contains(b.id)) {
            SymbolTile(symbol: b.statusSymbol, color: b.statusColor)
        } actions: {
            RowAction("trash", "Delete this build's record") { confirmDelete([b]) }
        }
        .help(b.name)
        .tag(b.id)
        .contextMenu {
            let picked = model.targets(.builds, b.id)
            let many = (model.builds ?? []).filter { picked.contains($0.id) && !$0.isRunning }
            if picked.count == 1 {
                Button("Copy Name") { copy(b.name) }
                Button("Copy Build ID") { copy(b.id) }
                if !many.isEmpty { Divider() }
            }
            if !many.isEmpty {
                Button(many.count == 1 ? "Delete…" : "Delete \(many.count) Builds…", role: .destructive) { confirmDelete(many) }
            }
        }
    }

    /// "4m 26s · 1 hour ago", with the outcome first when it isn't a success.
    func subtitle(_ b: BuildRow) -> String {
        var parts: [String] = []
        if b.status != "Completed" { parts.append(b.isRunning && b.steps > 0 ? "Step \(b.done) of \(b.steps)" : b.statusText) }
        parts.append(elapsed(b.duration))
        parts.append(b.created.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    func confirmDelete(_ builds: [BuildRow]) {
        model.confirmDelete(builds, "build", name: \.service, detail: "Only the record of it goes. What was built stays.", delete)
    }

    func delete(_ b: BuildRow) {
        model.deselect(.builds, b.id)
        model.act(b.id) { try await Builds.delete(b.id) }
    }
}

struct BuildDetail: View {
    let build: BuildRow
    @State private var detail: BuildReport?
    @State private var loading = true
    @AppStorage("showInternalBuildSteps") private var showInternal = false

    var body: some View {
        Form {
            Section {
                DetailHeader(title: build.service, subtitle: [detail?.project, build.statusText].compactMap { $0 }.joined(separator: " · ")) {
                    SymbolTile(symbol: build.statusSymbol, color: build.statusColor, size: Metrics.headerIcon)
                }
            }
            Section {
                LabeledContent("Duration", value: elapsed(build.duration) + (build.isRunning ? " so far" : ""))
                LabeledContent("Started", value: build.created.formatted(date: .abbreviated, time: .shortened))
                if build.steps > 0 { LabeledContent("Steps", value: "\(build.done) of \(build.steps)" + (build.cached > 0 ? " · \(build.cached) cached" : "")) }
                if let f = detail?.dockerfile { LabeledContent("Dockerfile") { Text(f).textSelection(.enabled) } }
                if let c = detail?.context {
                    LabeledContent("Context") {
                        if FileManager.default.fileExists(atPath: c) {
                            Button(c) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c)]) }
                                .buttonStyle(.link).help("Show in Finder")
                        } else {
                            Text(c).textSelection(.enabled)
                        }
                    }
                }
                if let r = detail?.revision { LabeledContent("Revision") { Text(r.prefix(12)).monospaced().textSelection(.enabled) } }
                LabeledContent("Build ID") { Text(build.id).monospaced().textSelection(.enabled) }
            }
            if let e = detail?.error, !build.isRunning {
                Section("Error") {
                    Text(e).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Section {
                if let steps = detail?.steps.filter({ showInternal || !$0.isInternal }), !steps.isEmpty {
                    ForEach(steps) { StepRow(step: $0) }
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("No steps recorded").foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Steps")
                    Spacer()
                    Toggle("Show Internal Steps", isOn: $showInternal).toggleStyle(.checkbox).controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        // Reload when the build moves on; a running build's row changes as its steps finish.
        .task(id: "\(build.id)|\(build.status)|\(build.done)") {
            detail = await Builds.detail(build.id)
            loading = false
        }
    }
}

/// One step: its outcome, the Dockerfile line, its time. A step that printed something opens on click to show
/// its last lines, with its chevron trailing so every row's status icon lines up; the whole output opens in a
/// sheet, so the page never holds a scroll view of its own.
struct StepRow: View {
    let step: BuildStep
    @State private var open: Bool
    @State private var showAll = false
    static let tail = 12

    init(step: BuildStep) {
        self.step = step
        _open = State(initialValue: step.state == .failed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            label
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    Text(step.output.suffix(Self.tail).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(Self.tail * 2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if step.output.count > Self.tail {
                        Button("Show All \(step.output.count) Lines") { showAll = true }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .sheet(isPresented: $showAll) { StepOutput(step: step) }
    }

    var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol.0)
                .foregroundStyle(symbol.1)
                .frame(width: 16)
                .accessibilityLabel(symbol.2)
            Text(step.name)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(step.name)
            Spacer(minLength: 12)
            Text(trailing).foregroundStyle(.secondary).monospacedDigit()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: 12)
                .opacity(step.output.isEmpty ? 0 : 1)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .onTapGesture { if !step.output.isEmpty { withAnimation(Motion.move) { open.toggle() } } }
        .accessibilityAction(named: open ? "Hide Output" : "Show Output") { open.toggle() }
    }

    var trailing: String {
        switch step.state {
        case .cached: "cached"
        case .running: "running"
        case .canceled: "canceled"
        default: step.seconds.map(elapsed) ?? ""
        }
    }

    var symbol: (String, Color, String) {
        switch step.state {
        case .done: ("checkmark.circle.fill", .green, "Done")
        case .cached: ("bolt.circle", .secondary, "Cached")
        case .failed: ("xmark.circle.fill", .red, "Failed")
        case .canceled: ("stop.circle", .secondary, "Canceled")
        case .running: ("circle.dotted", .blue, "Running")
        }
    }
}

/// A step's whole output in the app's log view (fast for thousands of lines, with Find).
struct StepOutput: View {
    let step: BuildStep
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(step.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            LogTextView(
                lines: step.output.enumerated().map { LogLine(id: $0.offset, time: nil, stderr: false, text: $0.element) },
                showTimes: false, follow: .constant(true), generation: 0)
        }
        .frame(minWidth: 720, idealWidth: 900, minHeight: 420, idealHeight: 600)
    }
}
