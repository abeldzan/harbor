import Foundation

/// A shell with real tools beside any running container, even one with no shell of its own (distroless, scratch):
/// a toolbox container that shares the container's processes and network, with its files at /proc/1/root. The
/// container itself is not changed.
public enum DebugShell {
    public static let image = "harbor-debug:1"

    /// Built once from Alpine; `apk add` installs more for the session.
    static let dockerfile = """
        FROM alpine:3
        RUN apk add --no-cache bash bash-completion curl wget vim nano htop strace lsof tcpdump bind-tools iproute2 \\
            iputils procps psmisc jq less file net-tools ca-certificates
        ENV PS1='\\[\\e[33m\\]debug\\[\\e[0m\\] \\w # '
        """

    /// Builds the toolbox image unless it exists. Takes about 20 s the first time.
    public static func prepare() async throws {
        if (try? await VM.run("docker image inspect \(image) >/dev/null 2>&1 && echo ok", timeout: 15))?.contains("ok") == true { return }
        let out = try await VM.run("printf '%s\\n' \(shellQuote(dockerfile)) | HOME=/root docker build -q -t \(image) - 2>&1; echo exit=$?", timeout: 600)
        guard out.contains("exit=0") else { throw Docker.Failure(description: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// The docker CLI call a terminal runs: the toolbox, attached to the container's PID and network namespaces.
    public static func command(_ containerID: String, name: String) -> (executable: String, args: [String]) {
        let banner = "Debug shell beside \(name): its processes (ps), network and files (/proc/1/root, the current folder). "
            + "Install more tools with apk add. The container is not changed."
        let start = "printf '\\033[2m%s\\033[0m\\n' \(shellQuote(banner)); cd /proc/1/root 2>/dev/null; exec bash"
        return (Daemon.dockerCLI, [
            "-H", "unix://\(Harbor.socketPath)", "run", "--rm", "-it",
            "--pid", "container:\(containerID)", "--network", "container:\(containerID)",
            "--cap-add", "SYS_PTRACE", "--cap-add", "NET_ADMIN", "--cap-add", "NET_RAW",
            "-e", "TERM=xterm-256color", "--label", "dev.harbor.debug=\(containerID)",
            image, "bash", "-c", start,
        ])
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
