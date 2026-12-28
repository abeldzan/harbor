import AppKit
import HarborCore
import SwiftUI

/// The menu bar menu: the VM's state, every container by Compose project with its everyday actions, Kubernetes,
/// and the way back to the window. It keeps working with the window closed.
struct HarborMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(status)
        Divider()
        let groups = model.groups
        if model.containers.isEmpty {
            Text("No Containers")
        }
        ForEach(groups.running + groups.stopped) { g in
            if let project = g.project {
                Menu(project) {
                    ForEach(g.containers) { c in Menu(label(c)) { ContainerMenu(c: c, show: show) } }
                    Divider()
                    if g.containers.contains(where: { !$0.isRunning }) { Button("Start All") { model.startAll(g) } }
                    if g.anyRunning {
                        Button("Show Logs") { openWindow(id: "project-logs", value: project); NSApp.activate() }
                        Button("Stop All") { model.stopAll(g) }
                    }
                }
            } else if let c = g.containers.first {
                Menu(label(c)) { ContainerMenu(c: c, show: show) }
            }
        }
        Divider()
        Toggle("Kubernetes", isOn: .init(get: { model.kube != nil }, set: { model.setKubernetes($0) }))
            .disabled(model.busy.contains("kubernetes") || model.serviceProblem != nil)
        let kube = Kubernetes.contexts()
        if kube.names.count > 1 {
            Menu("Kubernetes Context") {
                ForEach(kube.names, id: \.self) { name in
                    Toggle(name, isOn: .init(get: { kube.current == name }, set: { _ in
                        model.act("kube-context") { try Kubernetes.useContext(name) }
                    }))
                }
            }
        }
        if model.serviceProblem != nil {
            Button("Start Linux VM") { model.startService() }
        } else {
            Button("Restart Linux VM…") { confirmRestart() }.disabled(model.busy.contains("service"))
        }
        Divider()
        if let update = model.update {
            Button(model.busy.contains("update") ? "Updating to Harbor \(update.version)…" : "Harbor \(update.version): \(model.updateStep)") { model.takeUpdate() }
                .disabled(!model.canUpdate)
        }
        Button("Open Harbor") { show(nil) }.keyboardShortcut("o")
        Button("Activity") { openWindow(id: "activity"); NSApp.activate() }
        SettingsLink { Text("Settings…") }.keyboardShortcut(",")
        Button("Quit Harbor") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    /// Return cancels: a stray keystroke must not stop every container.
    private func confirmRestart() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Restart the Linux VM?"
        alert.informativeText = "Running containers stop, and those with a restart policy start again. Builds in progress are canceled."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        let restart = alert.addButton(withTitle: "Restart")
        restart.keyEquivalent = ""
        restart.hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { model.restartVM() }
    }

    private var status: String {
        if model.busy.contains("service") { return "Linux VM Starting…" }
        if model.serviceProblem != nil { return "Linux VM Stopped" }
        let running = model.containers.filter(\.isRunning).count
        return "Running · \(running) container\(running == 1 ? "" : "s")"
    }

    private func label(_ c: ContainerView) -> String { "\(c.isRunning ? "●" : "○")  \(c.service ?? c.name)" }

    /// Brings the window forward, on a container's tab when given one.
    private func show(_ target: (ContainerView, DetailTab)?) {
        if let (c, tab) = target {
            model.section = .containers
            model.selectedID = c.id
            model.tab = tab
        }
        openWindow(id: "main")
        NSApp.activate()
    }
}

private struct ContainerMenu: View {
    @Environment(AppModel.self) private var model
    let c: ContainerView
    let show: ((ContainerView, DetailTab)?) -> Void

    var body: some View {
        if c.isRunning {
            if let url = c.webURL { Button("Open \(url.host() ?? c.domain)") { NSWorkspace.shared.open(url) } }
            Button("Logs") { show((c, .logs)) }
            Button("Terminal") { model.debugShell = false; show((c, .terminal)) }
            Button("Debug Shell") { model.debugShell = true; show((c, .terminal)) }
            Divider()
            Button("Copy Domain") { copy(c.domain) }
            let addresses = c.endpoints.flatMap(c.addresses)
            if !addresses.isEmpty {
                Menu("Copy Address") { ForEach(addresses, id: \.self) { a in Button(a) { copy(a) } } }
            }
            Divider()
            Button("Restart") { model.restart(c) }
            Button("Stop") { model.stop(c) }
        } else {
            Button("Start") { model.start(c) }
            Button("Show in Harbor") { show((c, .info)) }
        }
    }
}
