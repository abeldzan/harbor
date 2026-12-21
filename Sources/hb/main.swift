import Foundation
import HarborCore

// hb: Harbor from the terminal. Shells into machines, containers and pods, and the everyday things around them.
// Everything goes through the docker CLI against Harbor's socket; a pod is reached through its container.
let usage = """
    hb: Harbor in your terminal

      hb MACHINE [COMMAND...]          open a shell in a Linux machine, or run a command in it
      hb ls [-a]                       list machines, containers and pods (-a: Kubernetes' own too)
      hb shell NAME                    open a shell in a machine, container or pod
      hb debug NAME [-c CONTEXT]       a shell with tools beside a container, even one without a shell;
                                       harbor install NAME in it adds more. -c: a docker context's host
      hb run NAME COMMAND...           run a command in it
      hb logs NAME                     follow its logs
      hb open NAME                     open its web page in your browser
      hb start | stop | restart NAME
      hb rm NAME                       delete a machine or container

      hb new NAME [DISTRO] [--intel]   make a Linux machine: your user, sudo, and your Mac's files at /Users
                                       DISTRO: \(Machines.distros.map(\.id).joined(separator: ", ")) (ubuntu if left out)
                                       --intel runs it as x86-64
      hb new NAME SYSTEM --desktop [--intel]
                                       make one with a screen, which Harbor shows
                                       SYSTEM: \(Desktops.systems.map(\.id).joined(separator: " or "))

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

/// The docker CLI against Harbor, quietly, for its exit status.
@discardableResult
func dockerStatus(_ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: Daemon.dockerCLI)
    p.arguments = ["-H", "unix://\(Harbor.socketPath)"] + args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

func everything() async -> [ContainerView] {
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

/// Waits for a machine's first-start setup (its user) to finish, starting it if it's stopped.
func ready(_ t: Target) {
    if !t.c.isRunning {
        FileHandle.standardError.write(Data("Starting \(t.name)…\n".utf8))
        guard dockerStatus(["start", t.c.id]) == 0 else { fail("\(t.name) didn't start: hb logs \(t.name) shows why.") }
    }
    var said = false
    for _ in 0..<600 {
        if dockerStatus(["exec", t.c.id, "test", "-e", "/etc/harbor-machine"]) == 0 { return }
        if !said { FileHandle.standardError.write(Data("Setting up \(t.name)…\n".utf8)); said = true }
        sleep(1)
    }
    fail("\(t.name) is still setting up: hb logs \(t.name) shows how far it got.")
}

/// A shell in it: a machine's as the user, in their home; else bash, or sh.
func shell(_ t: Target) -> Never {
    if t.kind == .machine {
        ready(t)
        docker(Machines.shell(t.c.name))
    }
    guard t.c.isRunning else { fail("\(t.name) isn't running: hb start \(t.name)") }
    // An image with no sh (distroless) can't open a shell; `hb debug NAME` brings one along.
    docker(["exec", "-it", "-e", "TERM=xterm-256color", t.c.id, "sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi"])
}

/// A command in it: in a machine as the user, from their home.
func run(_ t: Target, _ command: [String]) -> Never {
    var exec = ["exec", isatty(0) == 1 && isatty(1) == 1 ? "-it" : "-i"]
    if t.kind == .machine {
        ready(t)
        exec += ["-u", NSUserName(), "-w", "/home/\(NSUserName())"]
    } else if !t.c.isRunning {
        fail("\(t.name) isn't running: hb start \(t.name)")
    }
    docker(exec + [t.c.id] + command)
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
    if d.isWindows, command == "shell" || command == "run" { fail("\(d.name) runs Windows, which hb can't run commands in: open it in Harbor.") }
    switch command {
    case "shell":
        await ready()
        become(Desktops.shell(d))
    case "run":
        await ready()
        become(Desktops.shell(d, command: args, terminal: isatty(0) == 1 && isatty(1) == 1))
    case "logs":
        become(("/usr/bin/tail", ["-n", "200", "-F", Desktops.log(d).path]))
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
    case "rm":
        if !args.contains("-f"), !args.contains("--force") {
            guard isatty(0) == 1 else { fail("deleting a machine asks first; hb rm -f \(d.name) doesn't.") }
            print("Delete the machine \(d.name)? Its disk, with everything on it, is deleted. [y/N] ", terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else { exit(1) }
        }
        do { try await Desktops.delete(d) } catch { fail("\(error)") }
        print("\(d.name): deleted")
    default:
        fail("\(d.name) is a desktop: open it in Harbor.")
    }
    exit(0)
}

func newDesktop(_ name: String, _ id: String, x86: Bool) async {
    guard let system = Desktops.systems.first(where: { $0.id == id }) else {
        fail("no desktop \(id). Pick one of: \(Desktops.systems.map(\.id).joined(separator: ", "))")
    }
    var password = isatty(0) == 1 ? String(cString: getpass("Password for \(Desktops.defaultUser) on \(name): ")) : readLine() ?? ""
    if isatty(0) == 1, String(cString: getpass("Again: ")) != password { fail("the passwords differ.") }
    defer { password = "" }
    do {
        try await Desktops.create(name: name, system: system, user: Desktops.defaultUser, password: password, memoryGiB: Desktops.defaultMemoryGiB,
                                  diskGiB: Desktops.defaultDiskGiB, x86: x86) { line in
            if isatty(1) == 1 { print("\r\u{1B}[K\(line)", terminator: ""); fflush(stdout) } else { print(line) }
        }
    } catch { fail("\(error)") }
    if isatty(1) == 1 { print() }
    print("Ready. Harbor shows its screen\(system.isWindows ? "." : "; hb shell \(name) opens a shell in it.")")
}

setlinebuf(stdout)  // progress lines in order with stderr's, through a pipe too
var args = Array(CommandLine.arguments.dropFirst())
let command = args.isEmpty ? "help" : args.removeFirst()

let verbs = ["ssh": "shell", "sh": "shell", "exec": "run", "log": "logs", "delete": "rm"]
let desktops = Desktops.list()
if let name = args.first(where: { !$0.hasPrefix("-") }), let d = desktops.first(where: { $0.name == name }),
   ["shell", "ssh", "sh", "run", "exec", "logs", "log", "open", "start", "stop", "restart", "rm", "delete"].contains(command) {
    if command == "run" || command == "exec", args.count < 2 { fail("hb run NAME COMMAND...") }
    await desktop(d, verbs[command] ?? command, Array(args.drop { $0 != name }.dropFirst()) + args.prefix { $0 != name })
} else if let d = desktops.first(where: { $0.name == command }) {
    await desktop(d, args.isEmpty ? "shell" : "run", args)
}

switch command {
case "help", "-h", "--help":
    print(usage)

case "ls", "list", "ps":
    let all = await everything()
    let machines = all.filter { $0.machine != nil }.sorted { $0.name < $1.name }
    let containers = all.filter { $0.machine == nil && !$0.isKubernetes }.sorted { $0.name < $1.name }
    var pods: [String: [ContainerView]] = [:], hidden = Set<String>()
    for c in all where isPodContainer(c) {
        if c.labels["io.kubernetes.pod.namespace"] == "kube-system", !args.contains("-a") { hidden.insert(podPath(c)); continue }
        pods[podPath(c), default: []].append(c)
    }
    if machines.isEmpty, desktops.isEmpty, containers.isEmpty, pods.isEmpty { print("Nothing yet. hb new NAME makes a Linux machine."); break }
    table("MACHINES", (machines.map { [$0.name, $0.state, $0.machine ?? "", $0.domain] } + desktops.map {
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
    shell(t)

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
        try await DebugShell.prepare(context: context) { FileHandle.standardError.write(Data("Preparing the debug tools, once (about 30 seconds)…\n".utf8)) }
    } catch { fail("the debug tools didn't build: \(error)") }
    let (exe, debugArgs) = DebugShell.command(id, name: shown, context: context)
    var argv = ([exe] + debugArgs).map { strdup($0) } + [nil]
    execv(exe, &argv)
    fail("can't run \(exe): \(String(cString: strerror(errno)))")

case "run", "exec":
    guard args.count >= 2 else { fail("hb run NAME COMMAND...") }
    run(find(args[0], in: await everything()), Array(args.dropFirst()))

case "logs", "log":
    guard let name = args.first else { fail("hb logs NAME") }
    docker(["logs", "-f", "--tail", "200", find(name, in: await everything()).c.id])

case "open":
    guard let name = args.first else { fail("hb open NAME") }
    let t = find(name, in: await everything())
    notForPods(t, "open its service, or reach")
    var c = t.c
    c.webPort = Harbor.readWebPorts()[c.id]
    guard let url = c.webURL else { fail("\(t.name) has no web address.") }
    print(url.absoluteString)
    _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: [url.absoluteString])

case "start", "stop", "restart":
    guard let name = args.first else { fail("hb \(command) NAME") }
    let t = find(name, in: await everything())
    if command != "restart" { notForPods(t, "\(command)") }
    guard dockerStatus([command, t.c.id]) == 0 else { fail("\(t.name) didn't \(command): hb logs \(t.name) shows why.") }
    print("\(t.name): \(command == "stop" ? "stopped" : command == "start" ? "started" : "restarted")")

case "rm", "delete":
    guard let name = args.first(where: { !$0.hasPrefix("-") }) else { fail("hb rm NAME") }
    let t = find(name, in: await everything())
    notForPods(t, "delete")
    if t.kind == .machine, !args.contains("-f"), !args.contains("--force") {
        guard isatty(0) == 1 else { fail("deleting a machine asks first; hb rm -f \(t.name) doesn't.") }
        print("Delete the machine \(t.name)? Everything in it outside /Users and /Volumes is deleted. [y/N] ", terminator: "")
        guard readLine()?.lowercased().hasPrefix("y") == true else { exit(1) }
    }
    guard dockerStatus(["rm", "-f", t.c.id]) == 0 else { fail("couldn't delete \(t.name).") }
    print("\(t.name): deleted")

case "new", "create":
    guard let name = args.first, !name.hasPrefix("-") else { fail("hb new NAME [DISTRO] [--intel]") }
    guard Machines.isValidName(name) else { fail("a machine name is lowercase letters, digits and dashes, like my-box.") }
    if desktops.contains(where: { $0.name == name }) { fail("\(name) is taken. hb ls shows what there is.") }
    let id = args.dropFirst().first { !$0.hasPrefix("-") } ?? "ubuntu"
    if args.contains("--desktop") { await newDesktop(name, id, x86: args.contains("--intel")); break }
    guard let distro = Machines.distros.first(where: { $0.id == id }) else {
        fail("no distro \(id). Pick one of: \(Machines.distros.map(\.id).joined(separator: ", "))")
    }
    let intel = args.contains("--intel")
    let all = await everything()
    if all.contains(where: { $0.name == name }) { fail("\(name) is taken. hb ls shows what there is.") }
    print("Making \(name), \(distro.name)\(intel || distro.x86Only ? " (Intel)" : "")…")
    do { try await Machines.create(name: name, distro: distro, x86: intel) } catch { fail("\(error)") }
    ready(find(name, in: await everything()))
    print("Ready. hb shell \(name) opens it; it's also \(name).\(Harbor.domain).")

default:
    // hb MACHINE [COMMAND...]: a machine's name works as a command of its own.
    if let m = await everything().first(where: { $0.machine != nil && $0.name == command }) {
        let t = Target(c: m, kind: .machine)
        if args.isEmpty { shell(t) } else { run(t, args) }
    }
    FileHandle.standardError.write(Data("hb: there's no \(command) command.\n\n\(usage)\n".utf8))
    exit(2)
}
