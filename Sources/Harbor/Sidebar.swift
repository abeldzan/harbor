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
    @Environment(\.accessibilityReduceMotion) private var still
    private static let height: CGFloat = 76

    var body: some View {
        let mac = Double(ProcessInfo.processInfo.physicalMemory), share = min(1, Double(model.memoryUsed) / mac)
        let level = 12 + share * (Self.height - 40)  // the boat keeps its room at full memory
        let used = (Double(model.memoryUsed) / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1)))
        Button { model.section = .overview } label: {
            ZStack(alignment: .bottom) {
                Sea(level: level, still: still)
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
        .help("The water shows how much of this Mac's memory Harbor uses")
        .accessibilityLabel("Overview, \(used) gigabytes of memory in use")
        .accessibilityAddTraits(model.section == .overview ? .isSelected : [])
    }
}

/// The water and the boat. Core Animation moves them in the window server: SwiftUI would draw the sidebar again for every frame.
private struct Sea: NSViewRepresentable {
    let level: CGFloat
    let still: Bool

    func makeNSView(context: Context) -> SeaView { SeaView() }
    func updateNSView(_ view: SeaView, context: Context) { view.set(level: level, still: still) }
}

private final class SeaView: NSView {
    private struct Wave {
        let layer = CAShapeLayer(), color: NSColor, length: CGFloat, height: CGFloat, below: CGFloat, seconds: Double
    }
    // Back to front. Lengths and times that don't divide each other, so the water never looks the same twice.
    private let waves = [
        Wave(color: .systemCyan.withAlphaComponent(0.28), length: 118, height: 4.5, below: 0, seconds: 9),
        Wave(color: .systemTeal.withAlphaComponent(0.35), length: 92, height: 4, below: 3, seconds: -6.5),
        Wave(color: .systemBlue.withAlphaComponent(0.55), length: 74, height: 3.2, below: 7, seconds: 4.5),
    ]
    private let boat = CALayer(), boatShape = CALayer()
    private var level: CGFloat = 0
    private var still: Bool?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        for (k, w) in waves.enumerated() {
            // Wider than any sidebar by a wavelength to drift by, and deeper than the card. Its surface is at y = 0.
            let path = CGMutablePath(), width = 900 + w.length
            path.move(to: CGPoint(x: 0, y: -200))
            for x in stride(from: 0, through: width, by: 2) { path.addLine(to: CGPoint(x: x, y: sin(x / w.length * 2 * .pi) * w.height)) }
            path.addLine(to: CGPoint(x: width, y: -200))
            w.layer.path = path
            w.layer.zPosition = CGFloat(k * 2)
            layer?.addSublayer(w.layer)
        }
        let symbol = NSImage(systemSymbolName: "sailboat.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 24, weight: .regular))
        boat.bounds.size = symbol?.size ?? .zero
        boat.anchorPoint = CGPoint(x: 0.5, y: 0.15)  // it rocks about its hull
        boat.zPosition = 3  // in front of two waves, behind the last
        boatShape.frame = boat.bounds
        boatShape.contents = symbol?.layerContents(forContentsScale: 2)
        boatShape.contentsScale = 2
        boat.mask = boatShape
        layer?.addSublayer(boat)
    }

    required init?(coder: NSCoder) { nil }

    /// The card is a button, and this only its picture.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func set(level: CGFloat, still: Bool) {
        if level != self.level {
            CATransaction.begin()
            CATransaction.setAnimationDuration(still || self.level == 0 ? 0 : 0.8)
            self.level = level
            place()
            CATransaction.commit()
        }
        if still != self.still { self.still = still; move() }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place()
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        for w in waves { w.layer.contentsScale = window?.backingScaleFactor ?? 2 }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {  // also when the Mac turns light or dark
        for w in waves { w.layer.fillColor = w.color.cgColor }
        boat.backgroundColor = NSColor.labelColor.withAlphaComponent(0.85).cgColor
    }

    private func place() {
        for w in waves { w.layer.position = CGPoint(x: 0, y: level - w.below) }
        boat.position = CGPoint(x: bounds.width - 36, y: level - 7)  // its wake is under the last wave
    }

    private func move() {
        for l in waves.map(\.layer) + [boat] { l.removeAllAnimations() }
        guard still == false else { return }
        for (k, w) in waves.enumerated() {
            loop(w.layer, "transform.translation.x", w.seconds > 0 ? -w.length : 0, w.seconds > 0 ? 0 : -w.length, abs(w.seconds), back: false)
            loop(w.layer, "transform.scale.y", 0.6, 1.35, 2.3 + Double(k) * 0.7)
        }
        loop(boat, "transform.rotation.z", -0.09, 0.09, 2.1)
        loop(boat, "transform.translation.y", -1.5, 2, 1.7)
    }

    /// Goes from `a` to `b` for ever, and the same way back unless it starts over.
    private func loop(_ layer: CALayer, _ key: String, _ a: CGFloat, _ b: CGFloat, _ seconds: Double, back: Bool = true) {
        let m = CABasicAnimation(keyPath: key)
        m.fromValue = a
        m.toValue = b
        m.duration = seconds
        m.autoreverses = back
        m.timingFunction = CAMediaTimingFunction(name: back ? .easeInEaseOut : .linear)
        m.repeatCount = .infinity
        m.isRemovedOnCompletion = false
        m.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)  // enough for water, and easy on the battery
        layer.add(m, forKey: key)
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
                        Text(f.title).font(.headline).lineLimit(1).layoutPriority(1)
                        Spacer(minLength: 4)
                        Text(state).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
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

    private var containers: [ContainerView] { model.containers.filter { $0.machine == nil } }
    private var pods: [PodRow] { model.pods.filter { !$0.isSystem } }
    private var readyPods: Int { pods.count(where: \.isHealthy) }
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
        return feature == .docker ? "\(model.runningCount) running" : readyPods == pods.count ? "\(readyPods) ready" : "\(readyPods)/\(pods.count) ready"
    }

    @ViewBuilder private var picture: some View {
        if hasPicture, feature == .docker {
            let running = containers.filter(\.isRunning), bad = running.count { $0.dot == .orange }
            HealthBar(good: running.count - bad, bad: bad, off: containers.count - running.count, color: feature.color)
                .help(bad == 0 ? "\(running.count) running, \(containers.count - running.count) stopped" : "\(bad) of \(running.count) running need attention")
        } else if hasPicture {
            HealthBar(good: readyPods, bad: pods.count - readyPods, color: feature.color)
                .help(readyPods == pods.count ? "All pods are ready" : "\(pods.count - readyPods) not ready")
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

/// How much of what there is runs well. One bar, so a thousand take no more room than three.
private struct HealthBar: View {
    let good: Int
    let bad: Int
    var off = 0
    let color: Color

    var body: some View {
        let parts: [(n: Int, fill: AnyShapeStyle)] = [(good, .init(color.gradient)), (bad, .init(.orange.gradient)), (off, .init(.primary.opacity(0.12)))]
        let shown = parts.filter { $0.n > 0 }
        GeometryReader { g in
            // Each part is at least a round dot: one that fails among hundreds has to be seen.
            let least = 5.0, total = Double(good + bad + off), taken = Double(shown.count) * (least + 2) - 2
            let room = max(0, g.size.width - taken)
            HStack(spacing: 2) {
                ForEach(shown.indices, id: \.self) { k in
                    Capsule().fill(shown[k].fill).frame(width: least + room * Double(shown[k].n) / total)
                }
            }
        }
        .frame(height: 5)
        .eased([good, bad, off])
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
