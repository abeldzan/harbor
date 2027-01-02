import HarborCore
import SwiftUI

/// Linux machines (`Machines`): each a distribution with the user's account, shown and run like a container.
struct MachinesList: View {
    @Environment(AppModel.self) private var model
    @State private var creating = false
    @State private var deleting: ContainerView?
    @State private var deletingDesktop: Desktop?
    @State private var renaming: String?
    @State private var newName = ""

    var body: some View {
        let machines = model.vmUp ? model.machines : []
        let pending = model.busy.filter { $0.hasPrefix("new-machine:") }.map { String($0.dropFirst(12)) }.sorted()
        List(selection: model.selection(.machines)) {
            ForEach(machines) { m in MachineRow(machine: m, onRename: { rename(m.name) }) { deleting = m }.tag(m.id) }
            ForEach(model.desktops) { d in DesktopRow(desktop: d, onRename: { rename(d.name) }) { deletingDesktop = d }.tag("desktop:\(d.name)") }
            ForEach(model.desktopProgress.sorted { $0.key < $1.key }, id: \.key) { name, line in
                ItemRow(title: name, subtitle: line, busy: true, desktop: true) { PendingBadge(name: name) } actions: {}
                    .selectionDisabled()
            }
            ForEach(pending, id: \.self) { name in
                ItemRow(title: name, subtitle: "Creating…", busy: true) { PendingBadge(name: name) } actions: {}
                    .selectionDisabled()
            }
        }
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .overlay {
            let empty = machines.isEmpty && pending.isEmpty && model.desktops.isEmpty && model.desktopProgress.isEmpty
            if empty, !model.vmUp {
                LinuxVMDown(section: .machines)
            } else if empty, model.listed {
                ContentUnavailableView {
                    Label("No machines yet", systemImage: SidebarItem.machines.symbol)
                } description: {
                    Text("A Linux machine is a full distribution with your user, sudo, and your Mac's files at /Users, with or without a desktop. Windows 11 can be one too.")
                } actions: {
                    Button("New Machine…") { creating = true }.buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Machines")
        .navigationSubtitle(model.listed || !model.vmUp ? "\(model.runningMachines) running" : "")
        .toolbar {
            ToolbarItemGroup {
                if model.busy.contains(where: { $0.hasPrefix("import:") }) { ProgressView().controlSize(.small) }
                Button { model.importDesktop() } label: { Label("Import Machine", systemImage: "square.and.arrow.down") }.help("Import a machine with a desktop that Harbor exported")
                Button { creating = true } label: { Label("New Machine", systemImage: "plus") }.help("New machine")
            }
        }
        .sheet(isPresented: $creating) { NewMachineSheet() }
        .alert("Rename \(renaming ?? "")", isPresented: .init(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let old = renaming { model.renameMachine(old, to: newName.trimmingCharacters(in: .whitespaces)) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Lowercase letters, digits and dashes. Its address becomes NAME.\(Harbor.domain).")
        }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { m in
            Button("Delete Machine", role: .destructive) { model.removeMachine(m) }
        } message: { _ in
            Text("Everything in it outside /Users and /Volumes is deleted, and its snapshots. This can't be undone.")
        }
        .confirmationDialog("Delete \(deletingDesktop?.name ?? "")?", isPresented: .init(get: { deletingDesktop != nil }, set: { if !$0 { deletingDesktop = nil } }), presenting: deletingDesktop) { d in
            Button("Delete Machine", role: .destructive) { model.remove(d) }
        } message: { d in
            let kept = Desktops.disks(d).filter(\.isElsewhere)
            Text(kept.isEmpty ? "\(d.disks == nil ? "Its disk, with everything on it, is" : "Its disks, with everything on them, are") deleted. Your Mac's files in /Users and /Volumes stay. This can't be undone."
                 : "Its own disk, with everything on it, is deleted, and so are others in Harbor's folder. This can't be undone. These stay: \(kept.map(\.file.path).formatted()).")
        }
    }

    func rename(_ name: String) {
        newName = name
        renaming = name
    }
}

/// The logo of a machine that is still being made.
private struct PendingBadge: View {
    @Environment(AppModel.self) private var model
    let name: String

    var body: some View {
        ImageBadge(image: model.pendingLogos[name] ?? "", symbol: SidebarItem.machines.symbol, isSystem: true)
    }
}

struct MachineRow: View {
    @Environment(AppModel.self) private var model
    let machine: ContainerView
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let m = machine
        let system = Machines.distros.first { $0.id == m.machine }
        let distro = system?.name ?? m.image
        ItemRow(title: m.name, subtitle: m.isRunning ? "\(distro) · \(m.domain)" : "\(distro) · stopped", dimmed: !m.isRunning,
                busy: model.busy.contains(m.id), emulated: m.isEmulated) {
            ImageBadge(image: system?.logo ?? m.image, imageID: m.imageID, dim: !m.isRunning, dot: m.isRunning ? .green : nil, isSystem: system != nil)
        } actions: {
            if m.isRunning {
                RowAction("terminal", "Open a shell in \(m.name)") { openShell() }
                RowAction("stop.fill", "Stop \(m.name)") { model.stop(m) }
            } else {
                RowAction("play.fill", "Start \(m.name)") { model.start(m) }
            }
            RowAction("trash", "Delete \(m.name)", action: onDelete)
        }
        .contextMenu {
            if m.isRunning {
                Button("Open Shell") { openShell() }
                Button("Stop") { model.stop(m) }
                Button("Restart") { model.restart(m) }
            } else {
                Button("Start") { model.start(m) }
            }
            Divider()
            Button("Copy Domain") { copy(m.domain) }
            Button("Copy IP Address") { copy(m.ipAddress ?? "") }.disabled(m.ipAddress == nil)
            Divider()
            Button("Rename…", action: onRename)
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }

    func openShell() {
        model.selections[.machines] = [machine.id]
        model.tab = .terminal
    }
}

struct NewMachineSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    private enum Kind { case terminal, desktop, iso }
    @State private var name = ""
    @State private var kind = Kind.terminal
    @State private var distro = Machines.distros[0]
    @State private var x86 = false
    @State private var system = Desktops.systems[0]
    @State private var gpu = true
    @State private var iso: URL?
    /// Why the ISO that was chosen can't be used.
    @State private var isoProblem: String?
    @State private var bridges: [(id: String, name: String)] = []
    @State private var onNetwork = false
    @State private var autostart = false
    @State private var password = ""
    @State private var memoryGiB = Desktops.defaultMemoryGiB
    @State private var diskGiB = Desktops.defaultDiskGiB
    /// Where the disk of one from an ISO goes. Missing: with the rest of it.
    @State private var folder: URL?

    var body: some View {
        Form {
            Section {
                Picker("Kind", selection: $kind) {
                    Text("Terminal").tag(Kind.terminal)
                    Text("Desktop").tag(Kind.desktop)
                    Text("Your Own ISO").tag(Kind.iso)
                }
                .pickerStyle(.segmented)
                if ownISO {
                    LabeledContent {
                        Button("Choose…", action: chooseISO)
                    } label: {
                        Text(iso?.lastPathComponent ?? "ISO file").lineLimit(1).truncationMode(.middle)
                        if let isoProblem { Text(isoProblem).foregroundStyle(.red) } else { Text(iso == nil ? "Choose it, or drop it here. It has to be for ARM (arm64 or aarch64)." : "\(effectiveName) starts from it, and you install the system on its screen.") }
                    }
                }
                TextField("Name", text: $name, prompt: Text(defaultName))
                if hasDesktop, !ownISO {
                    Picker("System", selection: $system) {
                        ForEach(Desktops.systems) { Text("\($0.name) (\($0.detail))").tag($0) }
                    }
                    Picker("Processor", selection: system.x86Only || system.isWindows ? .constant(system.x86Only) : $x86) {
                        Text("ARM (as fast as your Mac)").tag(false)
                        Text("Intel x86-64 (translated, slower)").tag(true)
                    }
                    .disabled(system.x86Only || system.isWindows)
                    if system.isWindows { Toggle("Use the Mac's GPU", isOn: $gpu) }
                    SecureField("Password", text: $password, prompt: Text("Required"))
                } else if !hasDesktop {
                    Picker("Distribution", selection: $distro) {
                        ForEach(Machines.distros) { Text($0.name).tag($0) }
                    }
                    Toggle("Intel (x86-64)", isOn: distro.x86Only ? .constant(true) : $x86)
                        .disabled(distro.x86Only)
                }
            } footer: {
                if !hasDesktop { footer }
            }
            if ownISO {
                Section {
                    Toggle(isOn: $onNetwork) {
                        Text("On your home network")
                        Text("Phones, TVs and computers at home reach it, so give it good passwords.")
                    }
                    .disabled(bridges.isEmpty)
                    Toggle(isOn: $autostart) {
                        Text("Start by itself")
                        Text("Each time Harbor opens, such as when you log in.")
                    }
                } header: {
                    Text("For a NAS or Another Server")
                }
            }
            if hasDesktop {
                Section {
                    Picker("Memory", selection: $memoryGiB) {
                        ForEach(memorySizes, id: \.self) { Text("Up to \($0) GB").tag($0) }
                    }
                    Picker("Disk", selection: $diskGiB) {
                        ForEach([32, 64, 128, 256, 512], id: \.self) { Text("Up to \($0) GB").tag($0) }
                    }
                    if ownISO { DiskPlace(folder: $folder, name: effectiveName) }
                } footer: {
                    footer
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .dropDestination(for: URL.self) { files, _ in
            guard let file = files.first(where: { $0.pathExtension.lowercased() == "iso" }) else { return false }
            kind = .iso
            use(file)
            return true
        }
        .task { bridges = await Task.detached { Desktops.bridges() }.value }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    if ownISO, let iso {
                        model.createDesktop(effectiveName, iso: iso, memoryGiB: memoryGiB, diskGiB: diskGiB, in: folder, bridge: onNetwork ? Desktops.homeNetwork(bridges) : nil, autostart: autostart)
                    } else if hasDesktop {
                        model.createDesktop(effectiveName, system, password: password, memoryGiB: memoryGiB, diskGiB: diskGiB, x86: isX86, gpu: gpu)
                    } else {
                        model.createMachine(effectiveName, distro, x86: x86 || distro.x86Only)
                    }
                    dismiss()
                }
                .disabled(!isValid(effectiveName) || isTaken(effectiveName) || (ownISO ? iso == nil || isoProblem != nil : hasDesktop && password.isEmpty))
            }
        }
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !name.isEmpty, !isValid(name) {
                Text("Use lowercase letters, digits and dashes\(hasDesktop ? ", 40 at most" : "").").foregroundStyle(.red)
            } else if !name.isEmpty, isTaken(name) {
                Text("A container or machine is already named \(name).").foregroundStyle(.red)
            }
            if ownISO, let warning = Desktops.tooLarge(gib: diskGiB, in: folder) { Label(warning, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor) }
            Group {
                if ownISO {
                    Text("Memory and disk space are only taken as it uses them. The disk is for the system: add your hard drives in its Settings, once that's installed.")
                } else if hasDesktop, system.isWindows {
                    Text("The password is for your user \(Desktops.defaultUser) in Windows. Downloads \(ByteCountFormatter.string(fromByteCount: system.download(x86: false), countStyle: .file)) from Microsoft the first time, then installs, which takes several minutes. It needs about 30 GB on your Mac and a Windows 11 Pro license of your own. Programs made for Intel run too; Windows translates them.")
                    if gpu { Text("With the Mac's GPU, video and windows are smoother. Microsoft hasn't signed Harbor's driver for it yet, so Windows runs in test mode: it says so in a corner of the screen, and accepts other drivers Microsoft hasn't signed.") }
                } else if hasDesktop {
                    Text("The password is for your user \(Desktops.defaultUser) in Linux. Downloads \(ByteCountFormatter.string(fromByteCount: system.download(x86: isX86), countStyle: .file)) the first time, then installs, which takes \(isX86 ? "longer than on ARM, since Intel programs run through translation" : "a few minutes"). Memory and disk space are only taken as Linux uses them. Share your Mac's folders with it in its Settings.")
                } else {
                    Text("Your user \(NSUserName()) with sudo, your Mac's files at /Users, and the name \(effectiveName).\(Harbor.domain). Intel machines run through translation, slower than Apple silicon ones.")
                }
            }
            .foregroundStyle(.secondary)
        }
        .font(.caption)
    }

    var hasDesktop: Bool { kind != .terminal }
    var ownISO: Bool { kind == .iso }
    func chooseISO() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]
        panel.message = "Choose the ISO of a Linux for ARM."
        panel.directoryURL = iso?.deletingLastPathComponent() ?? .downloadsDirectory
        if panel.runModal() == .OK, let url = panel.url { use(url) }
    }
    func use(_ file: URL) {
        iso = file
        isoProblem = nil
        Task {
            // It reads all of one that isn't for this Mac.
            let problem = await Task.detached { () -> String? in
                do { try Desktops.checkISO(file, name: file.lastPathComponent); return nil } catch { return "\(error)" }
            }.value
            if iso == file { isoProblem = problem }
        }
    }

    var isX86: Bool { ownISO || hasDesktop && system.isWindows ? false : x86 || hasDesktop && system.x86Only }
    var defaultName: String {
        let base = ownISO ? iso.map { Desktops.name(forISO: $0.lastPathComponent) } ?? "nas" : hasDesktop ? "\(system.id)-\(isX86 ? "intel" : "desktop")" : distro.id
        return isTaken(base) ? (2...).lazy.map { "\(base)-\($0)" }.first { !isTaken($0) }! : base
    }
    var effectiveName: String { name.isEmpty ? defaultName : name }
    /// Up to three quarters of the Mac's memory.
    var memorySizes: [Int] { Desktops.memorySizes }
    func isValid(_ name: String) -> Bool { hasDesktop ? Desktops.isValidName(name) : Machines.isValidName(name) }
    func isTaken(_ name: String) -> Bool {
        model.containers.contains { $0.name == name } || model.desktops.contains { $0.name == name } || model.desktopProgress[name] != nil
    }
}

/// A machine's Terminal tab: a login shell as the user, in their home folder. hb opens it, once the machine is set up.
struct MachineTerminal: View {
    let machine: ContainerView

    var body: some View {
        ProcessTerminal(title: machine.name) { [name = machine.name] in
            (Daemon.hbPath, ["shell", name])
        }
    }
}
