import Foundation
import Security

/// Harbor's Linux machine: one libkrun microVM (harbor-vm) running dockerd and, when enabled, k3s. It has its own
/// vmnet network: the Mac is 10.87.0.1, the VM 10.87.0.2, and containers, pods and services get addresses in the
/// same /16, so the Mac reaches each one directly. Memory the guest frees goes back to macOS (free page reporting).
/// The VM outlives the app (its containers keep running); the app finds it again by its control socket.
public enum VM {
    public static let hostIP = "10.87.0.1", guestIP = "10.87.0.2", prefix = 16

    public static var dir: URL { Harbor.root.appendingPathComponent("vm") }
    public static var disk: URL { dir.appendingPathComponent("disk.img") }
    static var kernel: URL { dir.appendingPathComponent("kernel") }
    /// harbor-relay in the guest: dockerd's socket, TCP ports and shell commands, for the Mac (see Relay).
    static let relaySocket = dir.appendingPathComponent("relay.sock").path
    static var pidFile: URL { dir.appendingPathComponent("vm.pid") }
    public static var log: URL { dir.appendingPathComponent("vm.log") }

    /// Gives space freed in the VM back to the Mac now (the guest also trims at boot and hourly).
    public static func trim() async { _ = try? await run("fstrim /data", timeout: 300) }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ d: String) { description = d }
    }

    /// The VM's size; it takes memory from the Mac only as the guest uses it, and gives back what it frees. But each GiB
    /// of the ceiling costs about 16 MB however little is used (the guest kernel's page descriptors), so by default it's
    /// half the Mac's memory, at most 10 GiB (Settings can raise it).
    public static var cpus: Int { UserDefaults.standard.object(forKey: "vm.cpus") as? Int ?? ProcessInfo.processInfo.activeProcessorCount }
    public static var memoryMiB: Int {
        UserDefaults.standard.object(forKey: "vm.memoryMiB") as? Int ?? Int(min(ProcessInfo.processInfo.physicalMemory / 2, 10 << 30) >> 20)
    }

    /// Whether the data disk is still ext4, as older versions formatted it: new ones are btrfs, which compresses.
    public static func diskIsExt4() async -> Bool { (try? await run("stat -f -c %T /data", timeout: 10))?.contains("ext") == true }

    /// Converts an ext4 data disk to btrfs in place: the guest does it at its next boot when it finds this file (see
    /// harbor-init), and reads the whole disk first, so the boot takes minutes.
    public static func compressDisk() async throws {
        try await run("mkdir -p /var/lib/harbor && touch /var/lib/harbor/compress && sync")
        await stop()
        try await start()
    }

    /// harbor-init is converting the disk right now, by what it has logged this boot.
    static var converting: Bool {
        let s = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return s.contains("converting the data disk") && !s.contains("Conversion complete") && !s.contains("btrfs-convert failed")
    }

    /// The data disk's size. Settings can grow it, never shrink it (a filesystem in use only grows): the file
    /// grows when the VM next boots, and the guest grows its filesystem to match.
    public static var diskGiB: Int { max(UserDefaults.standard.object(forKey: "vm.diskGiB") as? Int ?? 64, diskFileGiB) }
    /// The disk file's size now (sparse: what it takes on the Mac is what the guest has written).
    public static var diskFileGiB: Int { ((try? FileManager.default.attributesOfItem(atPath: disk.path)[.size] as? Int) ?? 0) >> 30 }

    /// The data disk's filesystem in bytes, from df in the guest; nil while the VM is down.
    public static func diskUsage() async -> (size: Int, used: Int, free: Int)? {
        guard let out = try? await run("df -B1 /data", timeout: 10) else { return nil }
        return parseDF(out)
    }

    /// The numbers in `df -B1`'s last line: size, used, available (less than size minus used: ext4 keeps some back).
    static func parseDF(_ out: String) -> (size: Int, used: Int, free: Int)? {
        let f = out.split(separator: "\n").last?.split(whereSeparator: \.isWhitespace) ?? []
        guard f.count >= 4, let size = Int(f[1]), let used = Int(f[2]), let free = Int(f[3]) else { return nil }
        return (size, used, free)
    }

    /// dockerd answers.
    public static func isUp() async -> Bool {
        guard let base = Docker.base else { return false }
        let req = URLRequest(url: base.appendingPathComponent("_ping"), timeoutInterval: 1)
        guard let (_, resp) = try? await quickSession.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    private static let quickSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// harbor-vm's pid while it runs. Its pid file outlives a crash or a restart of the Mac, so the process has to be ours too.
    /// Whether Harbor runs it. Off, there's no Docker, Kubernetes or Linux machine, and what's left are desktops.
    public static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "vm.enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "vm.enabled") }
    }

    /// Its process runs, whether or not Docker in it answers.
    public static var isRunning: Bool { runningPID() != nil }

    static func runningPID() -> pid_t? {
        guard let s = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)),
            isAlive(pid)
        else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasSuffix("/harbor-vm") else { return nil }
        return pid
    }

    /// Whether the process runs. One this process started stays as a zombie once it's dead, and kill finds it, until it's waited for.
    static func isAlive(_ pid: pid_t) -> Bool {
        waitpid(pid, nil, WNOHANG)
        return kill(pid, 0) == 0
    }

    private static let starting = StartGate()

    /// Boots the VM if it isn't running (installing it on first use) and waits for dockerd. Safe to call repeatedly.
    public static func start() async throws {
        if await isUp() { return }
        try await starting.run {
            if await isUp() { return }
            var launched = false
            let deadline = Date().addingTimeInterval(60)
            // A boot that converts the disk (compressDisk) takes as long as reading it does, whoever started the VM.
            while Date() < deadline || converting {
                if await isUp() { return }
                if runningPID() == nil {  // maybe only now: one that was powering off is waited for
                    guard !launched else { throw Failure("The Linux VM exited: \(tail(of: log))") }
                    guard await !starting.closed else { throw Failure("The Linux VM stays off while the Mac shuts down.") }
                    try install()
                    try launch()
                    launched = true
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure("Docker did not start in the Linux VM: \(tail(of: log))")
        }
    }

    /// The guest's clock stands still while the Mac sleeps, so after each sleep it runs that far behind (TLS then
    /// rejects certificates as not yet valid, apt its indexes). Sets it from the Mac's whenever the Mac has slept:
    /// a sleep on the suspending clock that took far longer by the wall clock.
    static func keepClock() async {
        while !Task.isCancelled {
            let before = Date()
            try? await Task.sleep(for: .seconds(5), clock: .suspending)
            guard Date().timeIntervalSince(before) > 10 else { continue }
            _ = try? await run("date -s @\(Int(Date().timeIntervalSince1970.rounded()))", timeout: 10)
        }
    }

    /// Powers the guest off (dockerd stops its containers first) and waits for harbor-vm to exit. `forGood`, this process
    /// doesn't start it again: Daemon.run otherwise brings back a VM it finds off.
    public static func stop(forGood: Bool = false) async {
        if forGood { await starting.close() }
        guard let pid = runningPID() else { return }
        // dockerd stops its containers on TERM; those with a restart policy come back on the next boot.
        _ = try? await run("kill -TERM $(pidof dockerd) 2>/dev/null; for i in $(seq 1 200); do pidof dockerd >/dev/null || break; sleep 0.1; done; sync; poweroff -f", timeout: 30)
        for _ in 0..<50 where runningPID() == pid { try? await Task.sleep(for: .milliseconds(100)) }
        if runningPID() == pid { kill(pid, SIGTERM) }
    }

    // MARK: Install

    /// The guest's read-only root (erofs: Alpine with Docker and Harbor's guest programs, see vm/rootfs.sh).
    static var rootImage: URL { dir.appendingPathComponent("root.erofs") }

    /// Puts the kernel and the root image the app ships into ~/.harbor/vm (the VM can't use them from the bundle:
    /// vmnet and macOS's privacy rules refuse files in folders like Desktop, where a source checkout often lives),
    /// and creates the data disk the first time. Nothing is downloaded.
    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let res = resources else {
            throw Failure("The Linux VM's kernel and root image are missing from the app (just kernel rootfs builds them).")
        }
        try copyIfChanged(res.appendingPathComponent("kernel"), to: kernel)
        try copyIfChanged(res.appendingPathComponent("root.erofs"), to: rootImage)
        // Sparse: takes space on the Mac only as the guest writes, and fstrim in the guest gives it back. The guest
        // formats it on first boot (btrfs, compressed). An older version's disk (it was the root then) keeps serving: see harbor-init.
        if !fm.fileExists(atPath: disk.path), !fm.createFile(atPath: disk.path, contents: nil) {
            throw Failure("Could not create \(disk.path)")
        }
        // New, or made bigger in Settings (diskGiB is never below the file's size, so this only grows it).
        if diskFileGiB < diskGiB, truncate(disk.path, off_t(diskGiB) << 30) != 0 {
            throw Failure("Could not resize \(disk.path) to \(diskGiB) GB")
        }
        // What older versions installed from.
        for old in ["installer", "installed", "scripts.sha256"] { try? fm.removeItem(at: dir.appendingPathComponent(old)) }
    }

    /// Copies by size and date (a clone on APFS, so it costs nothing), through a rename: a running VM keeps the
    /// file it booted, and the new one takes effect at the next boot.
    static func copyIfChanged(_ source: URL, to dest: URL) throws {
        let fm = FileManager.default
        let a = try fm.attributesOfItem(atPath: source.path)
        let b = try? fm.attributesOfItem(atPath: dest.path)
        if let b, a[.size] as? Int == b[.size] as? Int, a[.modificationDate] as? Date == b[.modificationDate] as? Date { return }
        let part = dest.appendingPathExtension(UUID().uuidString)  // two desktops may start at once
        defer { try? fm.removeItem(at: part) }
        try fm.copyItem(at: source, to: part)
        guard rename(part.path, dest.path) == 0 else { throw Failure("Could not write \(dest.path)") }
    }

    /// Resources/vm in the app bundle (bundle.sh), else build/vm in the source tree (swift run).
    static var resources: URL? {
        let bundled = Harbor.resources.appendingPathComponent("vm")
        if FileManager.default.fileExists(atPath: bundled.appendingPathComponent("root.erofs").path) { return bundled }
        let built = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../build/vm").standardized
        return FileManager.default.fileExists(atPath: built.appendingPathComponent("root.erofs").path) ? built : nil
    }

    // MARK: Launch

    /// harbor-vm, copied to ~/.harbor/bin: vmnet refuses binaries in folders macOS protects (Desktop, Documents…),
    /// which is where a source checkout often lives.
    static func binary() throws -> URL {
        let names = [Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("harbor-vm")].compactMap { $0 }
        guard let source = names.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw Failure("harbor-vm is missing next to \(Bundle.main.executablePath ?? "Harbor").")
        }
        let bin = Harbor.root.appendingPathComponent("bin")
        let copy = bin.appendingPathComponent("harbor-vm")
        let fm = FileManager.default
        if !fm.contentsEqual(atPath: source.path, andPath: copy.path) {
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            // Through a rename: runningPID can't tell what a running VM is while its file is gone.
            let part = copy.appendingPathExtension(UUID().uuidString)
            defer { try? fm.removeItem(at: part) }
            try fm.copyItem(at: source, to: part)
            // A development build isn't signed with the hypervisor and vmnet entitlements that app bundling adds.
            if !Daemon.shell("/usr/bin/codesign", ["-d", "--entitlements", "-", part.path]).contains("com.apple.security.hypervisor"),
                let ent = [
                    Harbor.resources.appendingPathComponent("harbor-vm.entitlements"),
                    URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/harbor-vm.entitlements").standardized,
                ].first(where: { fm.fileExists(atPath: $0.path) })
            {
                Daemon.shell("/usr/bin/codesign", ["-f", "-s", "-", "-i", "dev.harbor.vm", "--entitlements", ent.path, part.path])
            }
            guard rename(part.path, copy.path) == 0 else { throw Failure("Could not write \(copy.path)") }
        }
        // Harbor's libkrun, which harbor-vm loads from next to itself: in the app, else build/lib (`just libkrun`).
        let libkrun = [
            source.deletingLastPathComponent().appendingPathComponent(libkrunName),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../build/lib/\(libkrunName)").standardized,
        ].first(where: { fm.fileExists(atPath: $0.path) })
        guard let libkrun else { throw Failure("\(libkrunName) is missing next to harbor-vm: run `just libkrun`.") }
        // And its libkrun hooks (see Sources/HarborVMHooks), inserted at launch.
        for lib in [libkrun, source.deletingLastPathComponent().appendingPathComponent(hooksName)] {
            let libCopy = bin.appendingPathComponent(lib.lastPathComponent)
            if fm.fileExists(atPath: lib.path), !fm.contentsEqual(atPath: lib.path, andPath: libCopy.path) {
                try? fm.removeItem(at: libCopy)
                try fm.copyItem(at: lib, to: libCopy)
            }
        }
        return copy
    }

    static let hooksName = "libHarborVMHooks.dylib"
    static let libkrunName = "libkrun.2.dylib"

    /// harbor-vm's environment: its libkrun hooks.
    static var environment: [String: String] {
        let hooks = Harbor.root.appendingPathComponent("bin").appendingPathComponent(hooksName).path
        return FileManager.default.fileExists(atPath: hooks) ? ["DYLD_INSERT_LIBRARIES": hooks] : [:]
    }

    /// Mac folders the VM mounts at the same paths, so `docker run -v ~/src:/src` works as on the Mac (the tag is
    /// the guest mount point's name; harbor-init mounts each).
    static let shares = [("Users", "/Users"), ("Volumes", "/Volumes"), ("private", "/private")]
        .filter { FileManager.default.fileExists(atPath: $0.1) }.map { (tag: $0.0, path: $0.1) }

    /// The Mac's SSH agent, as ssh itself would pick it for github.com (cloning is what containers mostly need it
    /// for): an IdentityAgent from ~/.ssh/config, such as 1Password's or Secretive's, else SSH_AUTH_SOCK. Read when
    /// the VM starts.
    static var sshAgent: String? {
        let env = ProcessInfo.processInfo.environment
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-G", "github.com"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let config = (try? p.run()).map { String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) } ?? ""
        p.waitUntilExit()
        return agent(sshConfig: config, env: env).flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
    }

    /// The agent socket in `ssh -G` output: a path, "none", or the name of an environment variable holding the path.
    static func agent(sshConfig: String, env: [String: String]) -> String? {
        let line = sshConfig.split(separator: "\n").first { $0.lowercased().hasPrefix("identityagent ") }
        guard let value = line.map({ String($0.dropFirst("identityagent ".count)) }) else { return env["SSH_AUTH_SOCK"] }
        if value == "none" { return nil }
        if value.hasPrefix("/") { return value }
        return env[value.hasPrefix("$") ? String(value.dropFirst()) : value]
    }

    /// The certificate authorities the user or an admin trusts on the Mac (a company's that inspects TLS, mkcert's)
    /// and the Mac's HTTP proxies, for the guest from boot (harbor-init): docker pulls then work behind them.
    /// Read at each VM start. A proxy set by a PAC file (or found by auto-discovery) is the one it picks for Docker
    /// Hub. The guest gives the proxy to dockerd, and to containers and builds that don't set their own (harbor-runc).
    static func writeHostConfig() {
        var pem = Data()
        for domain in [SecTrustSettingsDomain.user, .admin] {
            var certs: CFArray?, out: CFData?
            guard SecTrustSettingsCopyCertificates(domain, &certs) == errSecSuccess, let certs,
                SecItemExport(certs, .formatPEMSequence, [], nil, &out) == errSecSuccess, let out else { continue }
            pem += out as Data
        }
        try? pem.write(to: dir.appendingPathComponent("ca.pem"))
        var proxies = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
        if proxies["HTTPEnable"] as? Int != 1, proxies["HTTPSEnable"] as? Int != 1, let (host, port) = autoProxy(proxies) {
            for kind in ["HTTP", "HTTPS"] { proxies["\(kind)Enable"] = 1; proxies["\(kind)Proxy"] = host; proxies["\(kind)Port"] = port }
        }
        try? proxyEnv(proxies).write(to: dir.appendingPathComponent("proxy.env"), atomically: true, encoding: .utf8)
    }

    /// The proxy a PAC file or auto-discovery in these settings picks for Docker Hub; nil for none or direct.
    static func autoProxy(_ settings: [String: Any]) -> (String, Int)? {
        let url = URL(string: "https://registry-1.docker.io/")! as CFURL
        func first(_ list: [[String: Any]]) -> (String, Int)? {
            for p in list {
                let type = p[kCFProxyTypeKey as String] as? String
                func script(_ js: String) -> [[String: Any]] {
                    var err: Unmanaged<CFError>?
                    return CFNetworkCopyProxiesForAutoConfigurationScript(js as CFString, url, &err)?.takeRetainedValue() as? [[String: Any]] ?? []
                }
                if type == kCFProxyTypeAutoConfigurationURL as String, let pac = p[kCFProxyAutoConfigurationURLKey as String] as? URL {
                    // CFNetwork fetches only http(s) PAC files; a file:// one is read here.
                    return first(pac.isFileURL ? script((try? String(contentsOf: pac, encoding: .utf8)) ?? "") : runPAC(pac as CFURL, url))
                }
                if type == kCFProxyTypeAutoConfigurationJavaScript as String, let js = p[kCFProxyAutoConfigurationJavaScriptKey as String] as? String {
                    return first(script(js))
                }
                if type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String,
                   let host = p[kCFProxyHostNameKey as String] as? String, let port = p[kCFProxyPortNumberKey as String] as? Int {
                    return (host, port)
                }
                if type == kCFProxyTypeNone as String { return nil }
            }
            return nil
        }
        return first(CFNetworkCopyProxiesForURL(url, settings as CFDictionary).takeRetainedValue() as? [[String: Any]] ?? [])
    }

    /// The proxies a PAC file at this URL gives for a URL: fetched and run by CFNetwork, waited for up to 5 seconds.
    static func runPAC(_ pac: CFURL, _ url: CFURL) -> [[String: Any]] {
        final class Result { var list: [[String: Any]] = []; var done = false }
        let result = Result()
        var ctx = CFStreamClientContext(version: 0, info: Unmanaged.passUnretained(result).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let source = CFNetworkExecuteProxyAutoConfigurationURL(pac, url, { info, list, _ in
            let r = Unmanaged<Result>.fromOpaque(info).takeUnretainedValue()
            // NULL when the PAC file can't be fetched or run, despite the non-optional type.
            r.list = unsafeBitCast(list, to: CFArray?.self) as? [[String: Any]] ?? []
            r.done = true
        }, &ctx)
        let mode = CFRunLoopMode("harbor.pac" as CFString)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, mode)
        let end = Date().addingTimeInterval(5)
        while !result.done, Date() < end { _ = CFRunLoopRunInMode(mode, 0.1, true) }
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, mode)
        return result.list
    }

    /// The guest's proxy variables for these system proxy settings (CFNetworkCopySystemProxySettings), as shell.
    static func proxyEnv(_ s: [String: Any]) -> String {
        func url(_ kind: String) -> String? {
            guard s["\(kind)Enable"] as? Int == 1, let host = s["\(kind)Proxy"] as? String, !host.isEmpty, let port = s["\(kind)Port"] as? Int else { return nil }
            // One on the Mac's loopback is the Mac, which the guest reaches at hostIP (if the proxy listens there).
            return "http://\(["127.0.0.1", "localhost", "::1"].contains(host) ? hostIP : host):\(port)"
        }
        var vars: [(String, String)] = []
        if let u = url("HTTP") { vars.append(("HTTP_PROXY", u)) }
        if let u = url("HTTPS") { vars.append(("HTTPS_PROXY", u)) }
        guard !vars.isEmpty else { return "" }
        let skip = (s["ExceptionsList"] as? [String] ?? []) + ["localhost", "127.0.0.1", "\(hostIP)/\(prefix)", ".\(Harbor.domain)", "host.docker.internal"]
        vars.append(("NO_PROXY", skip.joined(separator: ",")))
        return vars.flatMap { [$0, ($0.0.lowercased(), $0.1)] }.map { "export \($0.0)=\(quote($0.1))\n" }.joined()
    }

    static func launch() throws {
        try? FileManager.default.removeItem(atPath: relaySocket)
        writeHostConfig()
        var args = [
            "--cpus", "\(cpus)", "--memory", "\(memoryMiB)", "--kernel", kernel.path, "--root", rootImage.path, "--disk", disk.path,
            "--vmnet", "\(hostIP)/\(prefix)", "--peers", Harbor.run.path, "--vsock", "2377:\(relaySocket)",
        ]
        if let agent = sshAgent { args += ["--vsock-connect", "2378:\(agent)"] }
        args += shares.flatMap { ["--share", "\($0.tag):\($0.path)"] }
        args += ["--", "/usr/local/sbin/harbor-init", dir.path]  // where writeHostConfig put the Mac's settings
        let pid = try spawnDetached(try binary().path, args, log: log.path, env: environment.map { "\($0.key)=\($0.value)" })
        try "\(pid)\n".write(to: pidFile, atomically: true, encoding: .utf8)
        trace("vm: started (pid \(pid), \(cpus) CPUs, up to \(memoryMiB) MiB)")
    }

    static func spawnDetached(_ path: String, _ args: [String], log: String, inherit: [Int32] = [], env: [String]) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // CLOEXEC_DEFAULT: the VM inherits only stdin/out/err and `inherit` (as 3, 4 and so on, whatever they are here: from 64),
        // not the caller's DNS and relay sockets.
        // SETSIGMASK: Swift's threads block signals, and the VM would inherit that and never see a SIGTERM.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK))
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        for (k, fd) in inherit.enumerated() { posix_spawn_file_actions_adddup2(&actions, fd, Int32(3 + k)) }
        let argv = ([path] + args).map { strdup($0) } + [nil]
        let envp = (env + ["PATH=/usr/bin:/bin"]).map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)
        guard rc == 0 else { throw Failure("Could not start harbor-vm: \(String(cString: strerror(rc)))") }
        return pid
    }

    static func tail(of url: URL) -> String {
        let s = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return s.split(separator: "\n").suffix(5).joined(separator: "\n")
    }

    // MARK: Control channel

    /// Runs a shell command in the VM (as root) and returns its output (stdout and stderr).
    @discardableResult
    public static func run(_ command: String, timeout: TimeInterval = 120) async throws -> String {
        var out = Data()
        for try await chunk in stream(command, timeout: timeout) { out.append(chunk) }
        return String(decoding: out, as: UTF8.self)
    }

    /// What the Linux VM costs the Mac. nil while it's off.
    public static func sample() -> StatsSample? { runningPID().flatMap { sample(owner: $0, memoryMiB: memoryMiB) } }

    /// What a VM costs the Mac, as Activity Monitor counts it. `owner` is the process in its pid file, which has its
    /// network: the VM is that one's child.
    static func sample(owner: pid_t, memoryMiB: Int, traffic: URL? = nil) -> StatsSample? {
        var vm: pid_t = 0, use = rusage_info_v4(), clock = mach_timebase_info()
        proc_listchildpids(owner, &vm, Int32(MemoryLayout<pid_t>.size))
        let read = withUnsafeMutablePointer(to: &use) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(vm, RUSAGE_INFO_V4, $0) } }
        guard vm > 0, read == 0, mach_timebase_info(&clock) == 0 else { return nil }
        let network = traffic.flatMap { try? Data(contentsOf: $0) }.map { $0.withUnsafeBytes { Array($0.bindMemory(to: UInt64.self)) } } ?? []
        var sample = StatsSample(
            time: Date(), cpuUsec: (use.ri_user_time + use.ri_system_time) / 1000 * UInt64(clock.numer) / UInt64(clock.denom),
            memory: use.ri_phys_footprint, memoryLimit: UInt64(memoryMiB) << 20,
            rx: network.first ?? 0, tx: network.count > 1 ? network[1] : 0, processes: 0)
        sample.diskRead = use.ri_diskio_bytesread
        sample.diskWritten = use.ri_diskio_byteswritten
        return sample
    }

    /// A command's output as it's written; cancelling the stream ends the command.
    public static func stream(_ command: String, timeout: TimeInterval = .infinity) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { cont in
            // One line per connection: a multi-line script goes base64-encoded.
            let script = command.contains("\n") ? "echo \(Data(command.utf8).base64EncodedString()) | base64 -d | sh" : command
            guard let fd = Relay.open("sh:" + script) else {
                return cont.finish(throwing: Failure("The Linux VM is not running."))
            }
            var none = [UInt8](repeating: 0, count: 4)
            _ = Relay.sendFrame(fd, &none, 0)  // no input
            let closed = ManagedAtomicFlag()
            let thread = Thread {
                let deadline = Date().addingTimeInterval(timeout)
                var buf = [UInt8](repeating: 0, count: 65536)
                while !closed.isSet {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd, 1, 250) == 0 {
                        if Date() > deadline { cont.finish(throwing: Failure("Timed out: \(command.prefix(60))")); break }
                        continue
                    }
                    let n = Relay.readFrame(fd, &buf)
                    if n <= 0 { cont.finish(); break }
                    cont.yield(Data(buf[0..<n]))
                }
                if closed.set() { close(fd) }
            }
            cont.onTermination = { _ in
                if closed.set() { close(fd) }
            }
            thread.start()
        }
    }

    static func connectUnix(_ fd: Int32, _ path: String) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    /// Quotes a word for the guest's shell.
    public static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// Set once; `set()` returns true only for the first caller.
final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() -> Bool { lock.withLock { defer { value = true }; return !value } }
}

/// Runs one start at a time; callers that arrive meanwhile wait for it.
actor StartGate {
    private var current: Task<Void, Error>?
    private(set) var closed = false
    func close() { closed = true }
    func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        if let current { return try await current.value }
        let t = Task { try await work() }
        current = t
        defer { current = nil }
        try await t.value
    }
}
