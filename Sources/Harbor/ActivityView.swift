import HarborCore
import SwiftUI

/// One row of the Activity window: what a running container or desktop used over the last interval.
struct ActivityRow: Identifiable {
    let id: String
    let name: String
    let group: String
    var cpu: Double = 0
    var memory: Double = 0
    var rxRate: Double = 0
    var txRate: Double = 0
    var readRate: Double = 0
    var writeRate: Double = 0
    var processes: Double = 0
}

/// Every running container, Kubernetes pod container and desktop in one sortable table, sampled every 2 seconds.
struct ActivityView: View {
    @State private var rows: [ActivityRow] = []
    @State private var sort = [KeyPathComparator(\ActivityRow.cpu, order: .reverse)]
    @State private var selection: Set<String> = []
    @State private var last: [String: StatsSample] = [:]

    static let interval: Duration = .seconds(2)

    var body: some View {
        Table(rows.sorted(using: sort), selection: $selection, sortOrder: $sort) {
            TableColumn("Name", value: \.name) { r in
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.name).lineLimit(1)
                    if !r.group.isEmpty { Text(r.group).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            .width(min: 160, ideal: 240)
            TableColumn("CPU", value: \.cpu) { r in Text(r.cpu, format: .number.precision(.fractionLength(1))).monospacedDigit() + Text(" %").foregroundStyle(.secondary) }
                .width(min: 60, ideal: 70).alignment(.trailing)
            TableColumn("Memory", value: \.memory) { r in Text(bytes(r.memory)).monospacedDigit() }
                .width(min: 70, ideal: 90).alignment(.trailing)
            TableColumn("Received", value: \.rxRate) { r in Text(rate(r.rxRate)).monospacedDigit() }
                .width(min: 70, ideal: 90).alignment(.trailing)
            TableColumn("Sent", value: \.txRate) { r in Text(rate(r.txRate)).monospacedDigit() }
                .width(min: 70, ideal: 90).alignment(.trailing)
            TableColumn("Disk Read", value: \.readRate) { r in Text(rate(r.readRate)).monospacedDigit() }
                .width(min: 70, ideal: 90).alignment(.trailing)
            TableColumn("Disk Written", value: \.writeRate) { r in Text(rate(r.writeRate)).monospacedDigit() }
                .width(min: 70, ideal: 90).alignment(.trailing)
            TableColumn("Processes", value: \.processes) { r in Text(r.processes > 0 ? Int(r.processes).formatted() : "—").monospacedDigit() }
                .width(min: 60, ideal: 70).alignment(.trailing)
        }
        .overlay {
            if rows.isEmpty { ContentUnavailableView("Nothing Is Running", systemImage: "gauge.with.dots.needle.33percent") }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 16) {
                Text("CPU ") + Text(rows.reduce(0) { $0 + $1.cpu }, format: .number.precision(.fractionLength(1))).monospacedDigit() + Text(" %")
                Text("Memory ") + Text(bytes(rows.reduce(0) { $0 + $1.memory })).monospacedDigit()
                Spacer()
                Text("\(rows.count) running")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .task { await poll() }
    }

    private func poll() async {
        while !Task.isCancelled {
            guard NSApp.occlusionState.contains(.visible) else { try? await Task.sleep(for: Self.interval); continue }
            let running = (try? await Engine.shared.containers())?.filter {
                // Pods' pause containers hold the pod's network and do nothing else.
                $0.state == "running" && !$0.name.hasPrefix("buildx_buildkit_") && $0.labels["io.kubernetes.container.name"] != "POD"
            } ?? []
            let samples = await withTaskGroup(of: (ContainerView, StatsSample?).self) { group in
                for c in running { group.addTask { (c, try? await Engine.shared.sample(c)) } }
                var out: [(ContainerView, StatsSample)] = []
                for await (c, s) in group { if let s { out.append((c, s)) } }
                return out
            }
            // A desktop is a VM of its own: what is running in it, only its system knows.
            let all = samples.map { (id: $0.0.id, name: Self.name($0.0), group: Self.group($0.0), sample: $0.1) }
                + (await Task.detached { Desktops.samples() }.value).map { (id: "desktop:\($0.desktop.name)", name: $0.desktop.name, group: $0.desktop.systemName, sample: $0.sample) }
            var next: [ActivityRow] = []
            for (id, name, group, s) in all {
                var r = ActivityRow(id: id, name: name, group: group)
                r.memory = Double(s.memory)
                r.processes = Double(s.processes)
                if let p = last[id] {
                    r.cpu = s.rate(\.cpuUsec, since: p) / 10_000
                    r.rxRate = s.rate(\.rx, since: p)
                    r.txRate = s.rate(\.tx, since: p)
                    r.readRate = s.rate(\.diskRead, since: p)
                    r.writeRate = s.rate(\.diskWritten, since: p)
                }
                next.append(r)
            }
            last = Dictionary(all.map { ($0.id, $0.sample) }) { a, _ in a }
            rows = next
            try? await Task.sleep(for: Self.interval)
        }
    }

    /// Kubernetes' containers by pod and container, the rest by Compose service or name.
    static func name(_ c: ContainerView) -> String {
        if let pod = c.labels["io.kubernetes.pod.name"] { return "\(pod) / \(c.labels["io.kubernetes.container.name"] ?? c.name)" }
        return c.service ?? c.name
    }

    static func group(_ c: ContainerView) -> String {
        if let ns = c.labels["io.kubernetes.pod.namespace"] { return "Kubernetes · \(ns)" }
        return c.project ?? ""
    }

    private func bytes(_ n: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .memory) }
    private func rate(_ n: Double) -> String { n < 1 ? "0 B/s" : bytes(n) + "/s" }
}
