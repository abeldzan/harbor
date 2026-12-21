import AppKit
import HarborCore
import ServiceManagement
import SwiftUI

/// The Settings window (⌘,): a System Settings–style sidebar of panes.
struct SettingsView: View {
    /// Reopens on the last pane used, like Apple's apps.
    @AppStorage("settings.tab") private var tab = SettingsPane.general.rawValue

    var body: some View {
        let pane = SettingsPane(rawValue: tab) ?? .general
        NavigationSplitView {
            List(SettingsPane.allCases, selection: .init(get: { pane }, set: { if let p = $0 { tab = p.rawValue } })) { p in
                Label {
                    Text(p.title)
                } icon: {
                    Tile(symbol: p.symbol, color: p.color, size: 22)
                }
                .tag(p)
            }
            .navigationSplitViewColumnWidth(190)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch pane {
                case .general: GeneralSettings()
                case .vm: VMSettings()
                case .appearance: AppearanceSettings()
                case .domains: DomainSettings()
                case .kubernetes: KubernetesSettings()
                case .about: AboutSettings()
                }
            }
            .navigationTitle(pane.title)
        }
        .frame(width: 720, height: 540)
        .onAppear {
            // HARBOR_UI=settings/<pane> opens a pane directly (screenshots).
            if let ui = ProcessInfo.processInfo.environment["HARBOR_UI"], ui.hasPrefix("settings/") { tab = String(ui.dropFirst(9)) }
        }
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, vm, appearance, domains, kubernetes, about
    var id: String { rawValue }
    var title: String { self == .vm ? "Linux VM" : rawValue.capitalized }
    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .vm: "cpu.fill"
        case .appearance: "textformat"
        case .domains: "globe"
        case .kubernetes: "cube.transparent.fill"
        case .about: "info"
        }
    }
    var color: Color {
        switch self {
        case .general: .gray
        case .vm: .orange
        case .appearance: .blue
        case .domains: .green
        case .kubernetes: .indigo
        case .about: .secondary
        }
    }
    var subtitle: String {
        switch self {
        case .general: "Point docker and docker compose at Harbor."
        case .vm: "The Linux VM that runs every container and Kubernetes."
        case .appearance: "Fonts for logs and terminals."
        case .domains: "Reach containers by name from this Mac."
        case .kubernetes: "A local Kubernetes cluster (k3s) in Harbor's Linux VM."
        case .about: "Versions."
        }
    }
}

/// One settings pane: a header like System Settings', then a grouped form.
private struct Pane<Content: View>: View {
    let pane: SettingsPane
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form {
            Section {
                DetailHeader(title: pane.title, subtitle: pane.subtitle) { Tile(symbol: pane.symbol, color: pane.color, size: Metrics.headerIcon) }
            }
            content()
        }
        .formStyle(.grouped)
    }
}

// MARK: General

private struct GeneralSettings: View {
    @State private var current = DockerContext.current
    @State private var cli = Daemon.cliInstalled
    @State private var hb = Daemon.hbInstalled
    @State private var output = ""

    var body: some View {
        Pane(pane: .general) {
            Section {
                LabeledContent("Docker context") {
                    if current == Harbor.name {
                        Label("Harbor is active", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        HStack(spacing: 8) {
                            Text(current.map { "Using \($0)" } ?? "Not set").foregroundStyle(.secondary)
                            Button("Use Harbor") {
                                output = Daemon.installDockerContext(use: true)
                                current = DockerContext.current
                            }
                        }
                    }
                }
                LabeledContent("docker command") {
                    if cli {
                        Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Install") {
                            output = Daemon.linkCLI()
                            cli = Daemon.cliInstalled
                            hb = Daemon.hbInstalled
                        }
                    }
                }
                LabeledContent("hb command") {
                    if hb {
                        Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Install") {
                            output = Daemon.linkCLI()
                            cli = Daemon.cliInstalled
                            hb = Daemon.hbInstalled
                        }
                    }
                }
                LabeledContent("Socket") {
                    HStack(spacing: 6) {
                        Text(Harbor.socketPath).textSelection(.enabled).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button { copy("unix://\(Harbor.socketPath)") } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless)
                            .help("Copy DOCKER_HOST value")
                    }
                }
            } footer: {
                Text("The docker and docker compose commands talk to Harbor while its context is active. Without Docker installed, Install links Harbor's own into /usr/local/bin (macOS asks for your password). hb opens a shell in a machine, container or pod from any terminal: run hb to see what it does.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !output.isEmpty, current != Harbor.name || !cli || !hb {
                Section { Text(output).font(.caption.monospaced()).foregroundStyle(.secondary) }
            }
            Section {
                Toggle("Open at login", isOn: .init(get: { login == .enabled || login == .requiresApproval }, set: setLogin))
                Toggle("Show in menu bar", isOn: $showMenuBarExtra)
                if login == .requiresApproval {
                    LabeledContent("Waiting for your approval in Login Items") {
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
            } footer: {
                Text("Harbor serves Docker, container names and ports while it's open, so they're ready as soon as you log in. With the window closed, the menu bar menu keeps containers a click away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if dockerDesktop {
                Section {
                    LabeledContent("Docker Desktop") {
                        if let importing {
                            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(importing).foregroundStyle(.secondary) }
                        } else {
                            Button("Import Images and Volumes") { importFromDockerDesktop() }
                        }
                    }
                    if !imported.isEmpty { Text(imported).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                } footer: {
                    Text("Copies Docker Desktop's images, and the volumes Harbor doesn't have, while Docker Desktop is running. Containers aren't copied: docker compose up recreates them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Ports reachable from other devices", isOn: $exposeToNetwork)
            } footer: {
                Text(exposeToNetwork
                     ? "Ports published on all addresses (-p 8080:80) also answer phones and other computers on your network, as with Docker Desktop. Ports published on 127.0.0.1 stay on this Mac."
                     : "Published ports answer only this Mac; other devices on your network are turned away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Machines reach this Mac's private servers", isOn: $macLoopback)
            } footer: {
                Text(macLoopback
                     ? "host.harbor.local:PORT in machines, containers and Linux desktops also reaches servers that listen only on this Mac (127.0.0.1 or ::1). Not in sandbox machines, nor Harbor's own."
                     : "host.harbor.local:PORT reaches only servers that listen on every address of this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { dockerDesktop = await Task.detached { DockerDesktop.isRunning }.value }
        .onAppear {
            current = DockerContext.current
            cli = Daemon.cliInstalled
            hb = Daemon.hbInstalled
            login = SMAppService.mainApp.status
        }
    }

    @State private var login = SMAppService.mainApp.status
    @State private var dockerDesktop = false
    @State private var importing: String?
    @State private var imported = ""
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    @AppStorage("ports.exposeToNetwork") private var exposeToNetwork = true
    @AppStorage("ports.macLoopback") private var macLoopback = true

    func importFromDockerDesktop() {
        importing = "Starting…"
        Task {
            do {
                imported = try await DockerDesktop.importAll { line in Task { @MainActor in importing = line } }
            } catch {
                imported = "Import stopped: \(error)"
            }
            importing = nil
        }
    }

    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            output = "Could not change Open at login: \(error.localizedDescription)"
        }
        login = SMAppService.mainApp.status
    }
}

enum DockerContext {
    /// The docker CLI's current context, from ~/.docker/config.json (nil means "default").
    static var current: String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".docker/config.json")
        guard let data = try? Data(contentsOf: url),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["currentContext"] as? String
    }
}

// MARK: Appearance

private struct AppearanceSettings: View {
    @AppStorage(FontPrefs.Key.logsFamily) private var logsFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.logsSize) private var logsSize = FontPrefs.defaultLogsSize
    @AppStorage(FontPrefs.Key.logsSpacing) private var lineSpacing = FontPrefs.defaultLineSpacing
    @AppStorage(FontPrefs.Key.terminalFamily) private var terminalFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.terminalSize) private var terminalSize = FontPrefs.defaultTerminalSize

    var body: some View {
        Pane(pane: .appearance) {
            Section("Logs") {
                FontRow(family: $logsFamily, size: $logsSize)
                LabeledContent("Line spacing") {
                    HStack {
                        Slider(value: $lineSpacing, in: 0...10, step: 1).frame(width: 160)
                        Text("\(Int(lineSpacing)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 36, alignment: .trailing)
                    }
                }
                Preview(
                    font: FontPrefs.font(logsFamily, logsSize), spacing: lineSpacing,
                    lines: ["2026-12-17 00:41:23 UTC  LOG:  database system is ready", "INFO  server listening addr=0.0.0.0:8080"])
            }
            Section("Terminal") {
                FontRow(family: $terminalFamily, size: $terminalSize)
                Preview(font: FontPrefs.font(terminalFamily, terminalSize), spacing: 0, lines: ["/app # ls -la", "drwxr-xr-x  4 root root  128 Dec 17 00:41 ."])
            }
            Section {
                HStack {
                    Spacer()
                    Button("Restore Defaults") {
                        logsFamily = FontPrefs.systemMono
                        logsSize = FontPrefs.defaultLogsSize
                        lineSpacing = FontPrefs.defaultLineSpacing
                        terminalFamily = FontPrefs.systemMono
                        terminalSize = FontPrefs.defaultTerminalSize
                    }
                }
            }
        }
    }
}

/// Font family picker (installed monospaced fonts) and a size stepper.
private struct FontRow: View {
    @Binding var family: String
    @Binding var size: Double

    var body: some View {
        Picker("Font", selection: $family) {
            ForEach(FontPrefs.monospacedFamilies, id: \.self) { f in
                Text(f).font(Font(FontPrefs.font(f, 13))).tag(f)
            }
        }
        LabeledContent("Size") {
            Stepper(value: $size, in: 9...24, step: 1) {
                Text("\(Int(size)) pt").monospacedDigit()
            }
        }
    }
}

/// A sample of how text will look in the pane.
private struct Preview: View {
    let font: NSFont
    let spacing: Double
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(lines, id: \.self) { Text($0).font(Font(font)).lineLimit(1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .accessibilityLabel("Font preview")
    }
}

// MARK: Domains

private struct DomainSettings: View {
    @Environment(AppModel.self) private var model
    @State private var installed = Daemon.resolverInstalled

    var body: some View {
        Pane(pane: .domains) {
            Section {
                LabeledContent("Compose services", value: "service.project.\(Harbor.domain)")
                LabeledContent("Containers", value: "name.\(Harbor.domain)")
            } header: {
                Text("Names")
            }
            Section {
                LabeledContent("This Mac") {
                    if installed {
                        Label("Enabled", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Enable…") {
                            let out = Daemon.installResolver()
                            installed = Daemon.resolverInstalled
                            if !installed { model.error = out.isEmpty ? "Domains were not enabled." : out }
                        }
                    }
                }
            } footer: {
                Text("Adds /etc/resolver/\(Harbor.domain) so browsers and tools on this Mac reach containers by name. Asks for your password once.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Certificate") {
                    if !authorityExists {
                        Text("Made when a container serves web pages").foregroundStyle(.secondary)
                    } else if trusted {
                        HStack {
                            Label("Trusted", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                            Button("Remove Trust…") { confirmUntrust = true }
                        }
                    } else {
                        Button(working ? "Waiting for Your Password…" : "Trust…") { change { try await AuthorityTrust.trust() } }
                            .disabled(working)
                    }
                }
                if authorityExists {
                    LabeledContent("Authority") {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([HTTPS.authorityFile]) }.buttonStyle(.link)
                    }
                }
            } header: {
                Text("HTTPS")
            } footer: {
                Text("Every name that serves web pages also answers on https://, with a certificate from Harbor's own authority. Trusting it, once, lets browsers open those pages without a warning. It can vouch only for \(Harbor.domain) names; its key never leaves the Linux VM.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: reload)
        .confirmationDialog("Stop trusting Harbor's certificate authority?", isPresented: $confirmUntrust) {
            Button("Remove Trust", role: .destructive) { change { try await AuthorityTrust.untrust() } }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("Browsers will warn again on https:// pages of containers.")
        }
    }

    @State private var authorityExists = false
    @State private var trusted = false
    @State private var working = false
    @State private var confirmUntrust = false

    func reload() {
        authorityExists = FileManager.default.fileExists(atPath: HTTPS.authorityFile.path)
        trusted = authorityExists && AuthorityTrust.isTrusted
    }

    /// Runs a keychain change (macOS asks for the password itself) and shows its error.
    func change(_ work: @escaping () async throws -> Void) {
        working = true
        Task {
            do { try await work() } catch { model.error = "\(error)" }
            working = false
            reload()
        }
    }
}

/// Harbor's HTTPS certificate authority in the user's trust settings.
enum AuthorityTrust {
    static var certificate: SecCertificate? {
        guard let pem = try? String(contentsOf: HTTPS.authorityFile, encoding: .utf8) else { return nil }
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: base64).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
    }

    /// Trusted when the system accepts it as an anchor: the user marked it so.
    static var isTrusted: Bool {
        guard let cert = certificate else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// Adds it to the login keychain as trusted for TLS; macOS asks for the user's password.
    static func trust() async throws {
        let keychain = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db").path
        try await security(["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", "-k", keychain, HTTPS.authorityFile.path])
    }

    static func untrust() async throws {
        try await security(["remove-trusted-cert", HTTPS.authorityFile.path])
    }

    static func security(_ args: [String]) async throws {
        let out: (Int32, String) = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do { try p.run() } catch { return (-1, "\(error)") }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
        guard out.0 == 0 else { throw HarborUIError(out.1.isEmpty ? "security \(args[0]) failed (\(out.0))" : out.1) }
    }
}

// MARK: Kubernetes

private struct KubernetesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        let busy = model.busy.contains("kubernetes")
        let k = model.kube
        Pane(pane: .kubernetes) {
            Section {
                Toggle(isOn: .init(get: { k != nil }, set: { model.setKubernetes($0) })) {
                    Text("Kubernetes")
                    Text(statusLine(busy: busy))
                }
                .disabled(busy)
                if let k, k.isRunning, !busy {
                    LabeledContent("Version", value: "k3s \(Kubernetes.version)")
                    if let ip = k.ip { LabeledContent("API server") { Text("https://\(ip):6443").monospacedDigit().textSelection(.enabled) } }
                    LabeledContent("kubectl context") { Text(Kubernetes.cluster).monospaced() }
                }
            } footer: {
                Text("Kubernetes runs in Harbor's Linux VM and uses its Docker, so pods can run images you build with docker. Pod and service IPs are reachable from this Mac. Turning it off stops the cluster and keeps what's deployed.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reset Cluster")
                        Text("Deletes everything deployed and starts a fresh cluster.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset…", role: .destructive) { confirmReset = true }.disabled(busy || k == nil)
                }
            }
        }
        .confirmationDialog("Reset the cluster?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { model.resetKubernetes() }
        } message: {
            Text("Everything deployed to it is deleted. Images are kept.")
        }
    }

    func statusLine(busy: Bool) -> String {
        if busy { return model.kube != nil ? "Working…" : "Starting…" }
        guard let k = model.kube else { return "Off" }
        return k.isRunning ? "Running" : "Starting…"
    }
}

// MARK: Linux VM

private struct VMSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("vm.cpus") private var cpus = VM.cpus
    @AppStorage("vm.memoryMiB") private var memoryMiB = VM.memoryMiB
    @AppStorage("vm.diskGiB") private var diskGiB = VM.diskGiB
    /// The data disk's filesystem, from the guest.
    @State private var disk: (size: Int, used: Int, free: Int)?
    @State private var diskIsExt4 = false
    @State private var confirmCompress = false
    /// What the running VM was started with; changes apply on restart.
    @State private var applied = (cpus: VM.cpus, memoryMiB: VM.memoryMiB)
    @State private var confirmRestart = false
    @State private var usage: [String: Any] = [:]
    @State private var onMac = 0
    @State private var cleaning: String?
    @State private var confirmClean: Cleanup?

    private let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    private let maxMemoryGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)

    enum Cleanup: String, Identifiable {
        case images = "Unused Images", buildCache = "Build Cache"
        var id: String { rawValue }
    }

    var body: some View {
        let restarting = model.busy.contains("service")
        Pane(pane: .vm) {
            Section {
                LabeledContent("Status") {
                    if restarting {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Starting…").foregroundStyle(.secondary) }
                    } else if let problem = model.serviceProblem {
                        HStack(spacing: 8) {
                            Text(problem).foregroundStyle(.orange)
                            Button("Start") { model.startService() }
                        }
                    } else {
                        Label("Running at \(VM.guestIP)", systemImage: "circle.fill")
                            .foregroundStyle(.green)
                            .symbolRenderingMode(.monochrome)
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Restart Linux VM")
                        Text("Running containers stop; those with a restart policy come back.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Restart…") { confirmRestart = true }.disabled(restarting || model.serviceProblem != nil)
                }
            }

            Section {
                LabeledContent("CPUs") {
                    Stepper(value: $cpus, in: 1...maxCPUs) { Text("\(cpus) of \(maxCPUs)").monospacedDigit() }
                }
                LabeledContent("Memory limit") {
                    HStack(spacing: 10) {
                        Slider(value: .init(get: { Double(memoryMiB >> 10) }, set: { memoryMiB = Int($0) << 10 }), in: 2...Double(max(maxMemoryGB, 3)), step: 1)
                            .frame(width: 200)
                        Text("\(memoryMiB >> 10) GB").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
                if applied != (cpus, memoryMiB) {
                    HStack {
                        Label("Restart the Linux VM to apply.", systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Restart Now") { confirmRestart = true }.disabled(restarting)
                    }
                }
            } header: {
                Text("Resources")
            } footer: {
                Text("It takes memory from your Mac only as containers use it, and gives back what they free, so the limit is a ceiling, not a reservation.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Disk") {
                    if let d = disk {
                        let full = Double(d.used) / Double(max(d.size, 1))
                        VStack(alignment: .trailing, spacing: 6) {
                            Text("\(bytes(d.used)) of \(bytes(d.size)) used · \(bytes(d.free)) free").monospacedDigit()
                            ProgressView(value: full)
                                .frame(width: 220)
                                .tint(full > 0.9 ? .red : full > 0.75 ? .orange : .accentColor)
                        }
                    } else {
                        Text("–")
                    }
                }
                LabeledContent("Disk size") {
                    // It only grows: the sizes offered start at the disk's current one.
                    let now = VM.diskFileGiB
                    Picker("Disk size", selection: $diskGiB) {
                        ForEach(Set([64, 128, 256, 512, 1024, now, diskGiB].filter { $0 >= now }).sorted(), id: \.self) { Text("\($0) GB").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if diskGiB > VM.diskFileGiB {
                    HStack {
                        Label("Restart the Linux VM to grow the disk.", systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Restart Now") { confirmRestart = true }.disabled(restarting)
                    }
                }
                LabeledContent("On this Mac", value: onMac > 0 ? bytes(onMac) : "–")
                if diskIsExt4 {
                    HStack {
                        Label("This disk predates compression, which stores images and builds in about a third of the space.", systemImage: "archivebox")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Compress…") { confirmCompress = true }.disabled(restarting)
                    }
                }
                usageRow("Images", "ImageUsage", unused: "unused", clean: .images)
                usageRow("Build cache", "BuildCacheUsage", unused: "reclaimable", clean: .buildCache)
                usageRow("Volumes", "VolumeUsage", unused: "unused", clean: nil)
            } header: {
                Text("Storage")
            } footer: {
                Text("The disk takes space on your Mac only as it fills, and can grow but not shrink. Removing unused images keeps those any container uses. Volumes are never removed here: delete them in Volumes.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("VM log") { Button("Open in Console") { NSWorkspace.shared.open(VM.log) } }
                LabeledContent("Data folder") {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([VM.disk]) }
                }
            } header: {
                Text("Troubleshooting")
            }
        }
        .task(id: restarting) { await loadUsage() }
        .confirmationDialog("Restart the Linux VM?", isPresented: $confirmRestart) {
            Button("Restart", role: .destructive) {
                model.restartVM()
                applied = (cpus, memoryMiB)
            }
            // Return cancels: a stray keystroke must not stop every container.
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("Running containers stop, and those with a restart policy start again. Builds in progress are canceled.")
        }
        .confirmationDialog("Compress the disk?", isPresented: $confirmCompress) {
            Button("Restart and Compress", role: .destructive) { model.compressDisk() }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("The Linux VM restarts and converts its disk, which takes several minutes: containers stay stopped meanwhile, and those with a restart policy start again. Space comes back over the following minutes. It can't be undone, so first copy anything in a volume you could not lose.")
        }
        .confirmationDialog("Remove \(confirmClean?.rawValue.lowercased() ?? "")?", isPresented: .init(get: { confirmClean != nil }, set: { if !$0 { confirmClean = nil } }), presenting: confirmClean) { c in
            Button("Remove", role: .destructive) { clean(c) }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { c in
            Text(c == .images ? "Images no container uses are deleted; pull or build them again to use them." : "Later builds take longer until the cache fills again.")
        }
    }

    /// "5.9 GB · 2.1 GB unused", with a Remove button when there's something to free.
    @ViewBuilder func usageRow(_ title: String, _ key: String, unused: String, clean: Cleanup?) -> some View {
        let u = usage[key] as? [String: Any] ?? [:]
        let total = (u["TotalSize"] as? NSNumber)?.intValue ?? 0
        let free = (u["Reclaimable"] as? NSNumber)?.intValue ?? 0
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(usage.isEmpty ? "–" : bytes(total) + (free > 0 ? " · \(bytes(free)) \(unused)" : "")).monospacedDigit()
                if let clean {
                    if cleaning == clean.rawValue {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Remove…") { confirmClean = clean }.disabled(free == 0 || cleaning != nil)
                    }
                }
            }
        }
    }

    func loadUsage() async {
        let size = try? VM.disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
        onMac = size ?? 0
        disk = await VM.diskUsage()
        diskIsExt4 = await VM.diskIsExt4()
        if let d = try? await Docker.get("/system/df") as? [String: Any] { usage = d }
    }

    func clean(_ c: Cleanup) {
        cleaning = c.rawValue
        Task {
            do {
                switch c {
                case .images:
                    let filters = #"{"dangling":["false"]}"#.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                    _ = try await Docker.request("POST", "/images/prune?filters=\(filters)", timeout: 600)
                case .buildCache:
                    _ = try await Docker.request("POST", "/build/prune?all=1", timeout: 600)
                }
                await VM.trim()
            } catch {
                model.error = "Could not remove \(c.rawValue.lowercased()): \(error)"
            }
            cleaning = nil
            await loadUsage()
            await model.refresh(everything: true)
        }
    }
}

// MARK: About

private struct AboutSettings: View {
    @State private var docker = ""

    var body: some View {
        Pane(pane: .about) {
            Section {
                LabeledContent("Harbor", value: Harbor.version)
                LabeledContent("Docker Engine", value: docker.isEmpty ? "–" : docker)
                LabeledContent("Kubernetes", value: "k3s \(Kubernetes.version)")
                LabeledContent("Engine", value: "Linux VM (libkrun)")
            }
        }
        .task {
            let v = try? await Docker.get("/version") as? [String: Any]
            docker = (v?["Version"] as? String) ?? ""
        }
    }
}
