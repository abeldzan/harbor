import AppKit
import HarborCore
import SwiftUI

// MARK: Images

struct ImagesList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var showPull = false

    var body: some View {
        @Bindable var model = model
        let rows = model.images.filter { search.isEmpty || $0.tags.joined(separator: " ").localizedCaseInsensitiveContains(search) }
        List(selection: model.selection(.images)) {
            ForEach(rows) { img in
                let inUse = model.containers.contains { $0.imageID == img.id }
                ItemRow(
                    title: img.name, subtitle: "\(bytes(img.size)) · \(img.created.formatted(.relative(presentation: .named)))\(inUse ? " · in use" : "")",
                    busy: model.busy.contains(img.id), emulated: img.isEmulated
                ) {
                    ImageBadge(image: img.name, imageID: img.id)
                } actions: {
                    RowAction("trash", "Delete \(img.name)") { confirmDelete([img]) }
                }
                .tag(img.id)
                .contextMenu {
                    let many = model.images.filter { model.targets(.images, img.id).contains($0.id) }
                    if many.count == 1 {
                        Button("Copy Name") { copy(img.name) }
                        Button("Copy ID") { copy(img.id) }
                        Divider()
                        Button("Export…") { exportImage(img) }
                        Divider()
                    }
                    Button(many.count == 1 ? "Delete…" : "Delete \(many.count) Images…", role: .destructive) { confirmDelete(many) }
                }
            }
        }
        .listSearch($search, prompt: "Search Images")
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .onDeleteCommand { confirmDelete(model.images.filter { model.selections[.images]?.contains($0.id) == true }) }
        .overlay {
            if model.loaded && model.images.isEmpty {
                ContentUnavailableView {
                    Label("No images", systemImage: "square.stack.3d.up")
                } description: {
                    Text("Pull one with the + button, or with `docker pull`.")
                }
            } else if !model.images.isEmpty && rows.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle("Images")
        .navigationSubtitle(model.loaded ? "\(count(model.images.count, "image")) · \(bytes(model.images.reduce(0) { $0 + $1.size }))" : "")
        .toolbar {
            ToolbarItem {
                Button { showPull = true } label: { Label("Pull Image", systemImage: "plus") }
                    .help("Pull an image")
                    .popover(isPresented: $showPull, arrowEdge: .bottom) { PullImageForm(isPresented: $showPull) }
            }
            ToolbarItem {
                Button(action: importImage) { Label("Import Image", systemImage: "square.and.arrow.down") }
                    .help("Import an image from a .tar file")
            }
        }
    }

    /// `docker save` to a .tar of the user's choosing.
    func exportImage(_ img: ImageRow) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = img.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") + ".tar"
        panel.message = "Docker and Harbor load this file with docker load."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.act(img.id) { try await Transfers.exportImage(img.name.hasPrefix("<none>") ? img.id : img.name, to: url) }
    }

    func importImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "tar")!, .gzip]
        panel.message = "Choose an image saved with docker save."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.act("import:\(url.path)") { try await Transfers.importImage(url) }
    }

    func confirmDelete(_ images: [ImageRow]) {
        model.confirmDelete(images, "image", name: \.name, detail: images.allSatisfy(\.pulled)
            ? "To use \(images.count == 1 ? "it" : "them") again, pull again." : "Images built on this Mac have to be built again.", delete)
    }

    func delete(_ img: ImageRow) {
        model.deselect(.images, img.id)
        model.act(img.id) { [engine = model.engine] in try await engine.deleteImage(img) }
    }
}

struct PullImageForm: View {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool
    @State private var ref = ""
    @State private var pulling = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pull Image").font(.headline)
            TextField("Image", text: $ref, prompt: Text("postgres:17-alpine"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit(pull)
                .disabled(pulling)
            if let failure { Text(failure).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).frame(width: 280, alignment: .leading) }
            HStack {
                if pulling {
                    ProgressView().controlSize(.small)
                    Text("Pulling…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button("Pull", action: pull).keyboardShortcut(.defaultAction).disabled(ref.isEmpty || pulling)
            }
        }
        .padding(16)
    }

    func pull() {
        guard !ref.isEmpty else { return }
        pulling = true
        failure = nil
        let r = ref.trimmingCharacters(in: .whitespaces)
        Task {
            do {
                try await model.engine.pullImage(r)
                await model.refresh()
                isPresented = false
            } catch {
                failure = String(describing: error)
            }
            pulling = false
        }
    }
}

struct ImageDetail: View {
    @Environment(AppModel.self) private var model
    let image: ImageRow

    var body: some View {
        let users = model.containers.filter { $0.imageID == image.id }
        Form {
            Section {
                DetailHeader(title: image.name, subtitle: image.pulled ? "Pulled image" : "Built on this Mac") {
                    ImageBadge(image: image.name, imageID: image.id, size: Metrics.headerIcon)
                }
            }
            Section {
                LabeledContent("ID") { Text(image.shortID).monospacedDigit().textSelection(.enabled) }
                LabeledContent("Size", value: bytes(image.size))
                if !image.platforms.isEmpty {
                    LabeledContent("Architecture", value: image.platforms.map { Platform.isEmulated($0) ? "\($0) (emulated)" : $0 }.joined(separator: ", "))
                }
                LabeledContent("Created", value: image.created.formatted(date: .abbreviated, time: .shortened))
            }
            if image.tags.count > 1 {
                Section("Tags") { ForEach(image.tags, id: \.self) { Text($0).textSelection(.enabled) } }
            }
            Section("Used By") {
                if users.isEmpty {
                    Text("No containers").foregroundStyle(.secondary)
                } else {
                    ForEach(users) { c in ContainerLink(container: c) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// A row that jumps to a container in the Containers section.
struct ContainerLink: View {
    @Environment(AppModel.self) private var model
    let container: ContainerView
    var trailing: String?

    var body: some View {
        Button {
            model.section = .containers
            model.selectedID = container.id
        } label: {
            HStack(spacing: 8) {
                ImageBadge(image: container.image, imageID: container.imageID, size: 20, dim: !container.isRunning)
                Text(container.name)
                Spacer()
                if let trailing { Text(trailing).monospacedDigit().foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RowLinkStyle())
    }
}

// MARK: Volumes

struct VolumesList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var showCreate = false
    @State private var confirm: [VolumeRow] = []

    var body: some View {
        @Bindable var model = model
        let rows = model.volumes.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        List(selection: model.selection(.volumes)) {
            ForEach(rows) { v in
                ItemRow(title: v.name, subtitle: subtitle(v), busy: model.busy.contains(v.name)) {
                    SymbolTile(symbol: "externaldrive", color: .orange)
                } actions: {
                    RowAction("trash", "Delete \(v.name)") { confirm = [v] }
                }
                .tag(v.name)
                .contextMenu {
                    let many = model.volumes.filter { model.targets(.volumes, v.name).contains($0.name) }
                    if many.count == 1 {
                        Button("Copy Name") { copy(v.name) }
                        Divider()
                        Button("Clone") { cloneVolume(v) }
                        Button("Export…") { exportVolume(v) }
                        Divider()
                    }
                    Button(many.count == 1 ? "Delete…" : "Delete \(many.count) Volumes…", role: .destructive) { confirm = many }
                }
            }
        }
        .listSearch($search, prompt: "Search Volumes")
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .onDeleteCommand { confirm = model.volumes.filter { model.selections[.volumes]?.contains($0.name) == true } }
        .overlay {
            if model.loaded && model.volumes.isEmpty {
                ContentUnavailableView {
                    Label("No volumes", systemImage: "externaldrive")
                } description: {
                    Text("Volumes keep data across container restarts. Create one with the + button, or let compose make them.")
                }
            } else if !model.volumes.isEmpty && rows.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle("Volumes")
        .navigationSubtitle(model.loaded ? count(model.volumes.count, "volume") : "")
        .toolbar {
            ToolbarItem {
                Button { showCreate = true } label: { Label("New Volume", systemImage: "plus") }
                    .help("Create a volume")
                    .popover(isPresented: $showCreate, arrowEdge: .bottom) { NewVolumeForm(isPresented: $showCreate) }
            }
            ToolbarItem {
                Button(action: importVolume) { Label("Import Volume", systemImage: "square.and.arrow.down") }
                    .help("Make a volume from a .tar.gz file")
            }
        }
        .confirmationDialog(
            confirm.count == 1 ? "Delete volume \(confirm[0].name)?" : "Delete \(confirm.count) volumes?",
            isPresented: .init(get: { !confirm.isEmpty }, set: { if !$0 { confirm = [] } }),
            presenting: confirm
        ) { vs in
            Button(vs.count == 1 ? "Delete Volume" : "Delete \(vs.count) Volumes", role: .destructive) {
                for v in vs {
                    model.deselect(.volumes, v.name)
                    model.act(v.name) { [engine = model.engine] in try await engine.deleteVolume(v.name) }
                }
            }
        } message: { vs in
            Text(vs.count == 1 ? "Its data is erased and can't be recovered." : "Their data is erased and can't be recovered.")
        }
    }

    func subtitle(_ v: VolumeRow) -> String {
        [model.volumeSizes[v.name].map { bytes($0) }, v.labels["com.docker.compose.project"], v.created.formatted(.relative(presentation: .named))]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

extension VolumesList {
    var taken: Set<String> { Set(model.volumes.map(\.name)) }

    /// A copy named `<name>-copy` (or `-copy-2`…), files and all.
    func cloneVolume(_ v: VolumeRow) {
        let name = Transfers.freeName("\(v.name)-copy", taken: taken)
        model.act(v.name) { try await Transfers.cloneVolume(v.name, to: name) }
    }

    func exportVolume(_ v: VolumeRow) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(v.name).tar.gz"
        panel.message = "The volume's files, to restore with Import Volume."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.act(v.name) { try await Transfers.exportVolume(v.name, to: url) }
    }

    /// A new volume named after the file, holding its files.
    func importVolume() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.gzip, .init(filenameExtension: "tgz")!]
        panel.message = "Choose a volume exported as .tar.gz."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let base = url.lastPathComponent.replacingOccurrences(of: #"(\.tar\.gz|\.tgz)$"#, with: "", options: .regularExpression)
        let name = Transfers.freeName(base, taken: taken)
        model.act("import:\(url.path)") { try await Transfers.importVolume(url, as: name) }
    }
}

struct NewVolumeForm: View {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New Volume").font(.headline)
            TextField("Name", text: $name, prompt: Text("my-data"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .onSubmit(create)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button("Create", action: create).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }
        .padding(16)
    }

    func create() {
        guard !name.isEmpty else { return }
        let n = name
        isPresented = false
        model.act("volume:\(n)") { [engine = model.engine] in try await engine.createVolume(n) }
        model.selectedVolume = n
    }
}

struct VolumeDetail: View {
    @Environment(AppModel.self) private var model
    let volume: VolumeRow
    @State private var browsing = false

    var body: some View {
        let users = model.containers.filter { $0.mountRows.contains { $0.isVolume && $0.source == volume.name } }
        Form {
            Section {
                DetailHeader(title: volume.name, subtitle: users.isEmpty ? "Not in use" : users.count == 1 ? "Used by 1 container" : "Used by \(users.count) containers") {
                    SymbolTile(symbol: "externaldrive", color: .orange, size: Metrics.headerIcon)
                }
            }
            Section {
                LabeledContent("Size on disk", value: model.volumeSizes[volume.name].map { bytes($0) } ?? "Measuring…")
                LabeledContent("Created", value: volume.created.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Files") {
                    Button("Browse…") { browsing = true }.buttonStyle(.link)
                }
            }
            Section("Used By") {
                if users.isEmpty {
                    Text("No containers").foregroundStyle(.secondary)
                } else {
                    ForEach(users) { c in
                        ContainerLink(container: c, trailing: c.mountRows.first { $0.source == volume.name }?.destination)
                    }
                }
            }
            LabelsSection(labels: volume.labels)
        }
        .sheet(isPresented: $browsing) {
            VStack(spacing: 0) {
                FilesView(root: .volume(mountpoint: volume.mountpoint), title: volume.name)
                Divider()
                HStack {
                    Text(volume.name).foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { browsing = false }.keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
            .frame(minWidth: 680, minHeight: 460)
        }
        .formStyle(.grouped)
    }
}

// MARK: Networks

struct NetworksList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: model.selection(.networks)) {
            ForEach(model.networks) { n in
                let members = model.containers.filter { c in c.attachmentRows.contains { $0.network == n.name } }.count
                ItemRow(title: n.name, subtitle: "\(n.subnet) · \(members == 1 ? "1 container" : "\(members) containers")", busy: model.busy.contains(n.name)) {
                    SymbolTile(symbol: "point.3.connected.trianglepath.dotted", color: members == 0 ? .gray : SidebarItem.networks.color)
                } actions: {
                    if !n.builtin { RowAction("trash", "Delete \(n.name)") { confirmDelete([n]) } }
                }
                .tag(n.name)
                .contextMenu {
                    let many = model.networks.filter { model.targets(.networks, n.name).contains($0.name) && !$0.builtin }
                    if model.targets(.networks, n.name).count == 1 {
                        Button("Copy Name") { copy(n.name) }
                        Button("Copy Subnet") { copy(n.subnet) }
                        if !many.isEmpty { Divider() }
                    }
                    if !many.isEmpty {
                        Button(many.count == 1 ? "Delete…" : "Delete \(many.count) Networks…", role: .destructive) { confirmDelete(many) }
                    }
                }
            }
        }
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .onDeleteCommand { confirmDelete(model.networks.filter { model.selections[.networks]?.contains($0.name) == true && !$0.builtin }) }
        .navigationTitle("Networks")
        .navigationSubtitle(model.loaded ? count(model.networks.count, "network") : "")
    }

    func confirmDelete(_ networks: [NetworkRow]) {
        model.confirmDelete(networks, "network", name: \.name, detail: "Compose makes its networks again. Others have to be created again.", delete)
    }

    func delete(_ n: NetworkRow) {
        model.deselect(.networks, n.name)
        model.act(n.name) { [engine = model.engine] in try await engine.deleteNetwork(n.name) }
    }
}

struct NetworkDetail: View {
    @Environment(AppModel.self) private var model
    let network: NetworkRow

    var body: some View {
        let members = model.containers.compactMap { c in c.attachmentRows.first { $0.network == network.name }.map { (c, $0.ip) } }
        Form {
            Section {
                DetailHeader(title: network.name, subtitle: network.builtin ? "Default network" : "Bridge network") {
                    SymbolTile(symbol: "point.3.connected.trianglepath.dotted", color: SidebarItem.networks.color, size: Metrics.headerIcon)
                }
            }
            Section {
                LabeledContent("Subnet") { Text(network.subnet).monospacedDigit().textSelection(.enabled) }
                LabeledContent("Gateway") { Text(network.gateway).monospacedDigit().textSelection(.enabled) }
            }
            Section("Containers") {
                if members.isEmpty {
                    Text("No running containers").foregroundStyle(.secondary)
                } else {
                    ForEach(members, id: \.0.id) { c, ip in ContainerLink(container: c, trailing: ip) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

