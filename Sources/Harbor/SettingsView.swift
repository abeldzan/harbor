import AppKit
import HarborCore
import ServiceManagement
import SwiftUI

/// The Settings window (⌘,): a few panes, each short enough to see whole. What's turned off has none.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    /// Reopens on the last pane used, like Apple's apps.
    @AppStorage("settings.tab") private var tab = SettingsPane.general.rawValue

    var body: some View {
        let panes = SettingsPane.allCases.filter(isShown)
        TabView(selection: .init(get: { SettingsPane(rawValue: tab).flatMap { panes.contains($0) ? $0 : nil } ?? .general }, set: { tab = $0.rawValue })) {
            ForEach(panes) { p in
                Tab(p.title, systemImage: p.symbol, value: p) {
                    Form { content(p) }
                        .formStyle(.grouped)
                        .scrollDisabled(true)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(width: 560)
        .onAppear {
            // HARBOR_UI=settings/<pane> opens a pane directly (screenshots).
            if let ui = ProcessInfo.processInfo.environment["HARBOR_UI"], ui.hasPrefix("settings/") { tab = String(ui.dropFirst(9)) }
        }
    }

    func isShown(_ p: SettingsPane) -> Bool {
        switch p {
        case .docker: model.features.on.contains(.docker)
        case .kubernetes: model.features.on.contains(.kubernetes)
        case .resources: model.vmEnabled
        case .general, .network, .text: true
        }
    }

    @ViewBuilder func content(_ p: SettingsPane) -> some View {
        switch p {
        case .general: GeneralSettings()
        case .docker: DockerSettings()
        case .kubernetes: KubernetesSettings()
        case .network: NetworkSettings()
        case .resources: ResourceSettings()
        case .text: TextSettings()
        }
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, docker, kubernetes, network, resources, text
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .docker: Feature.docker.symbol
        case .kubernetes: Feature.kubernetes.symbol
        case .network: "network"
        case .resources: "gauge.with.dots.needle.33percent"
        case .text: "textformat.size"
        }
    }
}

/// A setting that's as it should be.
private struct Done: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(spacing: 5) {
            Text(text).foregroundStyle(.secondary)
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        }
    }
}

/// What else can be done with a row, out of the way.
private struct More<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) { Image(systemName: "ellipsis.circle") }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            .help(label).accessibilityLabel(label)
    }
}

// MARK: General

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @State private var login = SMAppService.mainApp.status
    @State private var tools = Daemon.cliInstalled && Daemon.hbInstalled
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    var body: some View {
        Section {
            ForEach(model.features.order) { f in
                FeatureToggle(feature: f) {
                    HStack(spacing: 12) {
                        Tile(symbol: f.symbol, color: f.color, size: Metrics.rowIcon)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.title)
                            Text(model.stillRuns(f) ?? about(f)).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("What You Use")
        } footer: {
            Text("Each has a card in the sidebar. Drag the cards there to change their order.")
        }
        Section {
            Toggle("Open at login", isOn: .init(get: { login == .enabled || login == .requiresApproval }, set: setLogin))
            if login == .requiresApproval {
                LabeledContent("macOS waits for your approval") { Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() } }
            }
            Toggle("Show in menu bar", isOn: $showMenuBarExtra)
            LabeledContent {
                if tools { Done("Installed") } else { Button("Install…", action: installTools) }
            } label: {
                Text("Commands for Terminal")
                Text("hb, and docker if you don't have it")
            }
        }
        .onAppear {
            login = SMAppService.mainApp.status
            tools = Daemon.cliInstalled && Daemon.hbInstalled
        }
        // Back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login = SMAppService.mainApp.status }
    }

    func about(_ f: Feature) -> String {
        switch f {
        case .machines: "Linux and Windows computers"
        case .docker: "Containers, images and volumes"
        case .kubernetes: "A cluster on this Mac, for pods and services"
        }
    }

    func installTools() {
        let problem = Daemon.linkCLI()
        tools = Daemon.cliInstalled && Daemon.hbInstalled
        if !tools { model.error = problem.isEmpty ? "The commands weren't installed." : problem }
    }

    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            model.error = "Could not change Open at login: \(error.localizedDescription)"
        }
        login = SMAppService.mainApp.status
    }
}

// MARK: Docker

private struct DockerSettings: View {
    @Environment(AppModel.self) private var model
    @State private var current = DockerContext.current
    @State private var version = ""
    @State private var usage: [String: Any] = [:]
    @State private var cleaning: Cleanup?
    @State private var confirmClean: Cleanup?
    @State private var dockerDesktop = false
    @State private var importing: String?
    @State private var imported = ""

    enum Cleanup: String, Identifiable {
        case images = "Unused images", buildCache = "Build cache"
        var id: String { rawValue }
    }

    var body: some View {
        Section {
            LabeledContent {
                if current == Harbor.name {
                    Done("Uses Harbor")
                } else {
                    Button("Use Harbor") {
                        let problem = Daemon.installDockerContext(use: true)
                        current = DockerContext.current
                        if current != Harbor.name { model.error = problem.isEmpty ? "docker still uses \(current ?? "its default")." : problem }
                    }
                }
            } label: {
                Text("docker in Terminal")
                if current != Harbor.name { Text("Now uses \(current ?? "its default")") }
            }
            LabeledContent {
                CopyButton(text: "unix://\(Harbor.socketPath)", title: "Copy")
            } label: {
                Text("Address for other apps")
                Text("They call it the socket, or DOCKER_HOST")
            }
            if dockerDesktop {
                LabeledContent {
                    if importing != nil { ProgressView().controlSize(.small) } else { Button("Import") { importFromDockerDesktop() } }
                } label: {
                    Text("Import from Docker Desktop")
                    Text(importing ?? (imported.isEmpty ? "Its images and volumes. Containers aren't copied." : imported)).textSelection(.enabled)
                }
            }
        }
        Section {
            cleanRow(.images, "ImageUsage")
            cleanRow(.buildCache, "BuildCacheUsage")
        } header: {
            Text("Free Up Space")
        } footer: {
            Text("Volumes are never removed here.\(version.isEmpty ? "" : " Docker Engine \(version).")")
        }
        .task(id: model.vmUp) { await load() }
        .task { dockerDesktop = await Task.detached { DockerDesktop.isRunning }.value }
        .onAppear { current = DockerContext.current }
        .confirmationDialog("Remove \(confirmClean?.rawValue.lowercased() ?? "")?", isPresented: .init(get: { confirmClean != nil }, set: { if !$0 { confirmClean = nil } }), presenting: confirmClean) { c in
            Button("Remove", role: .destructive) { clean(c) }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { c in
            Text(c == .images ? "Images no container uses are deleted; pull or build them again to use them." : "Later builds take longer until the cache fills again.")
        }
    }

    func cleanRow(_ c: Cleanup, _ key: String) -> some View {
        let u = usage[key] as? [String: Any] ?? [:]
        let free = (u["Reclaimable"] as? NSNumber)?.intValue ?? 0
        return LabeledContent(c.rawValue) {
            HStack(spacing: 10) {
                Text(usage.isEmpty ? "–" : free == 0 ? "None" : bytes(free)).monospacedDigit()
                if cleaning == c { ProgressView().controlSize(.small) } else { Button("Remove…") { confirmClean = c }.disabled(free == 0 || cleaning != nil) }
            }
        }
    }

    func load() async {
        if let d = try? await Docker.get("/system/df") as? [String: Any] { usage = d }
        if let v = try? await Docker.get("/version") as? [String: Any] { version = v["Version"] as? String ?? "" }
    }

    func clean(_ c: Cleanup) {
        cleaning = c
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
            await load()
            await model.refresh(everything: true)
        }
    }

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

// MARK: Kubernetes

private struct KubernetesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        let busy = model.busy.contains("kubernetes"), up = model.kube?.isRunning == true
        Section {
            LabeledContent("Status") {
                if busy || model.kube?.state == "starting" {
                    HStack(spacing: 6) { Text("Starting…").foregroundStyle(.secondary); ProgressView().controlSize(.small) }
                } else if up {
                    Done("Running")
                } else {
                    Button("Start") { model.setKubernetes(true) }.disabled(!model.vmUp)
                }
            }
            LabeledContent("kubectl context") { Text(Kubernetes.cluster).copyable(Kubernetes.cluster) }
            if let ip = model.kube?.ip { LabeledContent("API server") { Text(verbatim: "https://\(ip):6443").textSelection(.enabled).copyable("https://\(ip):6443") } }
        } footer: {
            Text("k3s \(Kubernetes.version). It can run images you build with docker.")
        }
        Section {
            LabeledContent {
                Button("Reset…", role: .destructive) { confirmReset = true }.disabled(busy || model.kube == nil)
            } label: {
                Text("Start over")
                Text("Deletes everything deployed. Images are kept.")
            }
        }
        .confirmationDialog("Reset the cluster?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { model.resetKubernetes() }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("Everything deployed to it is deleted. Images are kept.")
        }
    }
}

// MARK: Network

private struct NetworkSettings: View {
    @Environment(AppModel.self) private var model
    @State private var named = Daemon.resolverInstalled
    @State private var authorityExists = false
    @State private var trusted = false
    @State private var working = false
    @State private var confirmUntrust = false
    @AppStorage("ports.exposeToNetwork") private var exposeToNetwork = true
    @AppStorage("ports.macLoopback") private var macLoopback = true

    var body: some View {
        Section {
            LabeledContent {
                if named {
                    Done("On")
                } else {
                    Button("Turn On…") {
                        let problem = Daemon.installResolver()
                        named = Daemon.resolverInstalled
                        if !named { model.error = problem.isEmpty ? "Names weren't turned on." : problem }
                    }
                }
            } label: {
                Text("Names")
                Text("Open what runs at name.\(Harbor.domain)")
            }
            LabeledContent {
                if !authorityExists {
                    Text("Once something serves a web page").foregroundStyle(.secondary)
                } else if trusted {
                    Done("Trusted")
                } else {
                    Button(working ? "Waiting for Your Password…" : "Trust…") { change { try await AuthorityTrust.trust() } }.disabled(working)
                }
                if authorityExists {
                    More(label: "Certificate") {
                        Button("Show Certificate in Finder") { NSWorkspace.shared.activateFileViewerSelecting([HTTPS.authorityFile]) }
                        if trusted { Button("Remove Trust…") { confirmUntrust = true } }
                    }
                }
            } label: {
                Text("Secure web pages")
                Text(trusted ? "Browsers open https:// names without a warning" : "Lets browsers open https:// names without a warning")
            }
        } footer: {
            Text("macOS asks for your password once for each. Harbor's certificate can only vouch for \(Harbor.domain) names.")
        }
        Section {
            Toggle(isOn: $exposeToNetwork) {
                Text("Other devices can reach published ports")
                Text("Phones and computers on your network")
            }
            Toggle(isOn: $macLoopback) {
                Text("Machines and containers can reach this Mac's private servers")
                Text("Those that listen only on this Mac, at host.\(Harbor.domain)")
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

    func reload() {
        named = Daemon.resolverInstalled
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

// MARK: Resources

/// What the Linux VM may take of this Mac.
private struct ResourceSettings: View {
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

    private let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    private let maxMemoryGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)

    var body: some View {
        let restarting = model.busy.contains("service"), changed = applied != (cpus, memoryMiB) || diskGiB > VM.diskFileGiB
        Section {
            LabeledContent("Processors") {
                Stepper(value: $cpus, in: 1...maxCPUs) { Text("\(cpus) of \(maxCPUs)").monospacedDigit() }
            }
            LabeledContent {
                HStack(spacing: 10) {
                    Slider(value: .init(get: { Double(memoryMiB >> 10) }, set: { memoryMiB = Int($0) << 10 }), in: 2...Double(max(maxMemoryGB, 3)), step: 1)
                        .labelsHidden().frame(width: 160).accessibilityLabel("Memory limit")
                    Text("\(memoryMiB >> 10) GB").monospacedDigit().frame(width: 48, alignment: .trailing)
                }
            } label: {
                Text("Memory, up to")
                Text("What isn't used stays with your Mac")
            }
            // It only grows: the sizes offered start at the disk's current one.
            let now = VM.diskFileGiB
            Picker(selection: $diskGiB) {
                ForEach(Set([64, 128, 256, 512, 1024, now, diskGiB].filter { $0 >= now }).sorted(), id: \.self) { Text("\($0) GB").tag($0) }
            } label: {
                Text("Disk, up to")
                Text(disk.map { "\(bytes($0.used)) used. It can grow, but not shrink." } ?? "It can grow, but not shrink.")
            }
            if changed {
                LabeledContent {
                    Button("Restart…") { restart() }.buttonStyle(.borderedProminent).disabled(restarting)
                } label: {
                    Text("Your changes need a restart")
                }
            }
        } footer: {
            Text("For Docker, Kubernetes and Linux machines, which share one Linux VM. Each desktop has its own, in its Settings.")
        }
        Section {
            LabeledContent("Linux VM") {
                if restarting {
                    HStack(spacing: 6) { Text(model.vmDoing).foregroundStyle(.secondary); ProgressView().controlSize(.small) }
                } else if let problem = model.serviceProblem {
                    Text(problem).foregroundStyle(.orange)
                    Button(model.vmStep) { model.startService() }
                } else {
                    Done("Running")
                }
                More(label: "Linux VM") {
                    Button("Restart…") { restart() }.disabled(restarting || model.serviceProblem != nil)
                    Divider()
                    Button("Open Log") { NSWorkspace.shared.open(VM.log) }
                    Button("Show Disk in Finder") { NSWorkspace.shared.activateFileViewerSelecting([VM.disk]) }
                }
            }
            if diskIsExt4 {
                LabeledContent {
                    Button("Compress…") { confirmCompress = true }.disabled(restarting)
                } label: {
                    Text("Compress its disk")
                    Text("Images and builds then take about a third of the space")
                }
            }
        }
        .task(id: restarting) {
            disk = await VM.diskUsage()
            diskIsExt4 = await VM.diskIsExt4()
        }
        .confirmationDialog("Compress the disk?", isPresented: $confirmCompress) {
            Button("Restart and Compress", role: .destructive) { model.compressDisk() }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("The Linux VM restarts and converts its disk, which takes several minutes: containers stay stopped meanwhile, and those with a restart policy start again. Space comes back over the following minutes. It can't be undone, so first copy anything in a volume you could not lose.")
        }
    }

    func restart() {
        if model.confirmRestart() { applied = (cpus, memoryMiB) }
    }
}

// MARK: Text

private struct TextSettings: View {
    @AppStorage(FontPrefs.Key.logsFamily) private var logsFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.logsSize) private var logsSize = FontPrefs.defaultLogsSize
    @AppStorage(FontPrefs.Key.logsSpacing) private var lineSpacing = FontPrefs.defaultLineSpacing
    @AppStorage(FontPrefs.Key.terminalFamily) private var terminalFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.terminalSize) private var terminalSize = FontPrefs.defaultTerminalSize

    var body: some View {
        Section("Logs") {
            FontRow(family: $logsFamily, size: $logsSize)
            LabeledContent("Line spacing") {
                Stepper(value: $lineSpacing, in: 0...10, step: 1) { Text("\(Int(lineSpacing)) pt").monospacedDigit() }
            }
            Preview(font: FontPrefs.font(logsFamily, logsSize), spacing: lineSpacing,
                    lines: ["00:41:23 LOG:  database system is ready", "00:41:24 INFO  server listening addr=0.0.0.0:8080"])
        }
        Section("Terminal") {
            FontRow(family: $terminalFamily, size: $terminalSize)
            Preview(font: FontPrefs.font(terminalFamily, terminalSize), spacing: 0, lines: ["/app # ls -la", "drwxr-xr-x  4 root root  128 Dec 17 00:41 ."])
        }
        Section {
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

/// An installed monospaced font, and its size.
private struct FontRow: View {
    @Binding var family: String
    @Binding var size: Double

    var body: some View {
        LabeledContent("Font") {
            Picker("Font", selection: $family) {
                ForEach(FontPrefs.monospacedFamilies, id: \.self) { f in Text(f).font(Font(FontPrefs.font(f, 13))).tag(f) }
            }
            .labelsHidden().fixedSize()
            Stepper(value: $size, in: 9...24, step: 1) { Text("\(Int(size)) pt").monospacedDigit() }.accessibilityLabel("Size")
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
