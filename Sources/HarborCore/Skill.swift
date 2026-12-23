import CryptoKit
import Foundation

/// The guide for AI agents: how to use Harbor through hb and its MCP tools. One text, three ways out: `hb skill`
/// prints it, `hb skill install` makes it a Claude Code skill, and the MCP tool `guide` returns it.
public enum Skill {
    /// Where Claude Code finds it.
    public static var claudeCode: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills/harbor/SKILL.md")
    }

    /// Its address for MCP's Skills extension: skill://NAME/SKILL.md.
    static let uri = "skill://harbor/SKILL.md"

    /// The fields between its first two --- lines.
    static var frontmatter: [String: String] {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n").dropFirst().prefix { $0 != "---" } {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return fields
    }

    /// Its entry in skills/list: the client checks the file against its digest and size.
    static var entry: [String: Any] {
        let bytes = Data(text.utf8)
        let digest = "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return ["uri": uri, "frontmatter": frontmatter, "resources": [["uri": uri, "digest": digest, "size": bytes.count]]]
    }

    public static let text = #"""
        ---
        name: harbor
        description: Harbor runs Docker, Kubernetes, Linux machines and desktops on this Mac, through the hb command or Harbor's MCP tools. Use when a task needs a Linux machine or a sandbox for untrusted code, a container's logs, shell or address, a *.harbor.local name, the Mac's servers from inside a container, or a Linux or Windows desktop's screen.
        ---

        # Harbor

        Harbor runs one Linux VM on this Mac with the real Docker Engine (and k3s when Kubernetes is on), plus Linux
        machines and desktops. `docker`, `docker compose` and `kubectl` work as usual against it. `hb` does Harbor's own
        things, and Harbor's MCP tools are the same commands.

        ## Two ways in

        Each MCP tool is an hb command run for you, so the output and errors match. Use the tools when they're
        connected, else hb in a shell.

        | MCP tool | hb command |
        |---|---|
        | list | `hb ls --json` (`-a`: Kubernetes' own pods too) |
        | run | `hb run NAME sh -c 'COMMAND'`, or `hb MACHINE COMMAND` |
        | logs | `hb logs NAME -n 200` |
        | start, stop, restart | `hb start NAME`, `hb stop NAME`, `hb restart NAME` |
        | delete | `hb rm -f NAME` |
        | create_machine | `hb new NAME [DISTRO] [--intel] [--temp] [--no-files] [--offline]` |
        | snapshot, rollback, snapshots | `hb snapshot NAME [S]`, `hb rollback NAME [S]`, `hb snapshots [NAME]` |
        | desktop_screenshot | `hb screen DESKTOP shot FILE.png` |
        | desktop_click, _move, _drag, _scroll | `hb screen DESKTOP click X Y [right\|middle] [double] [KEYS]`, `move X Y`, `drag X Y X2 Y2`, `scroll X Y up\|down\|left\|right [N]` |
        | desktop_type, desktop_key | `hb screen DESKTOP type TEXT`, `hb screen DESKTOP key KEYS...` |

        From a shell, take the forms that end: `hb logs` without `-n` follows forever, and `hb shell` is interactive,
        so use `hb run` or `hb MACHINE COMMAND` instead. `hb rm` asks first for a machine unless given `-f`.

        NAME is a name from `list`: a machine, a container (or the start of its ID), or a pod as `namespace/name`.

        ## Machines

        A machine is a Linux distribution kept as a long-running container: ubuntu (the default), debian, fedora,
        alpine, rocky, opensuse or arch. It has the user's account with sudo and no password; commands run as that
        user, from their home. The Mac's `/Users` and `/Volumes` are at the same paths, so a project on the Mac is at
        its own path inside, and changing a file there changes it on the Mac. It has no systemd: start services by
        hand. `--intel` runs x86-64 through translation, slower.

        Run code in a machine rather than on the Mac when it needs Linux, or shouldn't touch the Mac.

        ## Sandboxes

        For code you don't trust, keep the machine apart from the Mac:

        - `--no-files`: no `/Users` or `/Volumes` in it, and the Mac's private servers don't answer it.
        - `--offline`: once set up, no network at all. It reaches nothing and nothing reaches it, so install what the
          work needs first, in a machine with a network.
        - `--temp`: deleted when it stops.

        Take a snapshot before each risky step; `rollback` undoes everything since by making the machine again as it
        was, even after a temporary one is gone. What runs in it stops. A snapshot holds the machine's own folders,
        never `/Users` or `/Volumes`: those are the Mac's and don't roll back. Deleting a machine deletes its
        snapshots.

        ## Addresses and ports

        From the Mac:

        - Every container is `NAME.harbor.local`, and a compose service `SERVICE.PROJECT.harbor.local`, with every
          port open, published or not: `http://web.myapp.harbor.local:3000`.
        - Published ports (`-p 8080:80`) also answer on `localhost:8080`.
        - Kubernetes services are `NAME.NAMESPACE.svc.harbor.local`, and pods' and services' IPs are reachable.
        - A machine or desktop is `NAME.harbor.local`.
        - Containers' and services' names and ports work the same inside a desktop.

        From inside a container, machine or Linux desktop:

        - `localhost` is that container itself, never the Mac.
        - The Mac is `host.harbor.local`, also `host.docker.internal`. `host.harbor.local:PORT` reaches the Mac's
          server on that port, including one that listens only on `127.0.0.1` or `::1`, as dev servers do.
        - The exceptions: Harbor's own servers (the Docker API) never answer; a `--no-files` sandbox, or any machine
          once the user turns off Settings → General → Machines reach this Mac's private servers, reaches only Mac
          servers that listen on every address; an `--offline` sandbox reaches nothing.
        - Compose service names resolve between the services of one project, as with Docker.
        - In a Windows desktop `host.harbor.local` (its gateway, `10.88.N.1`) reaches only servers that listen on every
          address, and one made with an older Harbor knows only the address.

        ## Desktops

        A desktop is a VM with a screen: Ubuntu or Fedora (GNOME), CachyOS (KDE), Omarchy (Hyprland), or Windows 11.
        Start it with `start` first. In a Linux desktop, `run` executes commands as its user, which is faster and surer
        than clicking: use the screen for what only the screen shows. Windows takes no commands, only the screen.

        Work the screen as a person does, in a loop:

        1. **Look**: `desktop_screenshot`, once at the start. Places are pixels of that picture, at most 1024×768.
           For text too small to read, `region: [x, y, width, height]` shows that part up close (`hb screen DESKTOP
           shot FILE.png X Y W H`); places stay those of the whole picture.
        2. **Act** once: click, type or press keys where the picture shows the target.
        3. **Look at what it answers**: each action returns a picture of the screen once it stops changing, or says
           it didn't change, as after a move: the pointer isn't in pictures (from a
           shell: `hb screen DESKTOP --shot FILE.png ACTION`). Act on that picture; windows open, focus moves and
           dialogs appear. `screenshot: false` skips it, for a step you follow right away without looking, such as
           typing into a field you just clicked. An app opening or a page loading can take seconds more:
           `desktop_screenshot` with `wait: 10` answers as soon as the screen has changed and settled, rather than
           sleeping a fixed time (`hb screen DESKTOP --wait 10 shot FILE.png`).

        Keys go to whatever has the focus, so look before pressing them: `alt+f4` with no window focused opens
        Windows' shut-down dialog. Keys joined by `+` are pressed together (`ctrl+shift+t`), and a space separates
        keys pressed in turn (`ctrl+a delete`). Names: ctrl, shift, alt, super (the Windows key), enter, tab, esc,
        backspace, delete, space, up, down, left, right, home, end, pageup, pagedown, f1–f12, and single characters.
        `type` types what a US keyboard can (no `é`), about 30 characters a second; a click can hold keys
        (`keys: "shift"`) for range and multiple selection. The pointer isn't in the picture.

        The person may be watching: Harbor shows your pointer gliding to each place before you act, and marks each
        click. Give each action an `intent` (`hb screen DESKTOP --intent WORDS ...`), a few words on what the step is
        for, as "Opening Settings" or "Searching for the invoice": it's shown under your pointer.
        """#
}
