import Foundation
import HarborCore

// harbord: runs Harbor's Linux VM and serves its Docker socket, DNS and port forwards without the app.
let usage = """
    usage: harbord                      run the VM and serve Docker, names and ports (what the app does)
           harbord context              point the docker CLI at Harbor
           harbord debug CONTAINER      a shell with real tools beside a running container
           harbord kubernetes [on|off|reset]
           harbord sh COMMAND           run a command in the Linux VM
           harbord stop                 power the Linux VM off
           harbord dns-setup            how to send *.harbor.local lookups to Harbor
    """

switch CommandLine.arguments.dropFirst().first {
case "help", "-h", "--help":
    print(usage)
case "context":
    print(Daemon.installDockerContext(use: true), terminator: "")
case "stop":
    await VM.stop()
case "sh":
    print(try await VM.run(CommandLine.arguments.dropFirst(2).joined(separator: " "), timeout: 600), terminator: "")
case "debug":
    guard let name = CommandLine.arguments.dropFirst(2).first else { print(usage); exit(2) }
    guard let c = try await Engine.shared.containers().first(where: { $0.name == name || $0.id.hasPrefix(name) }), c.state == "running" else {
        FileHandle.standardError.write(Data("harbord: no running container \(name)\n".utf8))
        exit(1)
    }
    FileHandle.standardError.write(Data("Preparing debug tools…\n".utf8))
    try await DebugShell.prepare()
    let (exe, args) = DebugShell.command(c.id, name: c.name)
    var argv = ([exe] + args).map { strdup($0) } + [nil]
    execv(exe, &argv)
    perror("harbord: docker")
    exit(1)
case "kubernetes":
    switch CommandLine.arguments.dropFirst(2).first {
    case "on": try await Kubernetes.enable()
    case "off": try await Kubernetes.stop()
    case "reset": try await Kubernetes.delete(); try await Kubernetes.enable()
    default: print(await Kubernetes.status().map { "\($0.state) (API https://\(VM.guestIP):6443)" } ?? "off")
    }
case "dns-setup":
    print("Run once (needs admin):\n  sudo sh -c \"\(Daemon.resolverCommand)\"")
case nil:
    // A second daemon would take over the socket and DNS from the one already serving (the app's).
    guard !Daemon.isSocketLive() else {
        FileHandle.standardError.write(Data("harbord: Harbor is already running (\(Harbor.socketPath) answers)\n".utf8))
        exit(1)
    }
    signal(SIGPIPE, SIG_IGN)
    try await Daemon.run()
default:
    // Unknown commands used to start a second daemon; now they only print this.
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}
