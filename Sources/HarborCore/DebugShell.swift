import Foundation

/// A shell with real tools beside any running container, even one with no shell of its own (distroless, scratch).
/// A toolbox container shares the container's processes and network, and shows its files at their own paths, with
/// its environment and folder: a copy of its mounts, with the tools' /nix laid over them. Nothing is added to the
/// container. The tools are Nix packages on a volume: what `harbor install` adds stays, for every container.
public enum DebugShell {
    public static let image = "harbor-debug:2"
    static let oldImages = ["harbor-debug:1"]
    /// What all debug shells share: /harbor/tools (what harbor install added), /harbor/history.
    static let volume = "harbor-debug"
    /// The toolbox's /nix, filled from the image the first time: a new image comes with a new one.
    static var nixVolume: String { "harbor-debug-nix-" + image.split(separator: ":").last! }

    /// Installed when the image is built.
    static let packages = """
        zsh zsh-syntax-highlighting zsh-autosuggestions zsh-completions curl wget vim nano htop strace lsof tcpdump dig \
        iproute2 iputils procps psmisc jq less file nettools gnused gawk which findutils nix-index
        """

    /// Shows the container's files at their own paths to the command it runs. Needs the toolbox privileged.
    static let enter = #"""
        // harbor-enter EXTRA... -- COMMAND...: COMMAND sees the container's own files at their paths (a copy of its
        // mounts, so nothing done here reaches the container), with the toolbox's EXTRA paths over them.
        // Exits 111 when it can't (not privileged): the caller falls back to the files at /proc/1/root.
        #define _GNU_SOURCE
        #include <dirent.h>
        #include <errno.h>
        #include <fcntl.h>
        #include <linux/mount.h>
        #include <sched.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <sys/mount.h>
        #include <sys/stat.h>
        #include <sys/syscall.h>
        #include <unistd.h>
        #define FAIL(what) do { fprintf(stderr, "harbor-enter: %s: %s\n", what, strerror(errno)); return 111; } while (0)
        static int clone_tree(int dir, const char *path) { return syscall(SYS_open_tree, dir, path, OPEN_TREE_CLONE | AT_RECURSIVE); }
        static int move_tree(int from, int dir, const char *path) { return syscall(SYS_move_mount, from, "", dir, path, MOVE_MOUNT_F_EMPTY_PATH); }
        int main(int argc, char **argv) {
            int sep = 1;
            while (sep < argc && strcmp(argv[sep], "--")) sep++;
            if (sep + 1 >= argc) { fprintf(stderr, "harbor-enter EXTRA... -- COMMAND...\n"); return 111; }
            // The new root, made in the toolbox: a tmpfs with a stand-in for each of the container's top folders.
            mkdir("/.harbor-root", 0755);
            if (mount("harbor", "/.harbor-root", "tmpfs", 0, "mode=755")) FAIL("tmpfs");
            DIR *top = opendir("/proc/1/root");
            if (!top) FAIL("/proc/1/root");
            static char names[512][256];
            int n = 0;
            for (struct dirent *e; (e = readdir(top)) && n < 512;) {
                if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
                int extra = 0;
                for (int k = 1; k < sep; k++) extra |= argv[k][0] == '/' && !strcmp(argv[k] + 1, e->d_name);
                if (extra) continue;
                char from[512], to[512];
                snprintf(from, sizeof from, "/proc/1/root/%s", e->d_name);
                snprintf(to, sizeof to, "/.harbor-root/%s", e->d_name);
                struct stat st;
                if (lstat(from, &st)) continue;
                if (S_ISLNK(st.st_mode)) {
                    char target[4096];
                    ssize_t k = readlink(from, target, sizeof target - 1);
                    if (k > 0) { target[k] = 0; symlink(target, to); }
                    continue;
                }
                if (S_ISDIR(st.st_mode)) mkdir(to, 0755); else close(open(to, O_CREAT | O_WRONLY, 0644));
                strcpy(names[n++], e->d_name);
            }
            closedir(top);
            // The toolbox's own paths, cloned while they can still be reached.
            int extras[64], count = sep - 1 < 64 ? sep - 1 : 64;
            for (int k = 0; k < count; k++) {
                const char *p = argv[k + 1];
                if (!strchr(p + 1, '/')) { char to[512]; snprintf(to, sizeof to, "/.harbor-root%s", p); mkdir(to, 0755); }
                extras[k] = clone_tree(AT_FDCWD, p);
            }
            int root = clone_tree(AT_FDCWD, "/.harbor-root");
            if (root < 0) FAIL("open_tree");
            // Into a copy of the container's mounts.
            int ns = open("/proc/1/ns/mnt", O_RDONLY);
            if (ns < 0 || setns(ns, CLONE_NEWNS)) FAIL("setns");
            if (unshare(CLONE_NEWNS)) FAIL("unshare");
            if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL)) FAIL("private");
            int old = open("/", O_PATH | O_DIRECTORY);
            // Mounts move only into a tree that is attached: the new root goes over the old one first.
            if (old < 0 || move_tree(root, AT_FDCWD, "/")) FAIL("attach");
            for (int k = 0; k < n; k++) {
                int sub = clone_tree(old, names[k]);
                if (sub < 0 || move_tree(sub, root, names[k])) fprintf(stderr, "harbor-enter: /%s: %s\n", names[k], strerror(errno));
            }
            for (int k = 0; k < count; k++)
                if (extras[k] < 0 || move_tree(extras[k], root, argv[k + 1] + 1)) fprintf(stderr, "harbor-enter: %s: %s\n", argv[k + 1], strerror(errno));
            if (fchdir(root) || chroot(".") || chdir("/")) FAIL("chroot");
            setenv("HARBOR_PATHS", "1", 1);
            execv(argv[sep + 1], argv + sep + 1);
            FAIL(argv[sep + 1]);
        }
        """#

    static let nixConf = #"""
        experimental-features = nix-command flakes
        build-users-group =
        sandbox = false
        """#

    /// `harbor install | remove | list`, and what builds the toolbox.
    static let harborCommand = #"""
        #!/nix/var/nix/profiles/default/bin/bash
        # Tools that stay in every debug shell: Nix packages, in a profile on the toolbox's /nix volume. What harbor
        # install adds is listed in /harbor/tools too, to come back if that volume is made again (a new toolbox).
        # Nix keeps its own files under /nix/harbor, never in the container's home or /tmp.
        export HOME=/nix/harbor/home NIX_CONF_DIR=/nix/harbor/etc TMPDIR=/harbor/tmp
        export NIX_SSL_CERT_FILE=/nix/var/nix/profiles/default/etc/ssl/certs/ca-bundle.crt
        unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME NIX_PATH
        export PATH=/nix/var/nix/profiles/harbor/bin:/nix/var/nix/profiles/default/bin
        profile=/nix/var/nix/profiles/harbor list=/harbor/tools
        mkdir -p "$TMPDIR"
        # The package with the command $1, else the package named $1. Of those that have it: not one of the all-in-ones
        # (busybox and the like), then the shortest name.
        package() {
            local p
            p=$(nix-locate --db /nix/harbor/index --minimal --whole-name --at-root "/bin/$1" 2>/dev/null | sed 's/\.out$//' \
                | awk '{ print ($0 ~ /^(busybox|toybox|u-root|ubase|uutils|sbase|freebsd|unixtools)/), length, $0 }' \
                | sort -n -k1,1 -k2,2 | head -n 1 | cut -d' ' -f3-)
            [ -n "$p" ] || { nix eval --raw "nixpkgs#$1.name" >/dev/null 2>&1 && p=$1; }
            echo "$p"
        }
        case $1 in
        install)
            shift
            [ $# -gt 0 ] || { echo "harbor install NAME..." >&2; exit 2; }
            for n; do
                p=$(package "$n")
                [ -n "$p" ] || { echo "harbor: no package has $n" >&2; exit 1; }
                echo "Installing $p…" >&2
                if ! nix profile install --profile "$profile" "nixpkgs#$p" >"$TMPDIR/install.log" 2>&1; then
                    grep -q 'already' "$TMPDIR/install.log" || { grep -v '^copying path' "$TMPDIR/install.log" >&2; exit 1; }
                fi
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
                nix profile remove --profile "$profile" "$p" >/dev/null 2>&1
                echo "$n: removed $p"
            done ;;
        list) cat "$list" 2>/dev/null ;;
        package) package "$2" ;;
        # What harbor install added before, into a new toolbox volume.
        restore) [ -s "$list" ] && nix profile install --profile "$profile" $(sed 's/^/nixpkgs#/' "$list") 2>/dev/null; true ;;
        # Building the toolbox: nixpkgs pinned (so installs match what's here), the base tools, the index of commands.
        setup)
            shift
            nix registry pin nixpkgs >/dev/null 2>&1 &&
            nix profile install --profile "$profile" $(printf 'nixpkgs#%s ' "$@") ;;
        setup-index)
            curl -fsSL -o /nix/harbor/index/files \
                "https://github.com/nix-community/nix-index-database/releases/latest/download/index-$(uname -m)-linux" ;;
        *)
            echo "harbor install NAME...   add a command, or a package, to every debug shell"
            echo "harbor remove NAME...    take it out again"
            echo "harbor list              what has been added"
            [ "$1" = help ] || [ $# -eq 0 ] ;;
        esac
        """#

    /// What a debug shell starts with: in the container's files if it can, else beside them at /proc/1/root.
    static let start = #"""
        #!/nix/var/nix/profiles/default/bin/bash
        mkdir -p /harbor/tmp
        touch /harbor/tools
        [ -e /nix/harbor/restored ] || { /nix/harbor/bin/harbor restore; touch /nix/harbor/restored; }
        printf '\033[2m%s\033[0m\n' "$HARBOR_BANNER"
        export ZDOTDIR=/nix/harbor/zsh
        zsh=/nix/var/nix/profiles/harbor/bin/zsh
        /nix/harbor/bin/harbor-enter /nix /harbor /dev/pts -- "$zsh"
        status=$?
        [ $status = 111 ] || exit $status
        # Not privileged: the container's files are at /proc/1/root instead.
        echo "(Here its files are at /proc/1/root: the debug shell can't copy its mounts.)"
        cd /proc/1/root 2>/dev/null
        exec "$zsh"
        """#

    /// zsh, with highlighting, suggestions and completions, offering what isn't here.
    static let zshrc = #"""
        tools=/nix/var/nix/profiles/harbor
        if [[ -n $HARBOR_PATHS ]]; then
            # In the container's files, with its environment and folder, as its own processes have them.
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
            for kv in ${(0)"$(</proc/1/environ)"}; do
                # shortcut: a process that rewrites its title over its environment (nginx) leaves none to read here.
                [[ $kv =~ '^[A-Za-z_][A-Za-z0-9_]*=' && $kv != (TERM|ZDOTDIR|HARBOR_*|SHLVL|_)=* ]] && export "$kv"
            done 2>/dev/null
            cd "$(readlink /proc/1/cwd)" 2>/dev/null || cd /
        fi
        # The container's commands first; the debug tools after them.
        path+=(/nix/harbor/bin $tools/bin /nix/var/nix/profiles/default/bin)
        typeset -U path
        export NIX_SSL_CERT_FILE=/nix/var/nix/profiles/default/etc/ssl/certs/ca-bundle.crt
        HISTFILE=/harbor/history HISTSIZE=10000 SAVEHIST=10000
        setopt inc_append_history hist_ignore_dups interactive_comments
        fpath+=($tools/share/zsh/site-functions)
        autoload -Uz compinit && compinit -u -d /harbor/zcompdump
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
        source $tools/share/zsh-autosuggestions/zsh-autosuggestions.zsh
        source $tools/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh
        """#

    /// Files go in as base64, so the Dockerfile builds with BuildKit or the legacy builder another host may have.
    static var dockerfile: String {
        func file(_ path: String, _ text: String, mode: String) -> String {
            "RUN echo \(Data((text + "\n").utf8).base64EncodedString()) | base64 -d > \(path) && chmod \(mode) \(path)"
        }
        return """
            FROM alpine:3 AS enter
            RUN apk add --no-cache tcc tcc-libs-static musl-dev linux-headers
            \(file("/enter.c", enter, mode: "644"))
            RUN tcc -O2 -static -o /enter /enter.c
            FROM nixos/nix:latest
            RUN mkdir -p /nix/harbor/bin /nix/harbor/etc /nix/harbor/zsh /nix/harbor/index /nix/harbor/home /harbor/tmp
            COPY --from=enter /enter /nix/harbor/bin/harbor-enter
            \(file("/nix/harbor/etc/nix.conf", nixConf, mode: "644"))
            \(file("/nix/harbor/bin/harbor", harborCommand, mode: "755"))
            RUN /nix/harbor/bin/harbor setup-index
            RUN /nix/harbor/bin/harbor setup \(packages)
            \(file("/nix/harbor/bin/harbor-debug", start, mode: "755"))
            \(file("/nix/harbor/zsh/.zshrc", zshrc, mode: "644"))
            """
    }

    /// Builds the toolbox and fills its /nix volume unless they exist, in Harbor or on the host of a docker CLI
    /// context. Takes a few minutes the first time, which `building` is told about.
    public static func prepare(context: String? = nil, building: @Sendable () -> Void = {}) async throws {
        if let context {
            if cli(context, ["image", "inspect", image]).status == 0, cli(context, ["volume", "inspect", nixVolume]).status == 0 { return }
            building()
            if cli(context, ["image", "inspect", image]).status != 0 {
                let build = cli(context, ["build", "-q", "-t", image, "-"], input: dockerfile)
                guard build.status == 0 else { throw Docker.Failure(description: build.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            let fill = cli(context, ["run", "--rm", "-v", "\(nixVolume):/nix", image, "true"])
            guard fill.status == 0 else { throw Docker.Failure(description: fill.out.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return
        }
        let ready = "docker image inspect \(image) >/dev/null 2>&1 && docker volume inspect \(nixVolume) >/dev/null 2>&1 && echo ok"
        if (try? await VM.run(ready, timeout: 15))?.contains("ok") == true { return }
        building()
        let out = try await VM.run("""
            docker image inspect \(image) >/dev/null 2>&1 || printf '%s\\n' \(shellQuote(dockerfile)) | HOME=/root docker build -q -t \(image) - 2>&1 &&
            docker run --rm -v \(nixVolume):/nix \(image) true 2>&1; echo exit=$?
            """, timeout: 1800)
        guard out.contains("exit=0") else { throw Docker.Failure(description: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        _ = try? await VM.run("docker image rm \(oldImages.joined(separator: " ")) >/dev/null 2>&1", timeout: 30)
    }

    /// The docker CLI call a terminal runs: the toolbox, attached to the container's PID and network namespaces, in
    /// Harbor or through a docker CLI context.
    public static func command(_ containerID: String, name: String, context: String? = nil) -> (executable: String, args: [String]) {
        let banner = "Debug shell beside \(name): its processes (ps aux), network and files, at their own paths. "
            + "harbor install NAME adds a tool to every debug shell; nothing is added to the container."
        return (Daemon.dockerCLI, (context.map { ["--context", $0] } ?? ["-H", "unix://\(Harbor.socketPath)"]) + [
            "run", "--rm", "-it",
            "--pid", "container:\(containerID)", "--network", "container:\(containerID)",
            // Privileged, to copy the container's mounts (harbor-enter): it can then see all of the VM, as root.
            "--privileged", "-v", "\(nixVolume):/nix", "-v", "\(volume):/harbor",
            "-e", "TERM=xterm-256color", "-e", "HARBOR_CONTAINER=\(name)", "-e", "HARBOR_BANNER=\(banner)",
            "--label", "dev.harbor.debug=\(containerID)",
            image, "/nix/harbor/bin/harbor-debug",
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
