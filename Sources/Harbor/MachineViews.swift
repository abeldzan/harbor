import HarborCore
import SwiftUI

/// Linux machines (`Machines`): each a distribution with the user's account, shown and run like a container.
struct MachinesList: View {
    @Environment(AppModel.self) private var model
    @State private var creating = false
    @State private var deleting: ContainerView?

    var body: some View {
        let machines = model.machines
        let pending = model.busy.filter { $0.hasPrefix("new-machine:") }.map { String($0.dropFirst(12)) }.sorted()
        List(selection: model.selection(.machines)) {
            ForEach(machines) { m in MachineRow(machine: m) { deleting = m }.tag(m.id) }
            ForEach(pending, id: \.self) { name in
                ItemRow(title: name, subtitle: "Creating…", busy: true) { Image(systemName: SidebarItem.machines.symbol).frame(width: Metrics.rowIcon) } actions: {}
                    .selectionDisabled()
            }
        }
        .environment(\.defaultMinListRowHeight, Metrics.listRow)
        .overlay {
            if model.loaded, machines.isEmpty, pending.isEmpty, model.serviceProblem == nil {
                ContentUnavailableView {
                    Label("No machines yet", systemImage: SidebarItem.machines.symbol)
                } description: {
                    Text("A Linux machine is a full distribution with your user, sudo, and your Mac's files at /Users.")
                } actions: {
                    Button("New Machine…") { creating = true }.buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Machines")
        .navigationSubtitle(model.loaded ? "\(machines.filter(\.isRunning).count) running" : "")
        .toolbar {
            ToolbarItem {
                Button { creating = true } label: { Label("New Machine", systemImage: "plus") }.help("New Linux machine")
            }
        }
        .sheet(isPresented: $creating) { NewMachineSheet() }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { m in
            Button("Delete Machine", role: .destructive) { model.removeMachine(m) }
        } message: { _ in
            Text("Everything in it outside /Users and /Volumes is deleted. This can't be undone.")
        }
    }
}

struct MachineRow: View {
    @Environment(AppModel.self) private var model
    let machine: ContainerView
    let onDelete: () -> Void

    var body: some View {
        let m = machine
        let distro = Machines.distros.first { $0.id == m.machine }?.name ?? m.image
        ItemRow(title: m.name, subtitle: m.isRunning ? "\(distro) · \(m.domain)" : "\(distro) · stopped", dimmed: !m.isRunning,
                busy: model.busy.contains(m.id), emulated: m.isEmulated) {
            ImageBadge(image: m.image, imageID: m.imageID, dim: !m.isRunning, dot: m.isRunning ? .green : nil)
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
    @State private var name = ""
    @State private var distro = Machines.distros[0]
    @State private var x86 = false

    var body: some View {
        let taken = model.containers.contains { $0.name == name }
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text(distro.id))
                Picker("Distribution", selection: $distro) {
                    ForEach(Machines.distros) { Text($0.name).tag($0) }
                }
                Toggle("Intel (x86-64)", isOn: distro.x86Only ? .constant(true) : $x86)
                    .disabled(distro.x86Only)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if !name.isEmpty, !Machines.isValidName(name) {
                        Text("Use lowercase letters, digits and dashes.").foregroundStyle(.red)
                    } else if taken {
                        Text("A container or machine is already named \(name).").foregroundStyle(.red)
                    }
                    Text("Your user \(NSUserName()) with sudo, your Mac's files at /Users, and the name \(effectiveName).\(Harbor.domain). Intel machines run through translation, slower than Apple silicon ones.")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    model.createMachine(effectiveName, distro, x86: x86 || distro.x86Only)
                    dismiss()
                }
                .disabled(!Machines.isValidName(effectiveName) || model.containers.contains { $0.name == effectiveName })
            }
        }
    }

    var effectiveName: String { name.isEmpty ? distro.id : name }
}

/// A machine's Terminal tab: a login shell as the user, in their home folder.
struct MachineTerminal: View {
    let machine: ContainerView

    var body: some View {
        ProcessTerminal(title: machine.name) { [name = machine.name] in
            (Daemon.dockerCLI, ["-H", "unix://\(Harbor.socketPath)"] + Machines.shell(name))
        }
    }
}
