import Foundation

/// A shell with real tools beside any running container, even one with no shell of its own (distroless, scratch):
/// a toolbox container that shares the container's processes and network, with its files at /proc/1/root. The
/// container itself is not changed. Tools added with `harbor install` stay, for every container: they are listed on
/// a volume all debug shells share, with the packages' cache, and installed again from it when a shell starts.
public enum DebugShell {
    public static let image = "harbor-debug:4"
    static let oldImages = ["harbor-debug:1", "harbor-debug:2", "harbor-debug:3"]
    /// What all debug shells share: /harbor/tools (the packages added), /harbor/cache (apk's), /harbor/history.
    static let volume = "harbor-debug"

    static let packages = """
        bash bash-completion zsh zsh-syntax-highlighting zsh-autosuggestions zsh-completions curl wget vim nano htop \
        strace lsof tcpdump bind-tools iproute2 iputils procps psmisc jq less file net-tools ca-certificates
        """

    /// `harbor install | remove | list`, in the toolbox.
    static let harborCommand = #"""
        #!/bin/sh
        # Tools that stay in every debug shell: what this installs is listed in /harbor/tools, on the volume all of
        # them share, and installed again from the cache there when one starts. The containers aren't changed.
        list=/harbor/tools
        fresh() { [ -n "$(find /harbor/cache -name 'APKINDEX*' -mmin -1440 2>/dev/null)" ] || apk update -q >/dev/null 2>&1; }
        # The package with the command $1, else the package named $1.
        package() {
            fresh
            p=$(apk search -x -q "cmd:$1" 2>/dev/null | head -n 1)
            [ -n "$p" ] || p=$(apk search -x -q "$1" 2>/dev/null | head -n 1)
            echo "$p"
        }
        case $1 in
        install)
            shift
            [ $# -gt 0 ] || { echo "harbor install NAME..." >&2; exit 2; }
            for n; do
                p=$(package "$n")
                [ -n "$p" ] || { echo "harbor: no package has $n" >&2; exit 1; }
                apk add -q --no-progress "$p" || exit 1
                grep -qx "$p" "$list" 2>/dev/null || echo "$p" >> "$list"
                echo "$n: installed $p, in every debug shell from now on"
            done ;;
        remove)
            shift
            [ $# -gt 0 ] || { echo "harbor remove NAME..." >&2; exit 2; }
            for n; do
                p=$n
                grep -qx "$p" "$list" 2>/dev/null || p=$(package "$n")
                grep -qx "$p" "$list" 2>/dev/null || { echo "harbor: $n wasn't added with harbor install" >&2; exit 1; }
                sed -i "/^$p\$/d" "$list"
                apk del -q "$p" >/dev/null
                echo "$n: removed $p"
            done ;;
        list) cat "$list" 2>/dev/null ;;
        package) package "$2" ;;
        *)
            echo "harbor install NAME...   add a command, or a package, to every debug shell"
            echo "harbor remove NAME...    take it out again"
            echo "harbor list              what has been added"
            [ "$1" = help ] || [ $# -eq 0 ] ;;
        esac
        """#

    /// What a debug shell starts with: the tools added before, from the cache when it has them.
    static let start = #"""
        #!/bin/sh
        mkdir -p /harbor/cache
        touch /harbor/tools
        if [ -s /harbor/tools ]; then
            apk add -q --no-progress --no-network $(cat /harbor/tools) 2>/dev/null || { apk update -q >/dev/null 2>&1; apk add -q --no-progress $(cat /harbor/tools); }
        fi
        printf '\033[2m%s\033[0m\n' "$HARBOR_BANNER"
        cd /proc/1/root 2>/dev/null
        exec zsh
        """#

    /// zsh, with the system's plugins (highlighting, suggestions, completions), and offering what isn't here.
    static let zshrc = #"""
        HISTFILE=/harbor/history HISTSIZE=10000 SAVEHIST=10000
        setopt inc_append_history hist_ignore_dups
        fpath+=(/usr/share/zsh/plugins/zsh-completions/src)
        autoload -Uz compinit && compinit -u -d /tmp/.zcompdump
        zstyle ':completion:*' menu select
        PROMPT="%F{yellow}debug%f %F{cyan}${HARBOR_CONTAINER}%f %~ %# "
        alias ls='ls --color=auto' grep='grep --color=auto'
        command_not_found_handler() {
            local p=$(harbor package "$1")
            if [[ -n $p ]]; then
                # The answer's line ends on the terminal, not in a pipe the command is part of.
                if read -q "?$1: command not found. Install package '$p' in every debug shell? [y/N] "; then
                    print -u2
                    harbor install "$p" >/dev/null && { rehash; "$@"; return }
                    return 127
                fi
                print -u2
            fi
            print -u2 "zsh: command not found: $1"
            return 127
        }
        """#

    /// Files go in as base64, so the Dockerfile builds with BuildKit or the legacy builder another host may have.
    static var dockerfile: String {
        func file(_ path: String, _ text: String, mode: String) -> String {
            "RUN echo \(Data((text + "\n").utf8).base64EncodedString()) | base64 -d > \(path) && chmod \(mode) \(path)"
        }
        return """
            FROM alpine:3
            RUN apk add --no-cache \(packages) && ln -s /harbor/cache /etc/apk/cache
            \(file("/usr/local/bin/harbor", harborCommand, mode: "755"))
            \(file("/usr/local/bin/harbor-debug", start, mode: "755"))
            \(file("/etc/zsh/zshrc.d/harbor.zsh", zshrc, mode: "644"))
            ENV ZSH_LOAD_SYSTEM_PLUGINS=1
            """
    }

    /// Builds the toolbox image unless it exists, in Harbor or on the host of a docker CLI context. Takes about 30 s
    /// the first time, which `building` is told about.
    public static func prepare(context: String? = nil, building: @Sendable () -> Void = {}) async throws {
        if let context {
            if cli(context, ["image", "inspect", image]).status == 0 { return }
            building()
            let build = cli(context, ["build", "-q", "-t", image, "-"], input: dockerfile)
            guard build.status == 0 else { throw Docker.Failure(description: build.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return
        }
        if (try? await VM.run("docker image inspect \(image) >/dev/null 2>&1 && echo ok", timeout: 15))?.contains("ok") == true { return }
        building()
        let out = try await VM.run("printf '%s\\n' \(shellQuote(dockerfile)) | HOME=/root docker build -q -t \(image) - 2>&1; echo exit=$?", timeout: 600)
        guard out.contains("exit=0") else { throw Docker.Failure(description: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        _ = try? await VM.run("docker image rm \(oldImages.joined(separator: " ")) >/dev/null 2>&1", timeout: 30)
    }

    /// The docker CLI call a terminal runs: the toolbox, attached to the container's PID and network namespaces, in
    /// Harbor or through a docker CLI context.
    public static func command(_ containerID: String, name: String, context: String? = nil) -> (executable: String, args: [String]) {
        let banner = "Debug shell beside \(name): its processes (ps aux), network and files (/proc/1/root, the current folder). "
            + "harbor install NAME adds a tool to every debug shell. The container is not changed."
        return (Daemon.dockerCLI, (context.map { ["--context", $0] } ?? ["-H", "unix://\(Harbor.socketPath)"]) + [
            "run", "--rm", "-it",
            "--pid", "container:\(containerID)", "--network", "container:\(containerID)",
            "--cap-add", "SYS_PTRACE", "--cap-add", "NET_ADMIN", "--cap-add", "NET_RAW",
            "-v", "\(volume):/harbor",
            "-e", "TERM=xterm-256color", "-e", "HARBOR_CONTAINER=\(name)", "-e", "HARBOR_BANNER=\(banner)",
            "--label", "dev.harbor.debug=\(containerID)",
            image, "harbor-debug",
        ])
    }

    /// The docker CLI through `context`: its exit status, and what it printed.
    public static func cli(_ context: String, _ args: [String], input: String? = nil) -> (status: Int32, out: String) {
        let p = Process(), out = Pipe(), into = Pipe()
        p.executableURL = URL(fileURLWithPath: Daemon.dockerCLI)
        p.arguments = ["--context", context] + args
        p.standardOutput = out
        p.standardError = out
        p.standardInput = input == nil ? FileHandle.nullDevice : into
        guard (try? p.run()) != nil else { return (-1, "can't run \(Daemon.dockerCLI)") }
        if let input {
            into.fileHandleForWriting.write(Data(input.utf8))
            try? into.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
