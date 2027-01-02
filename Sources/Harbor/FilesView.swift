import AppKit
import HarborCore
import SwiftUI

/// A running container's or a volume's files: open folders by double-clicking; open, save or copy the path of
/// anything from its menu; add files with + or by dropping them from Finder.
struct FilesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.isOpenPage) private var isOpen
    let root: FileBrowser.Root
    let title: String
    @State private var path = "/"
    @State private var entries: [FileBrowser.Entry] = []
    @State private var problem: String?
    @State private var loading = true
    @State private var selection: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { go(parent) } label: { Image(systemName: "chevron.left") }
                    .disabled(path == "/")
                    .help("Enclosing folder")
                    .keyboardShortcut(.upArrow, modifiers: .command)
                Text(path).font(.callout.monospaced()).lineLimit(1).truncationMode(.head).textSelection(.enabled)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { chooseUploads() } label: { Image(systemName: "plus") }.help("Add files to this folder")
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.help("Reload")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10)
            .frame(height: 32)
            Divider()
            Table(entries, selection: $selection) {
                TableColumn("Name") { e in
                    Label {
                        Text(e.name).lineLimit(1)
                    } icon: {
                        Image(systemName: e.isDirectory ? "folder.fill" : e.link != nil ? "arrow.up.right.square" : "doc")
                            .foregroundStyle(e.isDirectory ? Color.accentColor : .secondary)
                    }
                    .help(e.link.map { "→ \($0)" } ?? e.name)
                }
                .width(min: 200, ideal: 320)
                TableColumn("Size") { e in
                    Text(e.isDirectory ? "--" : ByteCountFormatter.string(fromByteCount: Int64(e.size), countStyle: .file)).monospacedDigit().foregroundStyle(.secondary)
                }
                .width(min: 60, ideal: 80).alignment(.trailing)
                TableColumn("Modified") { e in
                    Text(e.modified.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
                .width(min: 110, ideal: 150)
            }
            .contextMenu(forSelectionType: String.self) { names in
                if let e = entries.first(where: { names.first == $0.name }), names.count == 1 {
                    if e.isDirectory { Button("Open") { open(e) } } else { Button("Open") { openOnMac(e) } }
                    Button(e.isDirectory ? "Save as Archive…" : "Save to Mac…") { save(e) }
                    Divider()
                    Button("Copy Path") { copy(target(e)) }
                }
            } primaryAction: { names in
                if let e = entries.first(where: { names.first == $0.name }) { e.isDirectory ? open(e) : openOnMac(e) }
            }
            .overlay {
                if let problem {
                    ContentUnavailableView("Can't Read \(path)", systemImage: "exclamationmark.triangle", description: Text(problem))
                } else if !loading && entries.isEmpty {
                    ContentUnavailableView("Empty Folder", systemImage: "folder")
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            upload(urls.filter(\.isFileURL))
            return true
        }
        .task(id: "\(isOpen) \(path)") { if isOpen { await load() } }
    }

    var parent: String { path == "/" ? "/" : (path as NSString).deletingLastPathComponent }

    /// An entry's path in the root, its symlink followed.
    func target(_ e: FileBrowser.Entry) -> String {
        if let link = e.link { return FileBrowser.resolve(link, in: path) }
        return path == "/" ? "/" + e.name : path + "/" + e.name
    }

    func go(_ p: String) { selection = []; path = p }
    func open(_ e: FileBrowser.Entry) { go(target(e)) }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            entries = try await FileBrowser.list(root, path)
            problem = nil
        } catch {
            entries = []
            problem = "\(error)"
        }
    }

    /// Copies the file to a temporary folder and opens it with its Mac app.
    func openOnMac(_ e: FileBrowser.Entry) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Harbor Files/\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(e.name)
        model.act("files:\(file.path)") { [root, path = target(e)] in
            try await FileBrowser.export(root, path, isDirectory: false, to: file)
            await MainActor.run { _ = NSWorkspace.shared.open(file) }
        }
    }

    func chooseUploads() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Add"
        panel.message = "Copy into \(title): \(path)"
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }

    /// Copies Mac files into the folder shown, then lists it again.
    func upload(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            loading = true
            do { try await FileBrowser.upload(urls, to: root, path) } catch { model.error = String(describing: error) }
            await load()
        }
    }

    func save(_ e: FileBrowser.Entry) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = e.isDirectory ? "\(e.name).tar.gz" : e.name
        panel.message = "From \(title): \(target(e))"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.act("files:\(url.path)") { [root, path = target(e)] in
            try await FileBrowser.export(root, path, isDirectory: e.isDirectory, to: url)
        }
    }
}
