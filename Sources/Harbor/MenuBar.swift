import AppKit
import HarborCore
import SwiftUI

/// The menu bar menu: what each tab has, with its everyday actions, and the way back to the window. It keeps working
/// with the window closed.
struct HarborMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let problem {
            Text(problem)
            if !model.busy.contains("service") { Button(model.vmHangs ? "Restart Linux VM…" : "Start Linux VM") { model.startService() } }
            Divider()
        }
        ForEach(model.features.shown) { f in
            Section(f.title) {
                switch f {
                case .machines: machines
                case .docker: containers
                case .kubernetes: kubernetes
                }
            }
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

    @ViewBuilder private var machines: some View {
        let linux = model.vmUp ? model.machines : []
        if linux.isEmpty, model.desktops.isEmpty { Text("No Machines") }
        ForEach(linux) { m in
            Menu(label(m.name, m.isRunning)) {
                if m.isRunning {
                    Button("Terminal") { show((m, .terminal)) }
                    Button("Copy Domain") { copy(m.domain) }
                    Divider()
                    Button("Restart") { model.restart(m) }
                    Button("Stop") { model.stop(m) }
                } else {
                    Button("Start") { model.start(m) }
                }
            }
            .disabled(model.busy.contains(m.id))
        }
        ForEach(model.desktops) { d in
            let state = model.desktopState(d)
            Menu(label(d.name, state.isOn)) {
                if state == .running {
                    Button("Open in Window") { openWindow(id: "desktop", value: d.name); NSApp.activate() }
                    Button("Copy Domain") { copy(d.domain) }
                    Divider()
                    Button("Restart") { model.restart(d) }
                    Button("Shut Down") { model.stop(d) }
                } else if state == .stopped {
                    Button("Start") { model.start(d) }
                }
                Button("Show in Harbor") {
                    model.section = .machines
                    model.selections[.machines] = ["desktop:\(d.name)"]
                    show(nil)
                }
            }
            .disabled(model.isBusy(d))
        }
    }

    @ViewBuilder private var containers: some View {
        let groups = model.groups
        if !model.vmUp || groups.running.isEmpty && groups.stopped.isEmpty {
            Text("No Containers")
        } else {
            ForEach(groups.running + groups.stopped) { g in
                if let project = g.project {
                    Menu(project) {
                        ForEach(g.containers) { c in Menu(label(c.service ?? c.name, c.isRunning)) { ContainerMenu(c: c, show: show) } }
                        Divider()
                        if g.containers.contains(where: { !$0.isRunning }) { Button("Start All") { model.startAll(g) } }
                        if g.anyRunning {
                            Button("Show Logs") { openWindow(id: "project-logs", value: project); NSApp.activate() }
                            Button("Stop All") { model.stopAll(g) }
                        }
                    }
                } else if let c = g.containers.first {
                    Menu(label(c.name, c.isRunning)) { ContainerMenu(c: c, show: show) }
                }
            }
        }
    }

    @ViewBuilder private var kubernetes: some View {
        Button("Show Pods") { model.section = .pods; show(nil) }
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
    }

    /// Nothing while all is well.
    private var problem: String? {
        if model.busy.contains("service") { return model.vmDoing }
        guard model.serviceProblem != nil, model.vmEnabled || model.vmHangs else { return nil }
        return model.vmHangs ? "The Linux VM Isn't Answering" : "The Linux VM Is Stopped"
    }

    private func label(_ name: String, _ on: Bool) -> String { "\(on ? "●" : "○")  \(name)" }

    /// Brings the window forward, on a container's or machine's tab when given one.
    private func show(_ target: (ContainerView, DetailTab)?) {
        if let (c, tab) = target {
            let list: SidebarItem = c.machine == nil ? .containers : .machines
            model.section = list
            model.selections[list] = [c.id]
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
