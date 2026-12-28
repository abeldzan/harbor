import HarborCore
import ServiceManagement
import SwiftUI

/// A desktop's settings, in the order somebody setting up a server goes through them, and how to reach it.
struct DesktopSettings: View {
    @Environment(AppModel.self) private var model
    let desktop: Desktop
    let state: Desktops.State
    /// Its web page, if it has one.
    let page: URL?
    /// Those the Mac has that it can be on a network by. Missing until they're known.
    @State private var bridges: [(id: String, name: String)]?
    @State private var needsRestart = false
    @State private var mac: Unattended?
    @State private var login = SMAppService.mainApp.status
    /// The drives that are connected. Missing until they're known.
    @State private var connected: [Drive]?
    /// What Harbor's helper says to opening its drives. Missing: nobody has allowed it to.
    @State private var helper: DriveHelper.Answer?
    @State private var asksAdmin = false
    @State private var addingDrive = false
    @State private var removingISO = false
    @State private var showsPowerCut = false

    var body: some View {
        let d = desktop
        Form {
            overview
            access
            drives
            folders
            Section("Resources") {
                Picker("Processors", selection: setting(\.cpus)) {
                    ForEach(1...ProcessInfo.processInfo.activeProcessorCount, id: \.self) { Text("\($0)").tag($0) }
                }
                Picker(selection: setting(\.memoryMiB)) {
                    ForEach(Set(Desktops.memorySizes + [d.memoryMiB / 1024]).sorted(), id: \.self) { Text("Up to \($0) GB").tag($0 * 1024) }
                } label: {
                    Text("Memory")
                    Text("What it doesn't use stays with your Mac.")
                }
            }
            if d.isISO, installed || Desktops.hasISO(d) { ownSystem }
            about
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) { if needsRestart, state == .running { restartBar } }
        .task {
            bridges = await Task.detached { Desktops.bridges() }.value
            await readMac()
        }
        // Its own changes, those of hb and AI agents, and each time it starts.
        .task(id: "\(d.hashValue) \(state == .running) \(model.isBusy(d))") { needsRestart = await Task.detached { Desktops.needsRestart(d) }.value }
        .task(id: d.drives) {
            await readHelper()
            guard d.drives?.isEmpty == false else { return }
            while !Task.isCancelled {
                let now = await Task.detached { Drives.found(taken: [:]).map(\.drive) }.value
                if connected != nil, now != connected { await readHelper() }
                connected = now
                try? await Task.sleep(for: .seconds(5))
            }
        }
        // Back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await readMac(); await readHelper() } }
        .sheet(isPresented: $addingDrive) { AddDriveSheet(desktop: d) { drive in change { $0.drives = ($0.drives ?? []) + [drive] } } }
    }

    /// An ISO's system can also be on a drive it was given.
    private var installed: Bool { !desktop.isISO || Desktops.hasSystem(desktop) || desktop.drives?.isEmpty == false }

    // MARK: What it is, and how to reach it

    private var overview: some View {
        let d = desktop
        return Section {
            DetailHeader(title: d.name, subtitle: "\(status) · \(d.systemName)") { DesktopBadge(desktop: d, state: state, size: Metrics.headerIcon) }
            if !installed {
                LabeledContent {
                    Button("Show Screen") { model.desktopTab = .screen }
                } label: {
                    Text("Next, install the system")
                    Text(state == .running ? "Its installer is on the Screen tab. Choose the only disk there, which is \(d.name)'s own." : "Start \(d.name), and its installer comes up on the Screen tab.")
                }
            }
            if let page {
                LabeledContent("Web page") {
                    HStack {
                        Text(String(page.absoluteString.dropLast())).textSelection(.enabled)  // without its last slash
                        Button("Open") { NSWorkspace.shared.open(page) }
                    }
                }
            }
            if d.bridge != nil || d.homeAddress != nil {
                LabeledContent("Address on your network") {
                    if let home = d.homeAddress { Text(home).monospacedDigit().textSelection(.enabled).copyable(home) } else { Text(state != .running ? "Your router gives it one when it starts" : needsRestart ? "Once you restart it" : "Waiting for your router…") }
                }
            }
            LabeledContent("Address on this Mac") { Text(d.domain).textSelection(.enabled).copyable(d.domain) }
        }
    }

    // MARK: Being there for others

    private var access: some View {
        let d = desktop, missing = d.bridge != nil && bridges?.contains { $0.id == d.bridge } == false
        let wifi = bridges?.contains { $0.id == d.bridge && $0.name == "Wi-Fi" } == true
        return Section {
            Toggle(isOn: .init(get: { d.bridge != nil }, set: { on in change { $0.bridge = on ? Desktops.homeNetwork(bridges ?? []) : nil } })) {
                Text("On your home network")
                Text(d.bridge != nil ? "Phones, TVs and computers at home reach it, so give it good passwords.\(wifi ? " By Wi-Fi, that's whichever network this Mac is on." : "") This Mac doesn't go to sleep by itself while it runs."
                     : bridges?.isEmpty == true ? "This Mac isn't on a network that \(d.name) can join."
                     : d.homeAddress != nil ? "Others at home still reach it, until you restart it."
                     : "Only this Mac reaches it now. Turn this on for phones, TVs and computers at home.")
            }
            .disabled(d.bridge == nil && bridges?.isEmpty != false)
            if let bridges, d.bridge != nil, bridges.count > 1 || missing {
                Picker(selection: setting(\.bridge)) {
                    ForEach(bridges, id: \.id) { Text($0.name).tag(String?.some($0.id)) }
                    if missing, let b = d.bridge { Text("\(b) (not there now)").tag(String?.some(b)) }
                } label: {
                    Text("Connected by")
                    if missing { Text("This Mac doesn't have that network now, so \(d.name) can't start.").foregroundStyle(.orange) }
                }
            }
            Toggle(isOn: .init(get: { d.autostart == true }, set: { on in change { $0.autostart = on ? true : nil } })) {
                Text("Start by itself")
                Text("Each time Harbor opens, such as when you log in.")
            }
            if d.autostart == true {
                if login != .enabled {
                    LabeledContent {
                        if login == .requiresApproval { Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() } } else { Button("Turn On") { openAtLogin() } }
                    } label: {
                        Label(login == .requiresApproval ? "macOS waits for your approval to open Harbor when you log in" : "Harbor doesn't open when you log in", systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
                if let mac { afterPowerCut(mac) }
            }
        } header: {
            Text("Access")
        }
    }

    /// What's still between a power cut and having it back with nobody there.
    private func afterPowerCut(_ mac: Unattended) -> some View {
        let d = desktop, hasDrives = d.drives?.isEmpty == false, locked = hasDrives && helper != .works
        let alone = mac.startsUp != false && mac.logsIn && login == .enabled && !locked
        return DisclosureGroup(isExpanded: $showsPowerCut) {
            VStack(alignment: .leading, spacing: 10) {
                if let on = mac.startsUp {
                    step("This Mac starts up again", done: on, on ? nil : "In Energy, turn on “Start up automatically after a power failure”.", open: "Battery-Settings")
                }
                step("This Mac logs in by itself", done: mac.logsIn,
                     mac.logsIn ? nil : mac.fileVault ? "macOS only does that with FileVault off, and then whoever takes this Mac can read its disk. Otherwise, log in after a power cut."
                     : "In Users & Groups, choose yourself under “Automatically log in as”.", open: mac.fileVault ? nil : "Users-Groups-Settings")
                step("Harbor opens and starts \(d.name)", done: login == .enabled)
                if hasDrives { step("Its drives open without a password", done: !locked, !locked ? nil : helper == nil ? "Turn that on under Drives." : "See what's missing under Drives.") }
            }
            .padding(.vertical, 6)
        } label: {
            LabeledContent("After a power cut", value: alone ? "Comes back by itself" : "Waits for you")
                .contentShape(.rect)
                .onTapGesture { withAnimation { showsPowerCut.toggle() } }
        }
    }

    private func step(_ title: String, done: Bool, _ how: String? = nil, open pane: String? = nil) -> some View {
        LabeledContent {
            if !done, let pane { Button("Open Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.\(pane).extension")!) } }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let how { Text(how).font(.callout).foregroundStyle(.secondary) }
                }
            } icon: {
                Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(done ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .accessibilityLabel(done ? "Done" : "Not done")
            }
        }
    }

    // MARK: What it has of the Mac's

    private var drives: some View {
        let d = desktop, own = d.drives ?? []
        return Section {
            ForEach(own, id: \.self) { drive in
                let gone = connected?.contains(drive) == false
                HaveRow(symbol: gone ? "externaldrive.badge.xmark" : "externaldrive", title: drive.name, detail: "\(drive.size), serial number \(drive.serial)",
                        problem: gone ? "Not connected. \(d.name) can't start without it." : nil, remove: "Take \(drive.name) away from \(d.name)") { change { $0.drives?.removeAll { $0 == drive } } }
            }
            if !own.isEmpty { withoutPassword }
            Button("Add a Drive…") { addingDrive = true }
        } header: {
            Text("Drives")
        } footer: {
            Text(!installed ? "Add them once the system is installed. An installer can erase every drive it sees." : own.isEmpty ? "External hard drives and SSDs for \(d.name) alone, such as a NAS's."
                 : "While \(d.name) runs, your Mac can't use its drives.")
        }
    }

    @ViewBuilder private var withoutPassword: some View {
        let d = desktop, own = d.drives ?? []
        Toggle(isOn: .init(get: { helper != nil }, set: { on in
            changeHelper { on ? DriveHelper.allow(own) : DriveHelper.forget(own) ? "" : DriveHelper.remove() }
        })) {
            Text("Open without a password")
            Text(helper == nil ? "macOS asks for an administrator's password each time \(d.name) starts. Turn this on to be asked once, now. Programs you run on this Mac can then open these drives too, while \(d.name) is off."
                 : "Programs you run on this Mac can open these drives too, while \(d.name) is off.")
        }
        .disabled(asksAdmin)
        switch helper {
        case .needsAccess:
            LabeledContent {
                Button("Open Settings…") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: DriveHelper.program)])
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!)
                }
            } label: {
                Label("One step is left, in System Settings", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                Text("Under Full Disk Access, turn on Harbor Drives. If it isn't there, drag it into the list from the Finder window that opens too. Until then, macOS still asks for the password.")
            }
        case .lacks(let drive):
            LabeledContent {
                Button("Allow…") { changeHelper { DriveHelper.allow(own) } }.disabled(asksAdmin)
            } label: {
                Label("macOS still asks for the password for \(drive.name) (\(drive.serial))", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
            }
        case .fails(let why) where own.allSatisfy { connected?.contains($0) != false }:
            Label(why, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        default: EmptyView()
        }
    }

    private var folders: some View {
        let d = desktop, shares = Desktops.shareTags(d)
        return Section {
            ForEach(shares, id: \.path) { share in
                HaveRow(symbol: "folder", title: share.path, detail: Desktops.sharePlace(d, share.tag), remove: "Stop sharing \(share.path)") { change { $0.shares?.removeAll { $0 == share.path } } }
            }
            if d.isISO, !shares.isEmpty { command("See them in \(d.name)", "Again after each restart of \(d.name).", Desktops.mountShares) }
            Button("Share a Folder…") { addFolders() }
        } header: {
            Text("Shared Folders")
        } footer: {
            Text(shares.isEmpty ? "\(d.name) sees none of your Mac's files until you share a folder."
                 : d.isWindows ? "File Explorer shows them in the drive Mac (Z:), in This PC." : d.isISO ? "\(d.name) can change what's in them." : "Files in Linux shows them in the drive Mac.")
        }
    }

    // MARK: A system from an ISO

    private var ownSystem: some View {
        let d = desktop
        return Section {
            if installed { command("Faster video", "Media servers and players use your Mac's video hardware. Once, and again after Harbor updates.", Desktops.installVideo) }
            if Desktops.hasISO(d) {
                LabeledContent {
                    Button("Remove…") { removingISO = true }.disabled(!installed || model.isBusy(d))
                } label: {
                    Text("Installer")
                    Text(installed ? "Not needed once the system is installed." : "Install the system first, on \(d.name)'s Screen.")
                }
                .confirmationDialog("Is the system installed?", isPresented: $removingISO) {
                    Button(state == .running ? "Restart and Remove Installer" : "Remove Installer") { model.eject(d) }
                } message: {
                    Text("From then on \(d.name) starts only from its own disk. If its installer hasn't finished, it won't start any more. Your ISO file stays where it is.")
                }
            }
        } header: {
            Text("System")
        } footer: {
            if installed { Text("Harbor didn't set this system up, so it can't run commands in it. Log in to its terminal on the Screen tab first. Harbor then types the command there, and you press Return.") }
        }
    }

    /// Something to run in a system that Harbor can't run commands in.
    private func command(_ title: String, _ why: String, _ line: String) -> some View {
        LabeledContent {
            HStack {
                CopyButton(text: line)
                Button("Type on Its Screen") { model.type(line, on: desktop) }.disabled(state != .running)
            }
        } label: {
            Text(title)
            Text(why)
        }
    }

    // MARK: The rest

    private var about: some View {
        let d = desktop
        return Section("About") {
            if d.bridge == nil, d.homeAddress == nil { LabeledContent("IP address") { Text(d.address).monospacedDigit().textSelection(.enabled) } }
            if !d.user.isEmpty { LabeledContent("User") { Text(d.user).textSelection(.enabled) } }
            LabeledContent("Processor type", value: d.isX86 ? "Intel (x86-64), translated and slower" : "ARM (arm64)")
            if d.isWindows { LabeledContent("Graphics", value: d.gpu == true ? "The Mac's GPU (Windows runs in test mode)" : "No GPU") }
            if let disk = Desktops.diskUse(d) {
                LabeledContent("Disk", value: "\(disk.used.formatted(.byteCount(style: .file, spellsOutZero: false))) used of \(ByteCountFormatter.string(fromByteCount: disk.size, countStyle: .binary))")
            }
            if d.sharesFiles { LabeledContent("Mac's files", value: "/Users and /Volumes") }
        }
    }

    private var restartBar: some View {
        HStack {
            Text("\(desktop.name) uses your changes once you restart it here.")
            Spacer()
            Button("Restart") { model.restart(desktop) }.buttonStyle(.borderedProminent).disabled(model.isBusy(desktop))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var status: String {
        switch state {
        case .running: "Running"
        case .stopped: model.doing(desktop) ?? "Stopped"
        case .installing(let stage): stage
        case .incomplete: "Not installed"
        }
    }

    private func setting<T>(_ key: WritableKeyPath<Desktop, T>) -> Binding<T> {
        Binding(get: { desktop[keyPath: key] }, set: { new in change { $0[keyPath: key] = new } })
    }

    private func change(_ edit: (inout Desktop) -> Void) {
        // hb and AI agents change it too.
        var d = Desktops.list().first { $0.name == desktop.name } ?? desktop
        edit(&d)
        model.save(d)
    }

    private func readMac() async {
        login = SMAppService.mainApp.status
        mac = await Task.detached { Unattended.read() }.value
    }

    private func readHelper() async {
        let own = desktop.drives ?? []
        helper = await Task.detached { DriveHelper.state(own) }.value
    }

    /// `change` returns what went wrong, if anything.
    private func changeHelper(_ change: @escaping @Sendable () -> String) {
        asksAdmin = true
        Task {
            let problem = await Task.detached(operation: change).value
            if !problem.isEmpty { model.error = problem }
            await readHelper()
            asksAdmin = false
        }
    }

    private func openAtLogin() {
        do { try SMAppService.mainApp.register() } catch { model.error = "Could not have Harbor open at login: \(error.localizedDescription)" }
        login = SMAppService.mainApp.status
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Folders to share with \(desktop.name)"
        guard panel.runModal() == .OK else { return }
        change { _ = try? $0.share(panel.urls.map(\.path)) }
    }
}

/// A drive or folder of the Mac's that a desktop has, and a button to take it away.
private struct HaveRow: View {
    let symbol: String
    let title: String
    let detail: String
    var problem: String? = nil
    let remove: String
    let onRemove: () -> Void

    var body: some View {
        HStack {
            Image(systemName: symbol).foregroundStyle(.secondary)
            VStack(alignment: .leading) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.callout) }
            }
            Spacer()
            Button(action: onRemove) { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help(remove).accessibilityLabel(remove)
        }
    }
}

/// Which external drive a desktop gets. It says what's on each, since the desktop can erase it.
private struct AddDriveSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let desktop: Desktop
    let onAdd: (Drive) -> Void
    /// Missing until they're known.
    @State private var found: [Drives.Found]?
    @State private var chosen: Drive?
    @State private var mayErase = false

    var body: some View {
        let usable = found?.filter { $0.problem == nil } ?? [], others = found?.filter { $0.problem != nil } ?? []
        let pick = usable.first { $0.drive == chosen }
        Form {
            Section {
                if !usable.isEmpty {
                    Picker("Drive", selection: $chosen) {
                        ForEach(usable) { row($0).tag(Drive?.some($0.drive)) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } else {
                    ContentUnavailableView {
                        Label(found == nil ? "Looking for drives" : others.isEmpty ? "No external drive is connected" : "No drive \(desktop.name) can use", systemImage: "externaldrive")
                    } description: {
                        Text(found == nil ? "This takes a moment." : "Connect \(others.isEmpty ? "one" : "another"). It shows up here by itself.")
                    }
                }
            } header: {
                Text("Give \(desktop.name) a Drive")
            }
            if !others.isEmpty { Section("Can't Be Used") { ForEach(others) { row($0).foregroundStyle(.secondary) } } }
            if let pick {
                Section {
                    if !pick.volumes.isEmpty {
                        Toggle("\(desktop.name) may erase \(pick.volumes.map { "“\($0)”" }.formatted())", isOn: $mayErase).toggleStyle(.checkbox)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if !pick.volumes.isEmpty {
                            Label("There are files on this drive. A NAS usually erases a drive to set up its storage, so copy what you need somewhere else first.", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                        }
                        Text("\(desktop.name) gets the whole drive, and while it runs your Mac can't use it. macOS asks for an administrator's password each time it starts, unless you change that under Drives. If the drive is in a dock or enclosure, don't swap it for another of the same size: Harbor may take that for this one.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .frame(minHeight: 260)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add Drive") {
                    if let pick { onAdd(pick.drive) }
                    dismiss()
                }
                .disabled(pick == nil || pick?.volumes.isEmpty == false && !mayErase)
            }
        }
        .onChange(of: chosen) { mayErase = false }
        // What's on it may change too, once it's connected again.
        .onChange(of: pick?.volumes) { mayErase = false }
        .task {
            while !Task.isCancelled {
                let taken = Dictionary(model.desktops.flatMap { d in (d.drives ?? []).map { ($0, d.name) } }, uniquingKeysWith: { a, _ in a })
                let now = await Task.detached { Drives.found(taken: taken) }.value
                if now != found { found = now }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func row(_ f: Drives.Found) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(f.drive.name), \(f.drive.size)")
            Text(f.problem ?? (f.volumes.isEmpty ? "Your Mac finds no files on it" : "Has \(f.volumes.map { "“\($0)”" }.formatted())")).font(.callout).foregroundStyle(.secondary)
        }
    }
}
