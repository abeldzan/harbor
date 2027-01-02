import HarborCore
import SwiftUI

/// The sidebar: a card for each tab that pictures what it runs. The open one also lists its pages.
struct Sidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                OverviewCard()
                ForEach(model.features.shown) { FeatureCard(feature: $0) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .animation(Motion.move, value: model.features)
        .animation(Motion.move, value: model.section?.feature)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                StatusFooter()
                Menu {
                    Section("Show in the Sidebar") { ForEach(model.features.order) { FeatureToggle(feature: $0) } }
                } label: {
                    Label("Customize", systemImage: "slider.horizontal.3").foregroundStyle(.secondary)
                }
                .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
                .help("Choose what the sidebar shows. Drag its cards to change their order.")
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A card's ground: a wash of its colour while its tab is open.
private struct CardGround: ViewModifier {
    let color: Color
    let open: Bool
    @State private var hover = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(open ? AnyShapeStyle(color.opacity(0.18)) : AnyShapeStyle(.primary.opacity(hover ? 0.08 : 0.045))))
            .overlay(shape.strokeBorder(open ? AnyShapeStyle(color.opacity(0.45)) : AnyShapeStyle(.primary.opacity(0.06))))
            .clipShape(shape)
            .contentShape(shape)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
    }
}

// MARK: Overview

/// A boat on water that stands as high as the Mac's memory is used by Harbor.
private struct OverviewCard: View {
    @Environment(AppModel.self) private var model
    private static let height: CGFloat = 76

    var body: some View {
        let mac = Double(ProcessInfo.processInfo.physicalMemory), share = min(1, Double(model.memoryUsed) / mac)
        let level = 12 + share * (Self.height - 40)  // the boat keeps its room at full memory
        let used = (Double(model.memoryUsed) / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1)))
        Button { model.section = .overview } label: {
            ZStack(alignment: .bottom) {
                Water(level: level).fill(.cyan.gradient.opacity(0.35))
                HStack {
                    Spacer()
                    Image(systemName: "sailboat.fill").font(.system(size: 24)).foregroundStyle(.primary.opacity(0.85))
                        .padding(.trailing, 22).padding(.bottom, level - 5)
                }
                Water(level: level - 5, phase: 0.45).fill(.blue.gradient.opacity(0.45))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Overview").font(.headline)
                    Text(model.memoryUsed == 0 ? " " : "\(used) GB in use").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.top, 10)
            }
            .frame(height: Self.height)
            .modifier(CardGround(color: .cyan, open: model.section == .overview))
        }
        .buttonStyle(.plain)
        .animation(Motion.move, value: model.memoryUsed)
        .help("The water shows how much of this Mac's memory Harbor uses")
        .accessibilityLabel("Overview, \(used) gigabytes of memory in use")
        .accessibilityAddTraits(model.section == .overview ? .isSelected : [])
    }
}

private struct Water: Shape {
    var level: CGFloat
    var phase = 0.0
    var animatableData: CGFloat { get { level } set { level = newValue } }

    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        for x in stride(from: r.minX, through: r.maxX + 2, by: 2) {
            p.addLine(to: CGPoint(x: x, y: r.maxY - level + sin((x / 78 + phase) * 2 * .pi) * 2.5))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: A tab

private struct FeatureCard: View {
    @Environment(AppModel.self) private var model
    let feature: Feature
    @State private var dropping = false

    var body: some View {
        let f = feature, open = model.section?.feature == f
        VStack(alignment: .leading, spacing: 0) {
            Button { model.open(f) } label: {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 7) {
                        Image(systemName: f.symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(f.color).frame(width: 18)
                        Text(f.title).font(.headline)
                        Spacer(minLength: 4)
                        Text(state).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    if f != .machines { picture }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, hasPicture ? 11 : 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(f.title), \(state)")
            .accessibilityAddTraits(open ? .isSelected : [])
            // Outside the button: each screen is one of its own.
            if f == .machines, hasPicture { screens.padding(.horizontal, 12).padding(.top, -1).padding(.bottom, 12) }
            if open, f.pages.count > 1 {
                VStack(spacing: 1) { ForEach(f.pages) { PageRow(page: $0, color: f.color) } }
                    .padding(.horizontal, 6).padding(.bottom, 7)
                    .transition(.opacity)
            }
        }
        .modifier(CardGround(color: f.color, open: open))
        .overlay { if dropping { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(f.color, lineWidth: 2) } }
        .contextMenu {
            Button("Move Up") { model.features.move(f, by: -1) }.disabled(f == model.features.shown.first)
            Button("Move Down") { model.features.move(f, by: 1) }.disabled(f == model.features.shown.last)
            Divider()
            Button(f == .machines ? "Hide \(f.title)" : "Turn Off \(f.title)") { model.turn(f, on: false) }
        }
        .draggable(f.rawValue)
        .dropDestination(for: String.self) { names, _ in
            guard let moved = names.first.flatMap(Feature.init), moved != f else { return false }
            model.features.put(moved, at: f)
            return true
        } isTargeted: { dropping = $0 }
    }

    private var containers: [ContainerView] {
        model.containers.filter { $0.machine == nil }.sorted { ($0.isRunning ? 0 : 1, $0.name) < ($1.isRunning ? 0 : 1, $1.name) }
    }
    private var pods: [PodRow] { model.pods.filter { !$0.isSystem }.sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) } }
    private var hasPicture: Bool {
        switch feature {
        case .machines: !linux.isEmpty || !model.desktops.isEmpty
        case .docker: model.vmUp && !containers.isEmpty
        case .kubernetes: model.vmUp && !pods.isEmpty
        }
    }
    private var linux: [ContainerView] { model.vmUp ? model.machines : [] }

    private var state: String {
        if feature == .machines { return hasPicture ? "\(model.runningMachines) running" : "None yet" }
        if model.busy.contains("service") || feature == .kubernetes && model.busy.contains("kubernetes") || !model.loaded && model.vmUp { return "Starting…" }
        guard model.vmUp, feature == .docker || model.kube != nil else { return "Stopped" }
        return feature == .docker ? "\(model.runningCount) running" : count(pods.count, "pod")
    }

    @ViewBuilder private var picture: some View {
        if hasPicture, feature == .docker {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 24, maximum: 24), spacing: 3)], alignment: .leading, spacing: 3) {
                ForEach(containers.prefix(40)) { Cargo(container: $0) }
            }
        } else if hasPicture {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 9, maximum: 9), spacing: 5)], alignment: .leading, spacing: 5) {
                ForEach(pods.prefix(90)) { p in
                    Circle().fill(p.isHealthy ? feature.color : .orange).frame(width: 9, height: 9).help(p.name)
                }
            }
        }
    }

    private var screens: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 40, maximum: 40), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(linux) { m in
                let system = Machines.distros.first { $0.id == m.machine }
                MachineScreen(name: m.name, id: m.id, on: m.isRunning) { ImageBadge(image: system?.logo ?? m.image, imageID: m.imageID, size: 15, dim: !m.isRunning, isSystem: system != nil) }
            }
            ForEach(model.desktops) { d in
                let state = model.desktopState(d)
                MachineScreen(name: d.name, id: "desktop:\(d.name)", on: state.isOn) { DesktopBadge(desktop: d, state: state, size: 15) }
            }
        }
    }
}

/// A container as one on a ship: in its image's colour while it runs, and an outline while it doesn't.
private struct Cargo: View {
    let container: ContainerView

    var body: some View {
        let c = container, shape = RoundedRectangle(cornerRadius: 2.5, style: .continuous)
        let color = c.dot == .orange ? .orange : ImageStyle.of(c.image).color
        ZStack {
            if c.isRunning {
                shape.fill(color.gradient)
                HStack(spacing: 3) { ForEach(0..<4, id: \.self) { _ in Rectangle().fill(.black.opacity(0.18)).frame(width: 1) } }.padding(.vertical, 2.5)
            } else {
                shape.strokeBorder(.secondary.opacity(0.55))
            }
        }
        .frame(width: 24, height: 13)
        .help("\(c.name): \(c.isRunning ? "running" : "stopped")")
    }
}

/// A machine as a small screen, lit while it runs. A click opens it.
private struct MachineScreen<Logo: View>: View {
    @Environment(AppModel.self) private var model
    let name: String
    let id: String
    let on: Bool
    @ViewBuilder let logo: () -> Logo

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        let picked = model.section == .machines && model.selections[.machines] == [id]
        Button {
            model.section = .machines
            model.selections[.machines] = [id]
        } label: {
            VStack(spacing: 0) {
                logo()
                    .frame(width: 40, height: 27)
                    .background(shape.fill(on ? AnyShapeStyle(Feature.machines.color.gradient.opacity(0.45)) : AnyShapeStyle(.primary.opacity(0.05))))
                    .overlay(shape.strokeBorder(picked ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary.opacity(0.6)), lineWidth: picked ? 1.5 : 1))
                Rectangle().fill(.secondary.opacity(0.6)).frame(width: 5, height: 3)
                Capsule().fill(.secondary.opacity(0.6)).frame(width: 15, height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(name): \(on ? "running" : "stopped")")
        .accessibilityLabel("\(name), \(on ? "running" : "stopped")")
    }
}

private struct PageRow: View {
    @Environment(AppModel.self) private var model
    let page: SidebarItem
    let color: Color
    @State private var hover = false

    var body: some View {
        let open = model.section == page
        Button { model.section = page } label: {
            HStack(spacing: 8) {
                Image(systemName: page.symbol).font(.system(size: 11, weight: .medium)).frame(width: 16).foregroundStyle(open ? AnyShapeStyle(color) : AnyShapeStyle(.secondary))
                Text(page.rawValue).fontWeight(open ? .semibold : .regular)
                Spacer(minLength: 4)
                if let total { Text("\(total)").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(open ? 0.1 : hover ? 0.05 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(open ? .isSelected : [])
    }

    /// How many there are, where that's known without opening it.
    private var total: Int? {
        guard model.vmUp, model.loaded else { return nil }
        return switch page {
        case .containers: model.containers.filter { $0.machine == nil }.count
        case .images: model.images.count
        case .volumes: model.volumes.count
        case .networks: model.networks.count
        case .pods: model.pods.filter { !$0.isSystem }.count
        case .overview, .machines, .builds, .services: nil
        }
    }
}
