import AppKit
import HarborCore
import SwiftUI

struct ContainersList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @AppStorage("showStopped") private var showStopped = true
    @AppStorage("sortByCreated") private var sortByCreated = false
    @State private var confirmGroup: ContainerGroup?
    /// Collapsed compose projects (and the Kubernetes group), kept across launches.
    @State private var collapsed = CollapsedGroups.load("collapsedGroups")

    var body: some View {
        @Bindable var model = model
        let groups = model.groups
        let running = filter(groups.running), stopped = showStopped ? filter(groups.stopped) : []
        let kube = kubeRows
        // The Kubernetes group sits with running groups while the cluster runs (or starts), with stopped ones otherwise.
        let kubeUp = model.kube?.isRunning == true || model.busy.contains("kubernetes")
        let kubeShown = model.kube != nil && (search.isEmpty || !kube.isEmpty || "kubernetes".localizedCaseInsensitiveContains(search))
        List(selection: model.selection(.containers)) {
            ForEach(running) { g in group(g) }
            if kubeShown && kubeUp { kubernetesGroup(kube) }
            if !stopped.isEmpty || (kubeShown && !kubeUp && showStopped) {
                Section("Stopped") {
                    ForEach(stopped) { g in group(g) }
                    if kubeShown && !kubeUp { kubernetesGroup(kube) }
                }
            }
        }
        .listSearch($search, prompt: "Search Containers")
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .onDeleteCommand { model.confirmDelete(model.containers.filter { model.selections[.containers]?.contains($0.id) == true }) }
        .overlay { if !kubeShown { emptyState(nothingMatched: !model.containers.isEmpty && running.isEmpty && stopped.isEmpty) } }
        .navigationTitle("Containers")
        .navigationSubtitle(model.listed ? "\(model.runningCount) running" : "")
        .toolbar {
            ToolbarItem {
                Menu {
                    Toggle("Show Stopped Containers", isOn: $showStopped)
                    Picker("Sort By", selection: $sortByCreated) {
                        Text("Name").tag(false)
                        Text("Recently Created").tag(true)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("View Options", systemImage: "line.3.horizontal.decrease")
                }
                .help("Show and sort containers")
            }
        }
        .confirmationDialog(
            "Delete all containers in \(confirmGroup?.title ?? "")?", isPresented: .init(get: { confirmGroup != nil }, set: { if !$0 { confirmGroup = nil } }),
            presenting: confirmGroup
        ) { g in
            Button("Delete \(g.containers.count) Containers", role: .destructive) { model.removeAll(g) }
        } message: { _ in
            Text("Running containers are stopped first. Volumes are kept.")
        }
    }

    @ViewBuilder func emptyState(nothingMatched: Bool) -> some View {
        if model.busy.contains("service") {
            ContentUnavailableView {
                Label("Starting Linux VM…", systemImage: "shippingbox")
            } description: {
                VStack(spacing: 10) {
                    Text("The first start installs Docker in Harbor's Linux VM, which takes about a minute.")
                    ProgressView().controlSize(.small)
                }
            }
        } else if model.serviceProblem != nil {
            ContentUnavailableView {
                Label("The Linux VM is off", systemImage: "power")
            } description: {
                Text("Harbor runs containers in its Linux VM. Start it to see your containers.")
            } actions: {
                Button("Start Linux VM") { model.startService() }.buttonStyle(.borderedProminent)
            }
        } else if nothingMatched {
            ContentUnavailableView.search(text: search)
        } else if !model.listed && model.containers.isEmpty {
            ProgressView()
        } else if model.containers.isEmpty {
            ContentUnavailableView {
                Label("No containers yet", systemImage: "shippingbox")
            } description: {
                Text("Start one from the terminal and it appears here:\n`docker run -d -p 8080:80 nginx`")
            }
        }
    }

    func filter(_ gs: [ContainerGroup]) -> [ContainerGroup] {
        let gs = sortByCreated ? gs.sorted { newest($0) > newest($1) } : gs
        guard !search.isEmpty else { return gs }
        return gs.compactMap { g in
            if g.title.localizedCaseInsensitiveContains(search) { return g }
            let hits = g.containers.filter { $0.name.localizedCaseInsensitiveContains(search) || $0.image.localizedCaseInsensitiveContains(search) }
            return hits.isEmpty ? nil : ContainerGroup(project: g.project, containers: hits)
        }
    }

    /// One row per container Kubernetes itself runs (system pods), matching the search; workloads are under Pods.
    var kubeRows: [(tag: String, pod: PodRow, container: PodRow.Container)] {
        model.pods.filter(\.isSystem).flatMap { p in p.containers.map { (tag: "k8s:\(p.id)/\($0.name)", pod: p, container: $0) } }
            .filter { search.isEmpty || $0.pod.name.localizedCaseInsensitiveContains(search) || $0.container.image.localizedCaseInsensitiveContains(search) }
    }

    @ViewBuilder func kubernetesGroup(_ rows: [(tag: String, pod: PodRow, container: PodRow.Container)]) -> some View {
        let open = isOpen("kubernetes")
        GroupHeader(expanded: open, toggle: { toggle("kubernetes") }) { KubernetesGroupRow(count: rows.count) } content: {
            ForEach(rows, id: \.tag) { r in PodContainerRow(pod: r.pod, container: r.container).groupChild(last: r.tag == rows.last?.tag).tag(r.tag) }
        }
    }

    func isOpen(_ key: String) -> Bool { !collapsed.contains(key) || !search.isEmpty }

    func toggle(_ key: String) {
        withAnimation(Motion.move) { collapsed.formSymmetricDifference([key]) }
        CollapsedGroups.save(collapsed, "collapsedGroups")
    }

    func newest(_ g: ContainerGroup) -> Date { g.containers.map(\.created).max() ?? .distantPast }

    @ViewBuilder func group(_ g: ContainerGroup) -> some View {
        if let project = g.project {
            let open = isOpen(project)
            GroupHeader(expanded: open, toggle: { toggle(project) }) { GroupRow(group: g) { confirmGroup = g } } content: {
                ForEach(g.containers) { c in ContainerRow(container: c, inGroup: true).groupChild(last: c.id == g.containers.last?.id).tag(c.id) }
            }
        } else {
            ContainerRow(container: g.containers[0], inGroup: false).tag(g.containers[0].id)
        }
    }
}

struct GroupRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let group: ContainerGroup
    let onDelete: () -> Void

    var body: some View {
        let g = group
        ItemRow(title: g.title, subtitle: summary, dimmed: !g.anyRunning) {
            StackedBadges(images: g.containers.map { ($0.image, $0.imageID) }, dim: !g.anyRunning)
        } actions: {
            if g.anyRunning {
                RowAction("stop.fill", "Stop All in \(g.title)") { model.stopAll(g) }
            } else {
                RowAction("play.fill", "Start All in \(g.title)") { model.startAll(g) }
            }
            RowAction("trash", "Delete All in \(g.title)", action: onDelete)
        }
        .contextMenu {
            if g.anyRunning {
                Button("Stop All") { model.stopAll(g) }
            } else {
                Button("Start All") { model.startAll(g) }
            }
            if let project = g.project, g.anyRunning {
                Button("Show Logs") { openWindow(id: "project-logs", value: project) }
            }
            Divider()
            Button("Delete All…", role: .destructive, action: onDelete)
        }
    }

    var summary: String {
        let up = group.containers.filter(\.isRunning).count
        let total = group.containers.count
        return up == total ? "\(total) running" : up == 0 ? "\(total) stopped" : "\(up) of \(total) running"
    }
}

struct ContainerRow: View {
    @Environment(AppModel.self) private var model
    let container: ContainerView
    let inGroup: Bool

    var body: some View {
        let c = container
        ItemRow(title: inGroup ? (c.service ?? c.name) : c.name, subtitle: subtitle, dimmed: !c.isRunning, busy: model.busy.contains(c.id), emulated: c.isEmulated) {
            ImageBadge(image: c.image, imageID: c.imageID, dim: !c.isRunning, dot: c.dot)
        } actions: {
            if c.isRunning {
                if let url = c.webURL { RowAction("safari", "Open \(c.domain)") { NSWorkspace.shared.open(url) } }
                RowAction("stop.fill", "Stop \(c.name)") { model.stop(c) }
            } else {
                RowAction("play.fill", "Start \(c.name)") { model.start(c) }
            }
            RowAction("trash", "Delete \(c.name)") { model.confirmDelete([c]) }
        }
        // The badge and its dot say it by colour only.
        .accessibilityValue(c.isRunning ? "Running" : "Stopped")
        .contextMenu {
            let picked = model.targets(.containers, c.id)
            if picked.count > 1 {
                let many = model.containers.filter { picked.contains($0.id) }
                Button("Start") { many.filter { !$0.isRunning }.forEach(model.start) }
                Button("Stop") { many.filter(\.isRunning).forEach(model.stop) }
                Button("Restart") { many.filter(\.isRunning).forEach(model.restart) }
                Divider()
                Button("Delete \(many.count) Containers…", role: .destructive) { model.confirmDelete(many) }
            } else {
                single
            }
        }
    }

    @ViewBuilder var single: some View {
        let c = container
        Group {
            if c.isRunning {
                Button("Stop") { model.stop(c) }
                Button("Restart") { model.restart(c) }
                if let url = c.webURL { Button("Open \(c.domain)") { NSWorkspace.shared.open(url) } }
                Button("Debug Shell") {
                    model.selectedID = c.id
                    model.debugShell = true
                    model.tab = .terminal
                }
            } else {
                Button("Start") { model.start(c) }
            }
            Divider()
            Button("Copy Domain") { copy(c.domain) }
            if !c.endpoints.isEmpty {
                Menu("Copy Address") {
                    ForEach(c.endpoints.flatMap(c.addresses) + c.customDomains.map(\.name), id: \.self) { a in Button(a) { copy(a) } }
                }
            }
            Button("Copy IP Address") { copy(c.ipAddress ?? "") }.disabled(c.ipAddress == nil)
            Button("Copy ID") { copy(c.id) }
            Divider()
            Button("Delete…", role: .destructive) { model.confirmDelete([c]) }
        }
    }

    var subtitle: String {
        let c = container
        if c.isRunning, let h = c.health?.status, h != "healthy" { return "\(c.image) · \(h)" }
        if c.failed { return "\(c.image) · exited with \(c.exitCode)" }
        return c.image
    }

}

extension ContainerView {
    /// 143 is what Stop leaves in a program that doesn't handle it (SIGTERM): stopped, not failed.
    var failed: Bool { state == "exited" && ![0, 143].contains(exitCode) }

    /// Its badge's state dot.
    var dot: Color? {
        if isRunning { return state == "restarting" || health?.status == "unhealthy" ? .orange : .green }
        return failed ? .red : nil
    }
}
