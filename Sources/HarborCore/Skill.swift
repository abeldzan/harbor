import CryptoKit
import Foundation

/// The guide for AI agents: how to use Harbor's MCP tools well. `hb mcp` serves it as a skill, and as the tool `guide`
/// for clients that don't take skills from servers.
public enum Skill {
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
        description: Harbor runs Docker, Kubernetes, Linux machines and desktops on this Mac, and its MCP tools control them. Use when a task needs a Linux machine or a sandbox for untrusted code, a container's logs, shell or address, the URL of a container or Kubernetes service, a *.harbor.local name, the Mac's servers from inside a container, a Linux or Windows desktop's screen, or a folder of the Mac shared with a desktop.
        ---

        # Harbor

        Harbor runs one Linux VM on this Mac with the real Docker Engine (and k3s when Kubernetes is on), plus Linux
        machines and desktops. Its MCP tools are how you work with all of it. Building images, `docker compose` and
        Kubernetes resources stay with `docker` and `kubectl`, which work as usual against it. Pass
        `--context harbor` to `kubectl` every time: the current context may be another cluster of the user's.

        ## Which tool

        | To | Tool |
        |---|---|
        | See what there is, and get names | `list` (`all: true`: Kubernetes' own pods too) |
        | Find where something answers | `urls` |
        | Read what it printed | `logs` (`lines`: how many) |
        | Run a command in it | `run` |
        | Turn it on or off | `start`, `stop`, `restart` |
        | Make a Linux machine or a sandbox | `create_machine` |
        | Undo a risky step in a machine | `snapshot` before it, `rollback` after; `snapshots` lists them |
        | Give a desktop files of the Mac | `share_folder`; `shared_folders` lists them, `unshare_folder` ends it |
        | See a desktop's screen | `desktop_screenshot` |
        | Use its mouse | `desktop_click`, `desktop_move`, `desktop_drag`, `desktop_scroll` |
        | Use its keyboard | `desktop_type`, `desktop_key` |
        | Remove a machine, desktop or container for good | `delete` |

        No tool makes or renames a desktop: ask the user to, in Harbor.

        ## Using them well

        - Start with `list`: every `name` comes from it. It's a machine, a desktop, a container (or the start of its ID),
          or a pod as `namespace/name`. Don't guess names.
        - `run` takes one `sh -c` command and answers with its output and exit status. Nothing carries over to the next
          `run`, so put `cd` and variables in the same command. It has no input: pass flags such as `-y` so nothing asks.
        - `run` stops waiting after 120 seconds: set `timeout_seconds` (at most 3600) for builds and installs. What it
          started may go on inside after that.
        - Start a server in the background with its output in a file, or `run` waits for it to end:
          `nohup npm start >/tmp/app.log 2>&1 &`. Then `run` `cat /tmp/app.log`; `logs` doesn't have it.
        - `run` starts a stopped machine or desktop by itself; a stopped container needs `start`.
        - Calls are answered one at a time, and long output keeps only its end: filter it in the command.
        - When a tool fails, read its text, which says what to do, rather than calling it again as it was.
        - `delete` doesn't ask, and a disk doesn't come back. Delete only what you made, or what the user named.

        ## Machines

        A machine is a Linux distribution kept as a long-running container: ubuntu (the default), debian, fedora,
        alpine, rocky, opensuse or arch. It has the user's account with sudo and no password; commands run as that
        user, from their home. The Mac's `/Users` and `/Volumes` are at the same paths, so a project on the Mac is at
        its own path inside, and changing a file there changes it on the Mac. systemd runs it: `sudo systemctl enable
        --now NAME` starts a service, now and with the machine. alpine, a sandbox without files, and machines from
        before Harbor had systemd don't have it: start services by hand there. `intel: true` runs x86-64 through
        translation, slower.

        Run code in a machine rather than on the Mac when it needs Linux, or shouldn't touch the Mac.

        ## Sandboxes

        For code you don't trust, `create_machine` keeps the machine apart from the Mac:

        - `files: false`: no `/Users` or `/Volumes` in it, and the Mac's private servers don't answer it.
        - `network: false`: once set up, no network at all. It reaches nothing and nothing reaches it, so install what the
          work needs first, in a machine with a network.
        - `temporary: true`: deleted when it stops, by `stop` too.

        `snapshot` before each risky step; `rollback` undoes everything since by making the machine again as it
        was, even after a temporary one is gone. What runs in it stops. A snapshot holds the machine's own folders,
        never `/Users` or `/Volumes`: those are the Mac's and don't roll back. Deleting a machine deletes its
        snapshots.

        ## Addresses and ports

        `urls` lists what answers now, a line a port: `http://` and `https://` addresses for the port that serves web
        pages, `host:port` for the others, `any` for what declares no port. Take addresses from it rather than guessing
        them. A server that just started can take up to a minute to be listed as a web page; its `host:port` answers
        meanwhile. For `https://`, programs that don't trust Harbor's certificate need
        `curl --cacert ~/.harbor/tls/harbor-ca.crt`, or use `http://`.
        A service that refuses connections may have a Kubernetes NetworkPolicy that keeps the Mac out.

        From the Mac:

        - Every container is `NAME.harbor.local`, and a compose service `SERVICE.PROJECT.harbor.local`, with every
          port open, published or not: `http://web.myapp.harbor.local:3000`.
        - Published ports (`-p 8080:80`) also answer on `localhost:8080`.
        - Kubernetes services are `NAME.NAMESPACE.svc.harbor.local`, and pods' and services' IPs are reachable.
        - A machine or desktop is `NAME.harbor.local`.
        - Containers' and services' names and ports work the same inside a desktop, but not in one the user put on
          their home network (Settings → On your home network), and often not in one from the user's own ISO.

        From inside a container, machine or Linux desktop:

        - `localhost` is that container itself, never the Mac.
        - The Mac is `host.harbor.local`, also `host.docker.internal`. `host.harbor.local:PORT` reaches the Mac's
          server on that port, including one that listens only on `127.0.0.1` or `::1`, as dev servers do.
        - The exceptions: Harbor's own servers (the Docker API) never answer; a sandbox without files, or any machine
          once the user turns off Settings → General → Machines reach this Mac's private servers, reaches only Mac
          servers that listen on every address; one without a network reaches nothing.
        - A desktop on the user's home network has neither `host.harbor.local` nor containers' names.
        - Compose service names resolve between the services of one project, as with Docker.
        - In a Windows desktop `host.harbor.local` (its gateway, `10.88.N.1`) reaches only servers that listen on every
          address, and one made with an older Harbor knows only the address. One made from the user's own ISO knows only
          the address too, `10.88.N.1`, and only servers that listen on every address answer there.

        ## The Mac's files

        | In | A folder of the Mac is at |
        |---|---|
        | A machine | its own path, `/Users/...` or `/Volumes/...`, unless made with `files: false` |
        | A Linux desktop | `/media/USER/Mac/FOLDER`, once shared; the file manager shows it in the drive Mac |
        | One from the user's ISO | `/mnt/FOLDER`, or a place the user chose, once shared and once the user has run the command that Settings shows |
        | A Windows desktop | `Z:\FOLDER`, once shared; File Explorer shows it in This PC, in the drive Mac (Z:) |
        | A container | where its `-v` or compose `volumes` put it |

        A desktop has none of the Mac's files until `share_folder` gives it a folder, by its whole path on the Mac. It
        has it at once, also while it runs. USER is the desktop's user, and FOLDER the folder's own name, changed when
        two share one (`Code 2`), so take the exact place from what `share_folder` answers, or later from
        `shared_folders`: each line is the desktop, the folder on the Mac, and where the desktop has it.

        - In a Linux desktop, use that place in `run`, in quotes as it can have spaces: `ls "/media/ada/Mac/My Code"`.
        - In a Windows desktop, open it by keyboard: `desktop_key` `super+r`, `desktop_type` `Z:\My Code`, `desktop_key`
          `enter`.
        - To hand files over, put them in the folder on the Mac and open them there in the desktop, or the other way
          round.

        It's the Mac's own folder and not a copy: what the desktop changes or deletes in it is changed on the Mac. Share
        the smallest folder that does, only when the task needs it, and `unshare_folder` it when done. Don't remove
        folders you didn't share.

        ## Desktops

        A desktop is a VM with a screen: Ubuntu or Fedora (GNOME), CachyOS (KDE), Omarchy (Hyprland), or Windows 11.
        Start it with `start` first. In a Linux desktop, `run` executes commands as its user, which is faster and surer than
        clicking: use the screen for what only the screen shows. Windows takes no commands, only the screen. So does a system
        the user installed from an ISO (`"desktop": "iso"` in `list`), unless it has an SSH server.

        Work the screen as a person does, in a loop:

        1. **Look**: `desktop_screenshot`, once at the start. Places are pixels of that picture, at most 1024×768.
           For text too small to read, `region: [x, y, width, height]` shows that part up close; places stay
           those of the whole picture. A picture takes a fraction of a second, but your client may hold it until
           commands sent in the same message end: ask for it by itself, or run a slow command in the background.
        2. **Act** once: click, type or press keys where the picture shows the target.
        3. **Look at what it answers**: each action returns a picture of the screen once it stops changing, or says
           it didn't change, as after a move: the pointer isn't in pictures. Act on that picture; windows open, focus moves and
           dialogs appear. `screenshot: false` skips it, for a step you follow right away without looking, such as
           typing into a field you just clicked. An app opening or a page loading can take seconds more:
           `desktop_screenshot` with `wait: 10` answers as soon as the screen has changed and settled, rather than
           sleeping a fixed time.

        Keys go to whatever has the focus, so look before pressing them: `alt+f4` with no window focused opens
        Windows' shut-down dialog. Keys joined by `+` are pressed together (`ctrl+shift+t`), and a space separates
        keys pressed in turn (`ctrl+a delete`). Names: ctrl, shift, alt, super (the Windows key), enter, tab, esc,
        backspace, delete, space, up, down, left, right, home, end, pageup, pagedown, f1–f12, and single characters.
        `desktop_type` types what a US keyboard can (no `é`), about 30 characters a second; a click can hold keys
        (`keys: "shift"`) for range and multiple selection. The pointer isn't in the picture.

        The person may be watching: Harbor shows your pointer gliding to each place before you act, and marks each
        click. Give each action an `intent`, a few words on what the step is
        for, as "Opening Settings" or "Searching for the invoice": it's shown under your pointer.
        """#
}
