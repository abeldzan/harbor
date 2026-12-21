import AppKit
import HarborCore
import SwiftUI

/// What Harbor is running, at a glance, and how to give it to an AI agent.
struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("overviewAgent") private var agent = Agent.claudeCode

    var body: some View {
        let hb = Daemon.hbPath
        Form {
            Section {
                DetailHeader(title: "Harbor", subtitle: status) {
                    Image(nsImage: NSApp.applicationIconImage).resizable()
                }
                if model.serviceProblem != nil, !model.busy.contains("service") {
                    LabeledContent("The Linux VM is stopped") { Button("Start") { model.startService() } }
                }
            }
            Section {
                row(.containers, "Containers", .blue, counts(apps.filter(\.isRunning).count, apps.count))
                row(.machines, "Machines", .orange, counts(runningMachines, model.machines.count + model.desktops.count))
                row(.pods, "Kubernetes", .indigo, model.kube.map { $0.isRunning ? "Running" : $0.state.capitalized } ?? "Off")
                row(.images, "Images", .purple, model.images.isEmpty ? "None" : "\(model.images.count) · \(bytes(model.images.reduce(0) { $0 + $1.size }))")
                row(.volumes, "Volumes", .teal, model.volumes.isEmpty ? "None" : "\(model.volumes.count)")
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Paste this into your agent, and it sets Harbor up for itself.")
                    CommandBox(text: prompt(hb), copyLabel: "Copy Prompt", monospaced: false)
                }
                .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Or add it yourself", selection: $agent) {
                        ForEach(Agent.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(agent.place).foregroundStyle(.secondary)
                    CommandBox(text: agent.setup(hb), copyLabel: "Copy", monospaced: true)
                }
                .padding(.vertical, 4)
            } header: {
                Text("AI agents")
            } footer: {
                Text("Agents get Harbor's tools: list, run, logs, machines, snapshots and desktops' screens. A machine has your Mac's /Users, so a command an agent runs there can change your files.\(Daemon.hbInstalled ? "" : " Install the hb command in Settings ▸ General, so these keep working if Harbor moves.")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Overview")
    }

    /// Containers that aren't machines (those have their own row).
    var apps: [ContainerView] { model.containers.filter { $0.machine == nil } }
    var runningMachines: Int {
        model.machines.filter(\.isRunning).count + model.desktops.filter { model.desktopState($0) == .running }.count
    }

    var status: String {
        if model.busy.contains("service") { return "Starting the Linux VM…" }
        if model.serviceProblem != nil { return "Stopped" }
        return model.loaded ? "Running Docker\(model.kube?.isRunning == true ? " and Kubernetes" : "") on this Mac" : "Running"
    }

    func counts(_ running: Int, _ all: Int) -> String {
        all == 0 ? "None" : running == all ? "\(all) running" : "\(running) running · \(all - running) stopped"
    }

    /// A line per section: what's in it, and a click away.
    func row(_ section: SidebarItem, _ title: String, _ color: Color, _ value: String) -> some View {
        Button { model.section = section } label: {
            HStack(spacing: 10) {
                Tile(symbol: section.symbol, color: color)
                Text(title).foregroundStyle(.primary)
                Spacer()
                Text(value).foregroundStyle(.secondary).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show \(title)")
    }

    func prompt(_ hb: String) -> String {
        """
        Set up Harbor for yourself. Harbor runs Docker, Kubernetes, Linux machines and desktops on this Mac, and its \
        command is \(hb). Add an MCP server named harbor to your own configuration, for all my projects, that runs \
        `\(hb) mcp` over stdio. If you load skills from a folder rather than from MCP servers, also run \
        `\(hb) skill install` with your skills folder. Then check that it works: run `\(hb) ls` and tell me what's running.
        """
    }
}

/// The agents with a known way to add an MCP server, and the rest (their MCP settings file).
enum Agent: String, CaseIterable, Identifiable {
    case claudeCode = "Claude Code", codex = "Codex", vsCode = "VS Code", other = "Cursor and others"
    var id: String { rawValue }

    var place: String {
        switch self {
        case .claudeCode: "In Terminal. Every project gets Harbor's tools and its skill."
        case .codex: "In Terminal."
        case .vsCode: "In Terminal. VS Code adds it to your profile."
        case .other: "In the agent's MCP settings, such as Cursor's ~/.cursor/mcp.json."
        }
    }

    func setup(_ hb: String) -> String {
        switch self {
        case .claudeCode: "claude mcp add -s user harbor -- \(hb) mcp"
        case .codex: "codex mcp add harbor -- \(hb) mcp"
        case .vsCode: #"code --add-mcp '{"name":"harbor","type":"stdio","command":"\#(hb)","args":["mcp"]}'"#
        case .other: #"{ "mcpServers": { "harbor": { "command": "\#(hb)", "args": ["mcp"] } } }"#
        }
    }
}

/// Text to paste somewhere else, selectable, with a Copy button that says when it has copied.
struct CommandBox: View {
    let text: String
    let copyLabel: String
    let monospaced: Bool
    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(text)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                copy(text)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            } label: {
                Label(copied ? "Copied" : copyLabel, systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .fixedSize()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.6)))
    }
}
