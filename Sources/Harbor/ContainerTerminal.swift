import HarborCore
import SwiftTerm
import SwiftUI

/// A container's Terminal tab: `docker exec -it` against Harbor's socket, under a local PTY.
struct ContainerTerminal: View {
    let containerID: String
    let name: String

    var body: some View {
        ProcessTerminal(title: name) { [containerID] in
            let shell = "if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi"
            return (Daemon.dockerCLI, ["-H", "unix://\(Harbor.socketPath)", "exec", "-it", "-e", "TERM=xterm-256color", containerID, "sh", "-c", shell])
        }
    }
}

/// The Debug Shell: a toolbox beside the container (`DebugShell`), built the first time.
struct DebugTerminal: View {
    let containerID: String
    let name: String

    var body: some View {
        ProcessTerminal(title: "\(name) (preparing debug tools the first time takes a few minutes)") { [containerID, name] in
            do {
                try await DebugShell.prepare()
            } catch {
                return ("/bin/echo", ["Could not prepare the debug tools: \(error)"])
            }
            return DebugShell.command(containerID, name: name)
        }
    }
}

/// A pod's Terminal tab: its first container, the same way.
struct PodTerminal: View {
    let pod: PodRow

    var body: some View {
        ProcessTerminal(title: pod.name) { [pod] in await Kubernetes.shellCommand(pod) }
    }
}

/// SwiftTerm running a command under a local PTY, in the app's terminal font and colors.
struct ProcessTerminal: NSViewRepresentable {
    @AppStorage(FontPrefs.Key.terminalFamily) private var fontFamily = FontPrefs.systemMono
    @AppStorage(FontPrefs.Key.terminalSize) private var fontSize = FontPrefs.defaultTerminalSize
    let title: String
    let command: @Sendable () async -> (executable: String, args: [String])?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: .zero)
        view.processDelegate = context.coordinator
        view.font = FontPrefs.font(fontFamily, fontSize)
        // System text colors, so the pane sits in the window instead of a black slab.
        view.nativeBackgroundColor = .textBackgroundColor
        view.nativeForegroundColor = .labelColor
        view.caretColor = .controlAccentColor
        start(view, context.coordinator)
        return view
    }

    private func start(_ view: LocalProcessTerminalView, _ coordinator: Coordinator) {
        coordinator.ended = false
        view.feed(text: "\u{1B}[2mConnecting to \(title)…\u{1B}[0m\r\n")
        Task { @MainActor [command, weak view, weak coordinator] in
            guard let (exe, args) = await command() else {
                coordinator?.ended = true
                view?.feed(text: "It is not running.\r\n")
                return
            }
            view?.startProcess(executable: exe, args: args)
        }
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {
        let font = FontPrefs.font(fontFamily, fontSize)
        if view.font != font { view.font = font }
        let hide = !context.environment.isOpenPage
        guard view.isHidden != hide else { return }
        view.isHidden = hide  // it also gives up the keyboard
        // Coming back to one that ended starts another.
        if !hide, context.coordinator.ended { start(view, context.coordinator) }
    }

    static func dismantleNSView(_ view: LocalProcessTerminalView, coordinator: Coordinator) { view.terminate() }

    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        var ended = false
        func processTerminated(source: TerminalView, exitCode: Int32?) {
            ended = true
            source.feed(text: "\r\n[process exited]\r\n")
        }
        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) { NSWorkspace.shared.open(url) }
        }
    }
}
