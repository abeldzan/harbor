import Foundation
import HarborCore

// hb: Harbor from the terminal. Shells into machines, containers and pods, and the everyday things around them.
// Everything goes through the docker CLI against Harbor's socket; a pod is reached through its container.
let usage = """
    hb: Harbor in your terminal

      hb MACHINE [COMMAND...]          open a shell in a Linux machine, or run a command in it
      hb ls [-a] [--json]              list machines, containers and pods (-a: Kubernetes' own too)
      hb shell NAME                    open a shell in a machine, container or pod
      hb debug NAME [-c CONTEXT]       a shell with tools beside a container, even one without a shell;
                                       harbor install NAME in it adds more. -c: a docker context's host
      hb run NAME COMMAND...           run a command in it
      hb logs NAME [-n LINES]          follow its logs; -n: print the last LINES and stop
      hb open NAME                     open its web page in your browser
      hb urls [NAME] [-a] [--json]     the addresses containers, Kubernetes services, machines and desktops
                                       answer on (-a: Kubernetes' own too)
      hb start | stop | restart NAME
      hb rm NAME                       delete a machine or container (a machine's snapshots too)
      hb rename NAME NEW               rename a machine (a desktop once shut down)

      hb snapshot NAME [SNAPSHOT]      keep what a machine has now (its own folders, not /Users), named
                                       SNAPSHOT or the time
      hb rollback NAME [SNAPSHOT]      make it again as it was then (the newest without SNAPSHOT), even once
                                       it's gone
      hb snapshots [NAME]              list them; hb rm NAME --snapshot SNAPSHOT deletes one

      hb new NAME [DISTRO] [--intel]   make a Linux machine: your user, sudo, and your Mac's files at /Users
                                       DISTRO: \(Machines.distros.map(\.id).joined(separator: ", ")) (ubuntu if left out)
                                       --intel runs it as x86-64
             [--temp] [--no-files] [--offline]
                                       a sandbox: deleted when it stops, without the Mac's files, without a
                                       network once it's set up
      hb new NAME SYSTEM --desktop [--intel] [--no-gpu]
                                       make one with a screen, which Harbor shows
                                       SYSTEM: \(Desktops.systems.map(\.id).joined(separator: " or "))
                                       --no-gpu is for Windows, which runs in test mode to load Harbor's GPU driver
      hb new NAME --iso FILE [--in FOLDER]
                                       make one that starts from an ISO of yours, of a Linux for ARM; you install
                                       it on its screen, in Harbor. Its disk is in FOLDER, as on another drive
      hb export DESKTOP FILE           write a desktop that is shut down to one file, with its disk
      hb import FILE [NAME]            make a desktop from one, on this Mac or another

      hb disk DESKTOP                  list a desktop's disks
      hb disk DESKTOP add GB [FOLDER]  add one, an empty file in FOLDER that takes space only as it fills
      hb disk DESKTOP use FILE         give it a disk that's a file already (raw, .img)
      hb disk DESKTOP move ID [FOLDER] move one to FOLDER, as on another drive, or back (system: its own disk)
      hb disk DESKTOP remove ID        take one away; a file in Harbor's folder goes to the Trash

      hb share DESKTOP FOLDER...       share folders of the Mac with a desktop, which can change what's in them;
                                       it has them at once, also while it runs
      hb share DESKTOP FOLDER --at PLACE   have it at PLACE in a system from an ISO, as in a NAS's storage
      hb shares [DESKTOP]              list them, and where the desktop has each
      hb unshare DESKTOP FOLDER...     stop sharing them; nothing in them is deleted

      hb screen DESKTOP [--intent WORDS] [--shot FILE.png] [--wait SECONDS] ACTION
                                       see and use a desktop's screen, Windows' too. Places are pixels of
                                       its picture (at most \(Int(DesktopControl.largest.width))×\(Int(DesktopControl.largest.height))). Harbor shows the
                                       agent's pointer going there first, and WORDS under it; --shot saves a
                                       picture once the screen settles after it. ACTION:
                                         shot FILE.png [X Y W H]    a picture of it, or of that part up close; with
                                                                --wait, once it changes and settles, as an app opens
                                                                (at once if it changed since the last picture)
                                         click X Y [right|middle] [double] [KEYS]   KEYS held, like ctrl+shift
                                         move X Y | drag X Y X2 Y2
                                         scroll X Y up|down|left|right [NOTCHES]
                                         type TEXT                  as a US keyboard types it
                                         key KEYS...                each one pressed, like ctrl+alt+t enter
      hb mcp                           serve Harbor to AI agents (MCP, on stdin and stdout)
      hb skill                         print the guide hb mcp gives them
      hb version                       which version this is

    NAME is a name from hb ls; a pod can also be namespace/name.
    With one machine, hb shell alone opens it. hb ssh is hb shell.
    """

enum Kind: String { case machine, container, pod }

struct Target {
    let c: ContainerView
    let kind: Kind
    var name: String { kind == .pod ? podName(c) ?? c.name : c.name }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("hb: \(message)\n".utf8))
    exit(1)
}

/// The docker CLI against Harbor, in this process's place: the terminal stays attached to it.
func docker(_ args: [String]) -> Never {
    let exe = Daemon.dockerCLI
    var argv = ([exe, "-H", "unix://\(Harbor.socketPath)"] + args).map { strdup($0) } + [nil]
    execvp(exe, &argv)
    fail("can't run \(exe): \(String(cString: strerror(errno)))")
}

/// The docker CLI against Harbor, quietly: its exit status, and what it says went wrong.
func dockerResult(_ args: [String]) -> (status: Int32, problem: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: Daemon.dockerCLI)
    p.arguments = ["-H", "unix://\(Harbor.socketPath)"] + args
    p.standardOutput = FileHandle.nullDevice
    let pipe = Pipe()
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "can't run \(Daemon.dockerCLI): \(error)") }
    let problem = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, problem.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// `orNone`: for what is about desktops too, which run without Docker.
func everything(orNone: Bool = false) async -> [ContainerView] {
    if orNone, !VM.isRunning {
        if isatty(1) == 1 { FileHandle.standardError.write(Data("Docker is off: only desktops are shown.\n".utf8)) }
        return []
    }
    guard Daemon.isSocketLive() else { fail("Harbor isn't running. Open Harbor, then try again.") }
    do { return try await Engine.shared.containers() } catch { fail("\(error)") }
}

func podName(_ c: ContainerView) -> String? { c.labels["io.kubernetes.pod.name"] }
func podPath(_ c: ContainerView) -> String { "\(c.labels["io.kubernetes.pod.namespace"] ?? "")/\(podName(c) ?? "")" }
/// A pod's own container, not the sandbox Kubernetes holds its network in.
func isPodContainer(_ c: ContainerView) -> Bool { podName(c) != nil && c.labels["io.kubernetes.container.name"] != "POD" }

/// What NAME means: a machine, else a container (by name or ID), else a pod (its running container first).
func find(_ name: String, in all: [ContainerView]) -> Target {
    let all = all.sorted { $0.isRunning && !$1.isRunning }
    if let c = all.first(where: { $0.machine != nil && $0.name == name }) { return Target(c: c, kind: .machine) }
    if let c = all.first(where: { !$0.isKubernetes && ($0.name == name || name.count >= 4 && $0.id.hasPrefix(name)) }) {
        return Target(c: c, kind: .container)
    }
    if let c = all.first(where: { isPodContainer($0) && (podName($0) == name || podPath($0) == name) }) { return Target(c: c, kind: .pod) }
    fail("nothing is named \(name). hb ls shows what there is.")
}

/// Waits for a machine's first-start setup (its user) to finish, starting it if it's stopped. An offline one leaves its
/// network then, also when the `hb new` that made it was stopped before.
func ready(_ t: Target) async {
    if !t.c.isRunning {
        FileHandle.standardError.write(Data("Starting \(t.name)…\n".utf8))
        let r = dockerResult(["start", t.c.id])
        guard r.status == 0 else { fail("\(t.name) didn't start: \(r.problem)") }
    }
    let options = Machines.Options(labels: t.c.labels)
    // Set up (3: not yet); then, where systemd runs it, a moment more at each start until systemctl works. At most half a
    // minute: where a unit hangs, a shell is what it takes to repair it.
    let check = #"[ -e /etc/harbor-machine ] || exit 3; [ -z "$HARBOR_SYSTEMD" ] || { end=$(($(date +%s) + 30)); while [ "$(date +%s)" -lt $end ] && case "$(timeout 2 systemctl is-system-running 2>/dev/null)" in ""|offline|unknown|initializing) ;; *) false ;; esac; do sleep 0.1; done; }"#
    var said = false, down = 0
    for _ in 0..<600 {
        let r = dockerResult(["exec", t.c.id, "sh", "-c", check])
        if r.status == 0 {
            if !options.network { do { try await Machines.disconnect(t.c.name) } catch { fail("\(t.name) is still on its network: \(error)") } }
            return
        }
        // Docker can't run the check: the machine is down, or paused while it's copied for a snapshot. Down for a moment is
        // a restart.
        down = r.status == 3 || r.problem.contains("is paused") ? 0 : down + 1
        if down == 10 { fail("\(t.name) isn't running any more: \(r.problem)\(options.temporary ? "" : "\nhb logs \(t.name) shows what happened.")") }
        if r.status == 3, !said { FileHandle.standardError.write(Data("Setting up \(t.name)… (hb logs \(t.name) shows how it goes)\n".utf8)); said = true }
        try? await Task.sleep(for: .seconds(1))
    }
    fail("\(t.name) is still setting up: hb logs \(t.name) shows how far it got.")
}

/// A shell in it: a machine's as the user, in their home; else bash, or sh.
func shell(_ t: Target) async -> Never {
    let terminal = isatty(0) == 1  // hb dev < setup.sh runs the script
    if t.kind == .machine {
        await ready(t)
        docker(Machines.shell(t.c.name, terminal: terminal))
    }
    guard t.c.isRunning else { fail("\(t.name) isn't running: hb start \(t.name)") }
    // An image with no sh (distroless) can't open a shell; `hb debug NAME` brings one along.
    docker(["exec", terminal ? "-it" : "-i", "-e", "TERM=xterm-256color", t.c.id, "sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi"])
}

/// A command in it: in a machine as the user, from their home.
func run(_ t: Target, _ command: [String]) async -> Never {
    var exec = ["exec", isatty(0) == 1 && isatty(1) == 1 ? "-it" : "-i"]
    if t.kind == .machine {
        await ready(t)
        exec += ["-u", NSUserName(), "-w", "/home/\(NSUserName())"]
    } else if !t.c.isRunning {
        fail("\(t.name) isn't running: hb start \(t.name)")
    }
    docker(exec + [t.c.id] + command)
}

/// Takes `flag VALUE` out of args.
func take(_ flag: String, from args: inout [String]) -> String? {
    guard let k = args.firstIndex(of: flag) else { return nil }
    guard k + 1 < args.count else { fail("\(flag) needs a value after it: hb help shows it.") }
    defer { args.removeSubrange(k...k + 1) }
    return args[k + 1]
}

/// The flags each command takes, and how many names. Any other is a mistake that would do something else than asked: a
/// misspelled --no-files makes a machine with the Mac's files. Not run, debug, screen or mcp, which read their own.
let takes: [String: (flags: Set<String>, names: Int)] = [
    "ls": (["-a", "--json"], 0), "urls": (["-a", "--json"], 1), "shell": ([], 1), "logs": ([], 1), "open": ([], 1),
    "start": ([], 1), "stop": ([], 1), "restart": ([], 1), "rm": (["-f", "--force"], 1), "rename": ([], 2),
    "snapshot": ([], 2), "snapshots": ([], 1), "rollback": ([], 2), "new": (["--intel", "--temp", "--no-files", "--offline"], 2),
    "new --desktop": (["--desktop", "--intel", "--no-gpu"], 2), "share": ([], .max), "unshare": ([], .max), "shares": ([], 1),
    "new --iso": ([], 1), "disk": ([], 4), "export": ([], 2), "import": ([], 2), "skill": ([], 0), "version": ([], 0),
]

/// A machine's options in words: temporary, no files, offline.
func describe(_ o: Machines.Options) -> [String] {
    (o.temporary ? ["temporary"] : []) + (o.files ? [] : ["no files"]) + (o.network ? [] : ["offline"])
}

func notForPods(_ t: Target, _ what: String) {
    if t.kind == .pod { fail("Kubernetes runs \(t.name): \(what) it with kubectl.") }
}

func table(_ title: String, _ rows: [[String]]) {
    guard !rows.isEmpty else { return }
    let widths = rows[0].indices.map { i in rows.map { $0[i].count }.max() ?? 0 }
    print(title)
    for r in rows {
        print("  " + r.enumerated().map { i, s in i == r.count - 1 ? s : s.padding(toLength: widths[i] + 3, withPad: " ", startingAt: 0) }.joined())
    }
}

/// The commands a desktop takes; it has its own VM, so it needs no Docker.
func desktop(_ d: Desktop, _ command: String, _ args: [String]) async {
    func start() async {
        do { try await Desktops.start(d) } catch { fail("\(error)") }
    }
    /// Starts it if it's stopped, and waits until it takes commands.
    func ready() async {
        await start()
        guard await Desktops.waitUntilUp(d) else { fail("\(d.name) doesn't answer: hb logs \(d.name) shows how it started.") }
    }
    func become(_ c: (executable: String, args: [String])) -> Never {
        var argv = ([c.executable] + c.args).map { strdup($0) } + [nil]
        execv(c.executable, &argv)
        fail("can't run \(c.executable): \(String(cString: strerror(errno)))")
    }
    if !d.takesCommands, command == "shell" || command == "run" { fail("\(d.name) runs \(d.isWindows ? "Windows" : d.systemName), which hb can't run commands in: open it in Harbor.") }
    switch command {
    case "shell":
        await ready()
        become(Desktops.shell(d, terminal: isatty(0) == 1))
    case "run":
        await ready()
        become(Desktops.shell(d, command: args, terminal: isatty(0) == 1 && isatty(1) == 1))
    case "logs":
        become(("/usr/bin/tail", (tail.map { ["-n", "\($0)"] } ?? ["-n", "200", "-F"]) + [Desktops.log(d).path]))
    case "start":
        await start()
        print("\(d.name): started")
    case "stop":
        await Desktops.stop(d)
        print("\(d.name): stopped")
    case "restart":
        await Desktops.stop(d)
        await start()
        print("\(d.name): restarted")
    case "snapshot", "snapshots", "rollback":
        fail("\(d.name) is a desktop: only machines have snapshots.")
    case "rm":
        if snapshot != nil { fail("\(d.name) is a desktop: only machines have snapshots. Nothing was deleted.") }
        if !args.contains("-f"), !args.contains("--force") {
            guard isatty(0) == 1 else { fail("deleting a machine asks first; hb rm -f \(d.name) doesn't.") }
            print("Delete the machine \(d.name)? Its disk, with everything on it, is deleted. [y/N] ", terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else { exit(1) }
        }
        do { try await Desktops.delete(d) } catch { fail("\(error)") }
        print("\(d.name): deleted")
    case "export":
        guard let path = args.first else { fail("hb export \(d.name) FILE") }
        let file = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: file.path) { fail("\(path) is already there.") }
        print("Writing \(path)…")
        do { try await Desktops.export(d, to: file) } catch { fail("\(error)") }
        print("\(d.name): exported to \(path)")
    case "rename":
        guard let new = args.first else { fail("hb rename \(d.name) NEW") }
        do { try await Desktops.rename(d, to: new) } catch { fail("\(error)") }
        print("\(d.name): now \(new)")
    default:
        fail("\(d.name) is a desktop: open it in Harbor.")
    }
    exit(0)
}

/// The desktop `hb disk`, `share`, `shares` and `unshare` name.
func sharing(_ name: String) async -> Desktop {
    if let d = desktops.first(where: { $0.name == name }) { return d }
    if Daemon.isSocketLive(), (try? await Engine.shared.containers())?.contains(where: { $0.name == name }) == true {
        fail("\(name) isn't a desktop. A machine has the Mac's /Users and /Volumes unless made with --no-files; a container gets folders with docker run -v.")
    }
    fail("no desktop is named \(name). hb ls shows what there is.")
}

func newDesktop(_ name: String, _ id: String, x86: Bool, gpu: Bool) async {
    guard let system = Desktops.systems.first(where: { $0.id == id }) else {
        fail("no desktop \(id). Pick one of: \(Desktops.systems.map(\.id).joined(separator: ", "))")
    }
    var password = isatty(0) == 1 ? String(cString: getpass("Password for \(Desktops.defaultUser) on \(name): ")) : readLine() ?? ""
    if isatty(0) == 1, String(cString: getpass("Again: ")) != password { fail("the passwords differ.") }
    defer { password = "" }
    do {
        try await Desktops.create(name: name, system: system, user: Desktops.defaultUser, password: password, memoryGiB: Desktops.defaultMemoryGiB,
                                  diskGiB: Desktops.defaultDiskGiB, x86: x86, gpu: gpu, progress: progress)
    } catch { fail("\(error)") }
    if isatty(1) == 1 { print() }
    print("Ready. Harbor shows its screen\(system.isWindows ? "." : "; hb shell \(name) opens a shell in it.")")
}

/// What a machine that takes minutes to make says meanwhile.
func progress(_ line: String) {
    if isatty(1) == 1 { print("\r\u{1B}[K\(line)", terminator: ""); fflush(stdout) } else { print(line) }
}

setlinebuf(stdout)  // progress lines in order with stderr's, through a pipe too
var args = Array(CommandLine.arguments.dropFirst())
let command = args.isEmpty ? "help" : args.removeFirst()

let verbs = ["ssh": "shell", "sh": "shell", "exec": "run", "log": "logs", "delete": "rm", "list": "ls", "ps": "ls", "create": "new", "--version": "version"]
let verb = verbs[command] ?? command
if takes[verb] != nil || ["run", "debug", "screen", "mcp"].contains(verb), ["--help", "-h"].contains(args.first) {
    print(usage)
    exit(0)
}
/// `hb logs -n LINES`: print the last LINES and stop instead of following.
let tail: Int? = (verb == "logs" ? take("-n", from: &args) : nil).map {
    guard let n = Int($0), n > 0 else { fail("-n takes a number of lines, like -n 50.") }
    return n
}
/// `hb rm NAME --snapshot SNAPSHOT`
let snapshot = verb == "rm" ? take("--snapshot", from: &args) : nil
/// `hb new NAME --iso FILE`
let iso = verb == "new" ? take("--iso", from: &args) : nil
/// `hb new NAME --iso FILE --in FOLDER`
let diskFolder = iso != nil ? take("--in", from: &args) : nil
/// `hb share DESKTOP FOLDER --at PLACE`
let place = verb == "share" ? take("--at", from: &args) : nil
if let ok = takes[iso != nil ? "new --iso" : verb == "new" && args.contains("--desktop") ? "new --desktop" : verb] {
    if let flag = args.first(where: { $0.hasPrefix("-") && !ok.flags.contains($0) }) { fail("hb \(command) has no \(flag) here: hb help shows what it takes.") }
    let names = args.filter { !$0.hasPrefix("-") }
    if names.count > ok.names { fail("hb \(command) doesn't take \(names[ok.names]): hb help shows what it takes.") }
}
let desktops = Desktops.list()
if let name = args.first(where: { !$0.hasPrefix("-") }), let d = desktops.first(where: { $0.name == name }),
   ["shell", "ssh", "sh", "run", "exec", "logs", "log", "open", "start", "stop", "restart", "rm", "delete", "rename", "export", "snapshot", "snapshots", "rollback"].contains(command) {
    if command == "run" || command == "exec", args.count < 2 { fail("hb run NAME COMMAND...") }
    await desktop(d, verb, Array(args.drop { $0 != name }.dropFirst()) + args.prefix { $0 != name })
} else if let d = desktops.first(where: { $0.name == command }) {
    await desktop(d, args.isEmpty ? "shell" : "run", args)
}

switch command {
case "help", "-h", "--help":
    print(usage)

case "version", "--version":
    print("hb \(Harbor.version)")

case "ls", "list", "ps":
    let all = await everything(orNone: true)
    let machines = all.filter { $0.machine != nil }.sorted { $0.name < $1.name }
    let containers = all.filter { $0.machine == nil && !$0.isKubernetes }.sorted { $0.name < $1.name }
    var pods: [String: [ContainerView]] = [:], hidden = Set<String>()
    for c in all where isPodContainer(c) {
        if c.labels["io.kubernetes.pod.namespace"] == "kube-system", !args.contains("-a") { hidden.insert(podPath(c)); continue }
        pods[podPath(c), default: []].append(c)
    }
    if args.contains("--json") {
        let rows: [[String: String?]] = machines.map {
            let o = describe(Machines.Options(labels: $0.labels))
            return ["name": $0.name, "state": $0.state, "distro": $0.machine, "domain": $0.domain, "sandbox": o.isEmpty ? nil : o.joined(separator: ", ")]
        }
            + desktops.map { ["name": $0.name, "state": Desktops.runningPID($0) == nil ? "exited" : "running", "desktop": $0.system, "domain": $0.domain] }
        print(String(decoding: JSON.encode([
            "machines": rows.map { $0.compactMapValues { $0 } }.sorted { $0["name"]! < $1["name"]! },
            "containers": containers.map { c in
                ["name": c.name, "id": c.shortID, "state": c.state, "status": c.statusText, "image": c.image.components(separatedBy: "@")[0],
                 "domain": c.domain, "project": c.project, "service": c.service].compactMapValues { $0 }
            },
            "pods": pods.keys.sorted().map { path in ["name": path, "state": pods[path]!.contains(where: \.isRunning) ? "running" : pods[path]![0].state] },
        ]), as: UTF8.self))
        break
    }
    if machines.isEmpty, desktops.isEmpty, containers.isEmpty, pods.isEmpty { print("Nothing yet. hb new NAME makes a Linux machine."); break }
    table("MACHINES", (machines.map {
        [$0.name, $0.state, ([$0.machine ?? ""] + describe(Machines.Options(labels: $0.labels))).joined(separator: ", "), $0.domain]
    } + desktops.map {
        [$0.name, Desktops.runningPID($0) == nil ? "exited" : "running", "\($0.system) desktop", $0.domain]
    }).sorted { $0[0] < $1[0] })
    if !machines.isEmpty || !desktops.isEmpty, !containers.isEmpty || !pods.isEmpty { print() }
    table("CONTAINERS", containers.map { [$0.name, $0.state, $0.image.components(separatedBy: "@")[0], $0.domain] })
    if !containers.isEmpty, !pods.isEmpty { print() }
    table("PODS", pods.keys.sorted().map { path in [path, pods[path]!.contains(where: \.isRunning) ? "running" : pods[path]![0].state] })
    if !hidden.isEmpty { print("\n\(hidden.count) more in kube-system: hb ls -a") }

case "shell", "ssh", "sh":
    let all = await everything()
    let t: Target
    if let name = args.first {
        t = find(name, in: all)
    } else {
        let machines = all.filter { $0.machine != nil }
        guard machines.count == 1 else {
            fail(machines.isEmpty ? "no machines yet: hb new NAME makes one." : "which one? hb shell NAME, with one of: \(machines.map(\.name).sorted().joined(separator: ", "))")
        }
        t = Target(c: machines[0], kind: .machine)
    }
    await shell(t)

case "debug":
    var context: String?
    if let k = args.firstIndex(where: { $0 == "-c" || $0 == "--context" }), k + 1 < args.count {
        context = args[k + 1]
        args.removeSubrange(k...k + 1)
    }
    guard let name = args.first else { fail("hb debug NAME [-c CONTEXT]") }
    let id: String, shown: String
    if let context {
        // Another Docker host: its containers aren't Harbor's.
        let found = DebugShell.cli(context, ["inspect", "-f", "{{.Id}} {{.State.Running}}", name])
        let words = found.out.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard found.status == 0, words.count == 2 else { fail(found.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard words[1] == "true" else { fail("\(name) isn't running on \(context).") }
        (id, shown) = (words[0], name)
    } else {
        let t = find(name, in: await everything())
        guard t.c.isRunning else { fail("\(t.name) isn't running: hb start \(t.name)") }
        (id, shown) = (t.c.id, t.name)
    }
    do {
        try await DebugShell.prepare(context: context) { FileHandle.standardError.write(Data("Preparing the debug tools, once (a few minutes)…\n".utf8)) }
    } catch { fail("the debug tools didn't build: \(error)") }
    let (exe, debugArgs) = DebugShell.command(id, name: shown, context: context)
    var argv = ([exe] + debugArgs).map { strdup($0) } + [nil]
    execv(exe, &argv)
    fail("can't run \(exe): \(String(cString: strerror(errno)))")

case "screen":
    guard args.count >= 2 else { fail("hb screen DESKTOP ACTION: hb help shows them.") }
    guard let d = desktops.first(where: { $0.name == args[0] }) else { fail("no desktop is named \(args[0]). hb ls shows what there is.") }
    // Right after the desktop: --intent WORDS, shown under the agent's pointer in the app, and --shot FILE.png, a
    // picture once the screen settles after the action, and --wait SECONDS, how long shot waits for the screen to change.
    var intent: String?, shot: String?, wait: Double?
    while args.count >= 4, ["--intent", "--shot", "--wait"].contains(args[1]) {
        switch args[1] { case "--intent": intent = args[2]; case "--shot": shot = args[2]; default: wait = Double(args[2]) }
        args.removeSubrange(1...2)
    }
    let action = args[1], rest = Array(args.dropFirst(2))
    func place(_ k: Int) -> CGPoint {
        guard k + 1 < rest.count, let x = Double(rest[k]), let y = Double(rest[k + 1]) else { fail("hb screen \(d.name) \(action) X Y...") }
        return CGPoint(x: x, y: y)
    }
    do {
        let screen = try DesktopControl(d)
        screen.intent = intent
        let started = Date()
        switch action {
        case "shot":
            guard let path = rest.first else { fail("hb screen \(d.name) shot FILE.png [X Y WIDTH HEIGHT]") }
            if let wait { screen.differs() ? screen.settle(since: .distantPast, within: 0) : screen.settle(since: started, within: wait) }
            let region = rest.count >= 5 ? CGRect(origin: place(1), size: CGSize(width: Double(rest[3]) ?? 0, height: Double(rest[4]) ?? 0)) : nil
            let image = try screen.picture(region: region)
            try DesktopControl.png(image, to: URL(fileURLWithPath: path))
            if region == nil { screen.saw(image) }
            print("\(path): \(image.width)×\(image.height)")
        case "click":
            let button = rest.contains("right") ? 1 : rest.contains("middle") ? 2 : 0
            let held = rest.dropFirst(2).filter { !["left", "right", "middle", "double"].contains($0) }
            try screen.click(place(0), button: button, count: rest.contains("double") ? 2 : 1, holding: held.isEmpty ? nil : held.joined(separator: "+"))
        case "move": try screen.move(place(0))
        case "drag": try screen.drag(from: place(0), to: place(2))
        case "scroll":
            let way = ["up": (0, -1), "down": (0, 1), "left": (-1, 0), "right": (1, 0)][rest.count > 2 ? rest[2] : ""]
            guard let way else { fail("hb screen \(d.name) scroll X Y up|down|left|right [NOTCHES]") }
            let n = rest.count > 3 ? Int(rest[3]) ?? 3 : 3
            try screen.scroll(at: place(0), right: way.0 * n, down: way.1 * n)
        case "type": try screen.type(rest.joined(separator: " "))
        case "key":
            guard !rest.isEmpty else { fail("hb screen \(d.name) key KEYS...") }
            for k in rest { try screen.keys(k) }
        default: fail("no screen action \(action): hb help shows them.")
        }
        if let shot, action != "shot" {
            screen.settle(since: started)
            // The pointer isn't in pictures, so after a move, for one, there's often nothing new to see.
            guard screen.changed(since: started) else { print("The screen didn't change."); break }
            let image = try screen.picture()
            try DesktopControl.png(image, to: URL(fileURLWithPath: shot))
            screen.saw(image)
            print("\(shot): \(image.width)×\(image.height)")
        } else if action != "shot" {
            screen.saw()  // before what it does shows, so that a shot with --wait after it waits for that
        }
    } catch { fail("\(error)") }

case "skill":
    guard args.isEmpty else { fail("there's nothing to install: hb mcp gives agents the skill itself.") }
    print(Skill.text)

case "mcp":
    guard let hb = Bundle.main.executablePath else { fail("can't find hb itself.") }
    MCP.serve(hb: hb)

case "run", "exec":
    guard args.count >= 2 else { fail("hb run NAME COMMAND...") }
    await run(find(args[0], in: await everything()), Array(args.dropFirst()))

case "logs", "log":
    guard let name = args.first else { fail("hb logs NAME") }
    let id = find(name, in: await everything()).c.id
    docker(tail.map { ["logs", "--tail", "\($0)", id] } ?? ["logs", "-f", "--tail", "200", id])

case "open":
    guard let name = args.first else { fail("hb open NAME") }
    let t = find(name, in: await everything())
    notForPods(t, "open its service, or reach")
    var c = t.c
    c.webPort = Harbor.readWebPorts()[c.id]
    guard let url = c.webURL else { fail("\(t.name) has no web address.") }
    print(url.absoluteString)
    _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: [url.absoluteString])

case "urls":
    let name = args.first { !$0.hasPrefix("-") }
    var all = await everything(orNone: true)
    let web = Harbor.readWebPorts()
    for k in all.indices { all[k].webPort = web[all[k].id] }
    let closed: Set<String>
    do { closed = !VM.isRunning ? [] : Set(try await Engine.shared.networkRows().filter(\.internal).map(\.name)) } catch { fail("\(error)") }
    var services: [ServiceRow] = []
    if await Kubernetes.status()?.isRunning == true {
        if let s = await Kubernetes.services() { services = s } else { FileHandle.standardError.write(Data("hb: Kubernetes doesn't answer, so its services are left out.\n".utf8)) }
    }
    typealias Row = (name: String, port: String, urls: [String])
    func rows(_ name: String, _ urls: [(port: String, urls: [String])]) -> [Row] { urls.map { (name, $0.port, $0.urls) } }
    let own = all.filter { c in !c.isKubernetes && (name.map { c.name == $0 || $0.count >= 4 && c.id.hasPrefix($0) } ?? true) }.sorted { $0.name < $1.name }
    let on = desktops.filter { (name == nil || $0.name == name) && Desktops.runningPID($0) != nil }
    let asked = services.filter { s in name.map { s.name == $0 || s.id == $0 } ?? (!s.isSystem || args.contains("-a")) }.sorted { $0.id < $1.id }
    let groups: [(title: String, kind: String, rows: [Row])] = [
        ("MACHINES", "machine", own.filter { $0.machine != nil }.flatMap { rows($0.name, $0.urls(closed: closed)) } + on.flatMap { rows($0.name, [("any", [$0.domain])]) }),
        ("CONTAINERS", "container", own.filter { $0.machine == nil }.flatMap { rows($0.name, $0.urls(closed: closed)) }),
        ("SERVICES", "service", asked.flatMap { rows($0.id, $0.urls(webPorts: web)) }),
    ].filter { !$0.rows.isEmpty }
    if groups.isEmpty {
        if let name { fail("nothing that answers is named \(name): it's stopped, has no network, or isn't there. hb urls shows what answers.") }
        if !args.contains("--json") { print("Nothing answers: no container, service, machine or desktop is running.") }
    }
    if args.contains("--json") {
        print(String(decoding: JSON.encode(groups.flatMap { g in
            g.rows.map { ["kind": g.kind, "name": $0.name, "port": $0.port, "urls": $0.urls] as [String: Any] }
        }), as: UTF8.self))
        break
    }
    for (k, g) in groups.enumerated() {
        if k > 0 { print() }
        table(g.title, g.rows.map { [$0.name, $0.port, $0.urls.joined(separator: "  ")] })
    }

case "share", "unshare":
    guard args.count >= 2 else { fail("hb \(command) DESKTOP FOLDER...") }
    guard place == nil || args.count == 2 else { fail("hb share DESKTOP FOLDER --at PLACE: one folder at a time.") }
    var d = await sharing(args[0])
    do {
        let folders = Array(args.dropFirst())
        let paths = try command == "share" ? d.share(folders) : d.unshare(folders)
        if let place { try d.put(paths[0], at: place) }
        try Desktops.save(d)
        for path in paths {
            if command == "unshare" { print("\(path): no longer shared with \(d.name)") }
            else if let tag = Desktops.shareTags(d).first(where: { $0.path == path })?.tag { print("\(path): \(Desktops.sharePlace(d, tag)) in \(d.name)") }
        }
        if command == "share", d.isISO { print("They're there once this has run in \(d.name), which it needs only once: \(Desktops.mountShares)") }
    } catch { fail("\(error)") }

case "disk":
    guard let name = args.first else { fail("hb disk DESKTOP: hb help shows what it does.") }
    let d = await sharing(name), what = args.dropFirst().first, rest = Array(args.dropFirst(2))
    func folder(_ k: Int) -> URL? { rest.count > k ? URL(fileURLWithPath: rest[k]) : nil }
    func size(_ n: Int64, _ style: ByteCountFormatter.CountStyle) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: style) }
    let later = Desktops.runningPID(d) == nil ? "" : ", once you restart it: hb restart \(name)"
    do {
        switch (what, rest.count) {
        case (nil, _):
            let all = [Desktops.disk(d, Desktops.systemDisk)] + Desktops.disks(d)
            table("DISKS", all.map { [$0.id, $0.problem == nil ? "\(size($0.used, .file)) of \(size($0.size, .binary))" : "missing", $0.file.path] })
        case ("add", 1...2):
            guard let gib = Int(rest[0]) else { fail("hb disk \(name) add GB: a number, like 500.") }
            let disk = try Desktops.addDisk(name, gib: gib, in: folder(1))
            print("\(name): has the disk \(disk.id), \(disk.file.path)\(later)")
            if let warning = Desktops.tooLarge(gib: gib, in: folder(1)) { print(warning) }
        case ("use", 1):
            let disk = try Desktops.useDisk(name, URL(fileURLWithPath: rest[0]))
            print("\(name): has the disk \(disk.id), \(disk.file.path)\(later)")
        case ("move", 1...2):
            print("Moving…")
            try Desktops.moveDisk(name, rest[0], to: folder(1))
            print("\(name): its disk \(rest[0]) is at \(Desktops.disk(d, rest[0]).file.path)")
        case ("remove", 1):
            let file = try Desktops.removeDisk(name, rest[0])
            print("\(name): no longer has the disk \(rest[0])\(file.map { ". It's at \($0.path)" } ?? "")")
        default: fail("hb disk DESKTOP [add GB [FOLDER] | use FILE | move ID [FOLDER] | remove ID]")
        }
    } catch { fail("\(error)") }

case "shares":
    var of = desktops
    if let name = args.first { of = [await sharing(name)] }
    let rows = of.flatMap { d in
        (d.sharesFiles ? ["/Users", "/Volumes"].map { [d.name, $0, $0] } : []) + Desktops.shareTags(d).map { [d.name, $0.path, Desktops.sharePlace(d, $0.tag)] }
    }
    if rows.isEmpty { print("No shared folders: hb share \(args.first ?? "DESKTOP") FOLDER shares one.") }
    table("SHARED FOLDERS", rows)

case "export":  // a desktop's went to desktop()
    fail(args.count < 2 ? "hb export DESKTOP FILE" : "no desktop is named \(args[0]), and only desktops can be exported. hb ls shows what there is.")

case "import":
    guard let path = args.first else { fail("hb import FILE [NAME]") }
    print("Unpacking \(path)…")
    do {
        let d = try await Desktops.importCopy(URL(fileURLWithPath: path), name: args.dropFirst().first)
        print("\(d.name): imported; hb start \(d.name) starts it")
    } catch { fail("\(error)") }

case "start", "stop", "restart":
    guard let name = args.first else { fail("hb \(command) NAME") }
    let t = find(name, in: await everything())
    if command != "restart" { notForPods(t, "\(command)") }
    let temporary = command == "stop" && t.kind == .machine && Machines.Options(labels: t.c.labels).temporary
    if temporary {
        // Docker would delete it too, but not the image of a deleted snapshot it ran from.
        // shortcut: one stopped another way (docker stop, the VM's) leaves that image; clean up in remove's way if that shows up.
        do { try await Machines.remove(t.name) } catch { fail("\(t.name) didn't stop: \(error)") }
    } else {
        let r = dockerResult([command, t.c.id])
        guard r.status == 0 else { fail("\(t.name) didn't \(command): \(r.problem)") }
    }
    print("\(t.name): \(temporary ? "stopped and deleted, as it was temporary" : command == "stop" ? "stopped" : command == "start" ? "started" : "restarted")")

case "rm", "delete":
    guard let name = args.first(where: { !$0.hasPrefix("-") }) else { fail("hb rm NAME [--snapshot SNAPSHOT]") }
    if let snapshot {
        do { try await Machines.deleteSnapshots(name, tag: snapshot) } catch { fail("\(error)") }
        print("\(name): snapshot \(snapshot) deleted")
        break
    }
    let all = await everything()
    // A temporary machine is gone once it stops; its snapshots stay until this.
    if !all.contains(where: { $0.name == name }), let s = try? await Machines.snapshots(name), !s.isEmpty {
        do { try await Machines.deleteSnapshots(name) } catch { fail("\(error)") }
        print("\(name): its \(s.count) snapshot\(s.count == 1 ? "" : "s") deleted")
        break
    }
    let t = find(name, in: all)
    notForPods(t, "delete")
    if t.kind == .machine, !args.contains("-f"), !args.contains("--force") {
        guard isatty(0) == 1 else { fail("deleting a machine asks first; hb rm -f \(t.name) doesn't.") }
        print("Delete the machine \(t.name)? Everything in it outside /Users and /Volumes is deleted, and its snapshots. [y/N] ", terminator: "")
        guard readLine()?.lowercased().hasPrefix("y") == true else { exit(1) }
    }
    if t.kind == .machine {
        do { try await Machines.remove(t.name) } catch { fail("couldn't delete \(t.name): \(error)") }
        do { try await Machines.deleteSnapshots(t.name) } catch { fail("\(t.name) is deleted, but not its snapshots: \(error)") }
    } else {
        let r = dockerResult(["rm", "-f", t.c.id])
        guard r.status == 0 else { fail("couldn't delete \(t.name): \(r.problem)") }
    }
    print("\(t.name): deleted")

case "rename":
    guard args.count == 2 else { fail("hb rename NAME NEW") }
    let t = find(args[0], in: await everything())
    guard t.kind == .machine else { fail("\(t.name) isn't a machine: docker rename \(t.name) \(args[1]) renames a container.") }
    do { try await Machines.rename(t.name, to: args[1]) } catch { fail("\(error)") }
    print("\(t.name): now \(args[1])")

case "snapshot":
    guard let name = args.first else { fail("hb snapshot NAME [SNAPSHOT]") }
    let t = find(name, in: await everything())
    guard t.kind == .machine else { fail("\(t.name) isn't a machine: only machines have snapshots.") }
    do { print("\(t.name): snapshot \(try await Machines.snapshot(t.name, tag: args.dropFirst().first)) made") } catch { fail("\(error)") }

case "snapshots":
    let s: [(machine: String, tag: String, created: String, size: String)]
    do { s = try await Machines.snapshots(args.first) } catch { fail("\(error)") }
    if s.isEmpty { print(args.first.map { "\($0) has no snapshots: hb snapshot \($0) makes one." } ?? "No snapshots: hb snapshot NAME makes one."); break }
    table("SNAPSHOTS", s.map { [$0.machine, $0.tag, $0.created, $0.size] })

case "rollback":
    guard let name = args.first else { fail("hb rollback NAME [SNAPSHOT]") }
    if let c = await everything().first(where: { $0.name == name }), c.machine == nil { fail("\(name) isn't a machine: only machines have snapshots.") }
    do { print("\(name): back to snapshot \(try await Machines.rollback(name, to: args.dropFirst().first))") } catch { fail("\(error)") }
    await ready(find(name, in: await everything()))

case "new", "create":
    guard let name = args.first, !name.hasPrefix("-") else { fail("hb new NAME [DISTRO] [--intel] [--temp] [--no-files] [--offline]") }
    guard Machines.isValidName(name) else { fail("a machine name is lowercase letters, digits and dashes, like my-box.") }
    if desktops.contains(where: { $0.name == name }) { fail("\(name) is taken. hb ls shows what there is.") }
    if let iso {
        do {
            try await Desktops.create(name: name, iso: URL(fileURLWithPath: iso), memoryGiB: Desktops.defaultMemoryGiB, diskGiB: Desktops.defaultDiskGiB,
                                      in: diskFolder.map { URL(fileURLWithPath: $0) }, progress: progress)
        } catch { fail("\(error)") }
        if isatty(1) == 1 { print() }
        print("Started. Harbor shows its screen, where you install it.")
        break
    }
    let id = args.dropFirst().first { !$0.hasPrefix("-") } ?? "ubuntu"
    if args.contains("--desktop") { await newDesktop(name, id, x86: args.contains("--intel"), gpu: !args.contains("--no-gpu")); break }
    guard let distro = Machines.distros.first(where: { $0.id == id }) else {
        fail("no distro \(id). Pick one of: \(Machines.distros.map(\.id).joined(separator: ", "))")
    }
    let intel = args.contains("--intel")
    let all = await everything()
    if all.contains(where: { $0.name == name }) { fail("\(name) is taken. hb ls shows what there is.") }
    let options = Machines.Options(temporary: args.contains("--temp"), files: !args.contains("--no-files"), network: !args.contains("--offline"))
    let what = ((intel || distro.x86Only ? ["Intel"] : []) + describe(options)).joined(separator: ", ")
    print("Making \(name), \(distro.name)\(what.isEmpty ? "" : " (\(what))")…")
    do { try await Machines.create(name: name, distro: distro, x86: intel, options: options) } catch { fail("\(error)") }
    await ready(find(name, in: await everything()))
    print("Ready. hb shell \(name) opens it\(options.network ? "; it's also \(name).\(Harbor.domain)" : "")\(options.temporary ? ". hb stop \(name) deletes it" : "").")

default:
    // hb MACHINE [COMMAND...]: a machine's name works as a command of its own.
    guard Daemon.isSocketLive() else { fail("there's no \(command) command, and Harbor isn't running, so no machine either. hb help shows the commands.") }
    if let m = await everything().first(where: { $0.machine != nil && $0.name == command }) {
        let t = Target(c: m, kind: .machine)
        if args.isEmpty { await shell(t) } else { await run(t, args) }
    }
    FileHandle.standardError.write(Data("hb: there's no \(command) command.\n\n\(usage)\n".utf8))
    exit(2)
}
