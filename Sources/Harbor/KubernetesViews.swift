import AppKit
import HarborCore
import SwiftUI

// MARK: Pods

struct PodsList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @AppStorage("showSystemKube") private var showSystem = false
    /// Collapsed namespaces, kept across launches.
    @State private var collapsed = CollapsedGroups.load("collapsedNamespaces")

    func toggle(_ ns: String) {
        withAnimation(Motion.move) { collapsed.formSymmetricDifference([ns]) }
        CollapsedGroups.save(collapsed, "collapsedNamespaces")
    }

    var body: some View {
        @Bindable var model = model
        let rows = model.pods.filter { (showSystem || !$0.isSystem) && matches(search, $0.name, $0.namespace) }
        let namespaces = Dictionary(grouping: rows, by: \.namespace).sorted { $0.key < $1.key }
        List(selection: model.selection(.pods)) {
            ForEach(namespaces, id: \.key) { ns, pods in
                let open = !collapsed.contains(ns) || !search.isEmpty
                GroupHeader(expanded: open, toggle: { toggle(ns) }) { NamespaceRow(namespace: ns, pods: pods) } content: {
                    ForEach(pods) { p in row(p).groupChild(last: p.id == pods.last?.id) }
                }
            }
        }
        .listSearch($search, prompt: "Search Pods")
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .onDeleteCommand { model.confirmDelete(model.pods.filter { model.selections[.pods]?.contains($0.id) == true }) }
        .overlay {
            KubernetesState {
                if rows.isEmpty && search.isEmpty {
                    ContentUnavailableView {
                        Label("No pods", systemImage: "cube")
                    } description: {
                        Text("Deploy something with kubectl and it appears here:\n`kubectl --context \(Kubernetes.cluster) create deployment web --image=nginx`")
                    }
                } else if rows.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .navigationTitle("Pods")
        .navigationSubtitle(model.kube?.isRunning == true ? count(rows.count, "pod") : "")
        .toolbar { ToolbarItem { SystemFilter(showSystem: $showSystem) } }
    }

    func row(_ p: PodRow) -> some View {
        ItemRow(title: p.name, subtitle: "\(p.status) · \(p.ready) ready", busy: model.busy.contains(p.id)) {
            ImageBadge(image: p.images.first ?? "", dim: !p.isHealthy, dot: p.isHealthy ? .green : .orange, symbol: SidebarItem.pods.symbol)
        } actions: {
            RowAction("trash", "Delete \(p.name)") { model.confirmDelete([p]) }
        }
        .tag(p.id)
        .contextMenu {
            let many = model.pods.filter { model.targets(.pods, p.id).contains($0.id) }
            if many.count == 1 {
                Button("Copy Name") { copy(p.name) }
                Divider()
            }
            Button(many.count == 1 ? "Delete…" : "Delete \(many.count) Pods…", role: .destructive) { model.confirmDelete(many) }
        }
    }
}

/// A namespace as a stack of its pods' images, like a compose project.
struct NamespaceRow: View {
    let namespace: String
    let pods: [PodRow]

    var body: some View {
        let unhealthy = pods.filter { !$0.isHealthy }.count
        let noun = pods.count == 1 ? "pod" : "pods"
        ItemRow(title: namespace, subtitle: unhealthy == 0 ? "\(pods.count) \(noun)" : "\(pods.count) \(noun) · \(unhealthy) not ready") {
            StackedBadges(images: pods.compactMap { $0.images.first.map { ($0, "") } }, dim: unhealthy == pods.count, symbol: SidebarItem.pods.symbol)
        }
        .contextMenu { Button("Copy Name") { copy(namespace) } }
    }
}

struct PodDetail: View {
    @Environment(AppModel.self) private var model
    let pod: PodRow

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.tab {
            case .info, .stats, .files, .screen, .settings: PodInfo(pod: pod)
            case .logs: LogsView(pod: pod).id(pod.id)
            case .terminal:
                if pod.status == "Running" {
                    PodTerminal(pod: pod).id(pod.id)
                        .padding(.leading, 8)
                        .padding(.top, 4)
                        .background(Color(nsColor: .textBackgroundColor))
                } else {
                    ContentUnavailableView("\(pod.name) is \(pod.status)", systemImage: "terminal", description: Text("A shell opens once the pod is running."))
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                SegmentedTabs(selection: $model.tab, tabs: [.info, .logs, .terminal])
            }
        }
    }
}

private struct PodInfo: View {
    @Environment(AppModel.self) private var model
    let pod: PodRow

    var body: some View {
        let services = model.services.filter { $0.selects(pod) }
        Form {
            Section {
                DetailHeader(title: pod.name, subtitle: "Pod in \(pod.namespace)") {
                    ImageBadge(image: pod.images.first ?? "", size: Metrics.headerIcon, symbol: SidebarItem.pods.symbol)
                }
            }
            Section {
                LabeledContent("Namespace", value: pod.namespace)
                LabeledContent("Status") { Text(pod.status).foregroundStyle(pod.isHealthy ? Color.primary : .orange) }
                LabeledContent("Ready", value: pod.ready)
                LabeledContent("Restarts", value: "\(pod.restarts)")
                if let ip = pod.ip { LabeledContent("IP") { Text(ip).monospacedDigit().textSelection(.enabled).copyable(ip) } }
                if let node = pod.node { LabeledContent("Node", value: node) }
                if let created = pod.created { LabeledContent("Created", value: created.formatted(date: .abbreviated, time: .shortened)) }
            }
            Section("Images") { ForEach(pod.images, id: \.self) { Text($0).textSelection(.enabled) } }
            if !services.isEmpty {
                Section("Services") {
                    ForEach(services) { s in
                        KubeLink(title: s.name, trailing: s.type) {
                            model.section = .services
                            model.selectedService = s.id
                        }
                    }
                }
            }
            LabelsSection(labels: pod.labels)
            Section {
                HStack {
                    Text("Pods owned by a deployment are recreated.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Delete Pod…", role: .destructive) { model.confirmDelete([pod]) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Services

struct ServicesList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @AppStorage("showSystemKube") private var showSystem = false

    var body: some View {
        @Bindable var model = model
        let rows = model.services.filter { (showSystem || !$0.isSystem) && matches(search, $0.name, $0.namespace) }
        List(selection: model.selection(.services)) {
            ForEach(rows) { s in
                ItemRow(title: s.name, subtitle: ([s.namespace, s.type] + s.ports.map { "\($0.port)" }).joined(separator: " · ")) {
                    SymbolTile(symbol: "dot.radiowaves.left.and.right", color: .teal)
                }
                .tag(s.id)
                .contextMenu {
                    Button("Copy Name") { copy(s.name) }
                    let addresses = s.ports.flatMap(s.addresses)
                    if !addresses.isEmpty {
                        Menu("Copy Address") { ForEach(addresses, id: \.self) { a in Button(a) { copy(a) } } }
                    }
                }
            }
        }
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .listSearch($search, prompt: "Search Services")
        .overlay {
            KubernetesState {
                if rows.isEmpty && search.isEmpty {
                    ContentUnavailableView {
                        Label("No services", systemImage: "dot.radiowaves.left.and.right")
                    } description: {
                        Text("Expose a deployment and it appears here:\n`kubectl --context \(Kubernetes.cluster) expose deployment web --type=NodePort --port=80`")
                    }
                } else if rows.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .navigationTitle("Services")
        .navigationSubtitle(model.kube?.isRunning == true ? count(rows.count, "service") : "")
        .toolbar { ToolbarItem { SystemFilter(showSystem: $showSystem) } }
    }
}

struct ServiceDetail: View {
    @Environment(AppModel.self) private var model
    let service: ServiceRow

    var body: some View {
        let pods = model.pods.filter { service.selects($0) }
        Form {
            Section {
                DetailHeader(title: service.name, subtitle: "\(service.type) service in \(service.namespace)") {
                    SymbolTile(symbol: "dot.radiowaves.left.and.right", color: .teal, size: Metrics.headerIcon)
                }
            }
            Section {
                LabeledContent("Namespace", value: service.namespace)
                LabeledContent("Type", value: service.type)
                if let ip = service.clusterIP { LabeledContent("Cluster IP") { Text(ip).monospacedDigit().textSelection(.enabled).copyable(ip) } }
                LabeledContent("In-cluster name") {
                    let name = "\(service.name).\(service.namespace).svc.cluster.local"
                    Text(name).textSelection(.enabled).lineLimit(1).truncationMode(.middle).copyable(name)
                }
            }
            Section {
                ForEach(service.ports, id: \.self) { p in
                    LabeledContent {
                        let addresses = service.addresses(p)
                        if addresses.isEmpty {
                            Text("→ \(p.target)").monospacedDigit().foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .trailing, spacing: 4) {
                                ForEach(addresses, id: \.self) { AddressRow(address: $0, web: p.proto == "TCP") }
                            }
                        }
                    } label: {
                        Text(verbatim: "\(p.port)").monospacedDigit()
                        Text(verbatim: "\(p.proto) → \(p.target)")
                    }
                }
            } header: {
                Text("Ports")
            } footer: {
                Text(service.domain == nil
                     ? "A headless service with no selector has no name; reach its pods by their IPs."
                     : service.clusterIP == nil
                     ? "A headless service: the name answers with its pods' addresses, and each pod is pod-name.\(service.domain!)."
                     : "The name reaches the service from this Mac on every port; localhost reaches LoadBalancer and NodePort ports.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Pods") {
                if pods.isEmpty {
                    Text(service.selector.isEmpty ? "No selector" : "No matching pods").foregroundStyle(.secondary)
                } else {
                    ForEach(pods) { p in
                        KubeLink(title: p.name, trailing: p.status) {
                            model.section = .pods
                            model.selectedPod = p.id
                        }
                    }
                }
            }
            LabelsSection(title: "Selector", labels: service.selector)
        }
        .formStyle(.grouped)
    }
}

// MARK: In the Containers list

/// The Kubernetes group's header: Kubernetes' wheel on its blue, start/stop for the cluster, and shortcuts.
struct KubernetesGroupRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let count: Int
    static let blue = Color(red: 0.196, green: 0.424, blue: 0.898)

    var body: some View {
        let up = model.kube?.isRunning == true
        ItemRow(title: "Kubernetes", subtitle: up ? "\(count) system containers" : "Stopped", dimmed: !up, busy: model.busy.contains("kubernetes")) {
            SymbolTile(symbol: "helm", color: up ? Self.blue : .gray)
        } actions: {
            if up {
                RowAction("stop.fill", "Stop Kubernetes") { model.setKubernetes(false) }
            } else {
                RowAction("play.fill", "Start Kubernetes") { model.setKubernetes(true) }
            }
        }
        .contextMenu {
            Button(up ? "Stop Kubernetes" : "Start Kubernetes") { model.setKubernetes(!up) }
            Divider()
            Button("Show Pods") { model.section = .pods }
            Button("Show Services") { model.section = .services }
            Divider()
            Button("Kubernetes Settings…") {
                UserDefaults.standard.set(SettingsPane.kubernetes.rawValue, forKey: "settings.tab")
                openSettings()
            }
        }
    }
}

/// A container of a pod, as a row in the Containers list.
struct PodContainerRow: View {
    @Environment(AppModel.self) private var model
    let pod: PodRow
    let container: PodRow.Container

    var body: some View {
        let c = container
        ItemRow(
            title: pod.containerCount > 1 ? "\(pod.name) (\(c.name))" : pod.name, subtitle: c.isRunning ? c.image : "\(c.image) · \(c.state)",
            dimmed: !c.isRunning, busy: model.busy.contains(pod.id)
        ) {
            ImageBadge(image: c.image, dim: !c.isRunning, dot: dot)
        } actions: {
            RowAction("trash", "Delete Pod \(pod.name)") { model.confirmDelete([pod]) }
        }
        .contextMenu {
            Button("Show in Pods") {
                model.section = .pods
                model.selectedPod = pod.id
            }
            Button("Copy Pod Name") { copy(pod.name) }
            if let ip = pod.ip { Button("Copy IP Address") { copy(ip) } }
            Divider()
            Button("Delete Pod…", role: .destructive) { model.confirmDelete([pod]) }
        }
    }

    var dot: Color? {
        if container.isRunning { return container.ready ? .green : .orange }
        return container.state == "Completed" ? nil : .red
    }
}

// MARK: Shared

/// Stands in for a Kubernetes list while the cluster is off, starting or stopped; otherwise shows `content`.
private struct KubernetesState<Content: View>: View {
    @Environment(AppModel.self) private var model
    @ViewBuilder let content: () -> Content

    var body: some View {
        if model.busy.contains("kubernetes") {
            ContentUnavailableView {
                Label(model.kube != nil ? "Working…" : "Starting Kubernetes…", systemImage: "cube.transparent")
            } description: {
                VStack(spacing: 10) {
                    Text("This takes about half a minute. The first start also downloads k3s (about 70 MB).")
                    ProgressView().controlSize(.small)
                }
            }
        } else if model.kube?.isRunning != true {
            if model.loaded {
                ContentUnavailableView {
                    Label("Kubernetes is off", systemImage: "cube.transparent")
                } description: {
                    Text("Run a local cluster in Harbor's Linux VM. Its kubectl context is `\(Kubernetes.cluster)`.")
                } actions: {
                    Button("Turn On Kubernetes") { model.setKubernetes(true) }.buttonStyle(.borderedProminent)
                }
            }
        } else {
            content()
        }
    }
}

private struct SystemFilter: View {
    @Binding var showSystem: Bool
    var body: some View {
        Menu {
            Toggle("Show System Namespaces", isOn: $showSystem)
        } label: {
            Label("Filter", systemImage: "line.3.horizontal.decrease")
        }
        .help("Filter")
    }
}

/// A row that jumps to another pod or service.
private struct KubeLink: View {
    let title: String
    let trailing: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer()
                Text(trailing).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RowLinkStyle())
    }
}
