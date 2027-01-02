import HarborCore
import SwiftUI

/// Sizes shared by every list and detail pane, so rows line up across sections.
enum Metrics {
    static let rowIcon: CGFloat = 28
    static let headerIcon: CGFloat = 48
    static let rowSpacing: CGFloat = 10
    /// Every list row's height (an ItemRow with its subtitle). Lists use it as their minimum row height, so a row
    /// inserted during a refresh starts at its real height: AppKit's tables otherwise give new rows a 24 pt guess
    /// that SwiftUI doesn't always correct, and they show squashed.
    static let listRow: CGFloat = 49
}

/// Motion for things that move or resize: none with Reduce Motion on. Fades and colour changes don't need it.
enum Motion {
    @MainActor static var move: Animation? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .smooth(duration: 0.28) }
}

extension View {
    /// Eases this view's changes when `value` changes, even in a refresh, which replaces its data without animation.
    func eased(_ value: some Equatable) -> some View {
        transaction(value: value) {
            guard let move = Motion.move else { return }
            $0.disablesAnimations = false
            $0.animation = move
        }
    }

    /// The view with a button after it that copies `text`.
    func copyable(_ text: String) -> some View {
        HStack(spacing: 6) {
            self
            CopyButton(text: text)
        }
    }
}

/// "1 pod", "3 pods".
func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

/// Copies its text, and says so: the symbol turns into a checkmark for a moment.
struct CopyButton: View {
    let text: String
    /// Shown beside the symbol; without one it's a symbol alone.
    var title: String? = nil
    @State private var copied = false
    @State private var presses = 0

    var body: some View {
        Group {
            if let title {
                // As wide as its usual title, so the text beside it doesn't reflow.
                Button(action: press) { label(title).hidden().overlay { label(copied ? "Copied" : title) } }
            } else {
                Button(action: press) { label("Copy").labelStyle(.iconOnly) }.buttonStyle(.borderless)
            }
        }
        .help(title ?? "Copy \(text)")
        .accessibilityLabel(title ?? "Copy \(text)")
        .task(id: presses) {
            guard copied, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            withAnimation { copied = false }
        }
    }

    private func label(_ title: String) -> some View {
        Label { Text(title) } icon: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").contentTransition(.symbolEffect(.replace))
        }
    }

    private func press() {
        copy(text)
        withAnimation { copied = true }
        presses += 1
        AccessibilityNotification.Announcement("Copied").post()
    }
}

/// A row that goes somewhere: it lights up under the pointer, and more while pressed.
struct RowLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: Configuration
        @State private var hover = false

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.primary.opacity(configuration.isPressed ? 0.1 : hover ? 0.05 : 0))
                        .padding(.horizontal, -6)
                        .padding(.vertical, -5)
                }
                .onHover { hover = $0 }
                .animation(.easeOut(duration: 0.12), value: hover)
        }
    }
}

/// A glyph and hue per kind of image, for images without a logo: databases, caches, web servers, base OSes.
struct ImageStyle {
    let symbol: String
    let color: Color

    static func of(_ image: String) -> ImageStyle {
        let repo = image.split(separator: "@").first.map(String.init) ?? image
        let name = (repo.split(separator: "/").last.map(String.init) ?? repo).split(separator: ":").first.map { $0.lowercased() } ?? ""
        func any(_ words: String...) -> Bool { words.contains { name.contains($0) } }
        switch true {
        case any("postgres", "mysql", "mariadb", "mongo", "cockroach", "clickhouse", "sqlserver", "mssql", "helix", "surreal", "cassandra", "scylla", "timescale"):
            return .init(symbol: "cylinder.split.1x2", color: .blue)
        case any("redis", "valkey", "memcached", "dragonfly", "keydb"):
            return .init(symbol: "bolt", color: .red)
        case any("nginx", "httpd", "apache", "caddy", "traefik", "haproxy", "envoy", "web"):
            return .init(symbol: "globe", color: .green)
        case any("node", "bun", "deno"):
            return .init(symbol: "hexagon", color: .green)
        case any("python", "ruby", "php", "golang", "rust", "openjdk", "java", "dotnet", "api", "worker"):
            return .init(symbol: "chevron.left.forwardslash.chevron.right", color: .purple)
        case any("rabbit", "kafka", "nats", "redpanda", "pulsar", "mosquitto"):
            return .init(symbol: "arrow.left.arrow.right", color: .orange)
        case any("minio", "rustfs", "aws", "localstack", "s3", "seaweed", "garage"):
            return .init(symbol: "externaldrive", color: .brown)
        case any("elastic", "opensearch", "meili", "typesense", "solr"):
            return .init(symbol: "magnifyingglass", color: .teal)
        case any("grafana", "prometheus", "loki", "jaeger", "otel", "tempo"):
            return .init(symbol: "chart.xyaxis.line", color: .orange)
        case any("buildkit"):
            return .init(symbol: "hammer", color: .gray)
        case any("alpine", "ubuntu", "debian", "busybox", "fedora", "centos", "rocky", "alma", "arch", "amazonlinux"):
            return .init(symbol: "terminal", color: .indigo)
        default:
            return .init(symbol: "shippingbox", color: color(for: image))
        }
    }

    /// Colors white symbols read well on, in light and dark appearance.
    static let palette: [Color] = [.blue, .purple, .pink, .red, .orange, .green, .teal, .indigo, .brown]

    /// The same color for an image every launch (FNV-1a over its reference; String.hashValue changes per launch).
    static func color(for image: String) -> Color {
        var h: UInt64 = 0xcbf29ce484222325
        for b in image.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return palette[Int(h % UInt64(palette.count))]
    }
}

/// Logos by image, loaded once per launch from `Logos` (disk cache, then network).
@MainActor @Observable final class LogoStore {
    static let shared = LogoStore()
    private var logos: [String: NSImage] = [:]
    @ObservationIgnored private var asked: Set<String> = []

    func logo(for ref: String) -> NSImage? {
        guard let key = Logos.key(ref) else { return nil }
        if let logo = logos[key] { return logo }
        if asked.insert(key).inserted {
            Task {
                if let d = await Logos.data(for: key), let img = NSImage(data: d) { logos[key] = img }
            }
        }
        return nil
    }
}

/// An image's logo on a light tile, or its kind's symbol when it has none; a state dot at the corner.
struct ImageBadge: View {
    @Environment(AppModel.self) private var model
    let image: String
    var imageID: String? = nil
    var size: CGFloat = Metrics.rowIcon
    var dim = false
    var dot: Color? = nil
    /// The symbol shown without a logo, in place of the image's category one (a pod shows the Pods cube).
    var symbol: String? = nil
    /// One of Harbor's own systems (a machine's or a desktop's): its name is public, so its logo is looked up though no such image is here.
    var isSystem = false

    var body: some View {
        let logo = isSystem || model.isPulled(image, imageID: imageID) ? LogoStore.shared.logo(for: image) : nil
        Group {
            if let logo {
                LogoTile(logo: logo, size: size)
            } else {
                // A white symbol on solid color: reads on any row, selected ones too.
                let style = ImageStyle.of(image)
                Tile(symbol: symbol ?? style.symbol, color: style.color, size: size)
            }
        }
        .saturation(dim ? 0 : 1)
        .opacity(dim ? 0.5 : 1)
        .overlay(alignment: .bottomTrailing) {
            if let dot {
                Circle()
                    .fill(dot)
                    .frame(width: max(8, size * 0.3), height: max(8, size * 0.3))
                    .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                    .offset(x: 2, y: 2)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .eased(dot)
        .eased(dim)
        .accessibilityHidden(true)
    }
}

/// A logo on a white rounded square, the way a site's icon sits in Safari: most logos are dark marks on
/// transparency and need the light ground in either appearance. Opaque avatars fill the tile edge to edge.
private struct LogoTile: View {
    let logo: NSImage
    let size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Image(nsImage: logo)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .padding(logo.isOpaqueAtCorner ? 0 : size * 0.1)
            .frame(width: size, height: size)
            .background(shape.fill(.white))
            .clipShape(shape)
            .overlay(shape.strokeBorder(.separator, lineWidth: 0.5))
    }
}

extension NSImage {
    /// True for a photo-like square (an avatar); false for a mark on transparency.
    fileprivate var isOpaqueAtCorner: Bool {
        guard let rep = representations.first as? NSBitmapImageRep ?? tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)) else { return false }
        return (rep.colorAt(x: 1, y: 1)?.alphaComponent ?? 0) > 0.9
    }
}

/// A symbol on a soft tint of its color: the leading icon of rows without a logo.
struct SymbolTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = Metrics.rowIcon

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(color.opacity(0.15)))
            .accessibilityHidden(true)
    }
}

/// A white symbol on a solid rounded square, System Settings' sidebar icons.
struct Tile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(color.gradient))
            .accessibilityHidden(true)
    }
}

/// Every list row in Harbor: icon, title, a secondary line, and actions that appear while the pointer is over
/// the row (they're also in the row's context menu and the toolbar). A busy row shows a spinner instead.
struct ItemRow<Icon: View, Actions: View>: View {
    let title: String
    var subtitle = ""
    var dimmed = false
    var busy = false
    /// Runs x86_64 code through the VM's emulator: tagged after the title.
    var emulated = false
    /// A machine with a screen: tagged after the title.
    var desktop = false
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder var actions: () -> Actions
    @State private var hover = false

    var body: some View {
        HStack(spacing: Metrics.rowSpacing) {
            icon().frame(width: Metrics.rowIcon, height: Metrics.rowIcon)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    if desktop { DesktopTag() }
                    if emulated { EmulatedTag() }
                }
                if !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .foregroundStyle(dimmed ? .secondary : .primary)
            Spacer(minLength: 8)
            if busy {
                ProgressView().controlSize(.small).transition(.opacity)
            } else {
                HStack(spacing: 4) { actions() }
                    .opacity(hover ? 1 : 0)
                    .allowsHitTesting(hover)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(.easeOut(duration: 0.2), value: busy)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        // Rows are told apart by spacing and their icons, not by hairlines.
        .listRowSeparator(.hidden)
    }
}

extension ItemRow where Actions == EmptyView {
    init(title: String, subtitle: String = "", dimmed: Bool = false, @ViewBuilder icon: @escaping () -> Icon) {
        self.init(title: title, subtitle: subtitle, dimmed: dimmed, icon: icon, actions: { EmptyView() })
    }
}

/// "x86" in a hairline capsule: the container or image runs Intel code through emulation.
struct EmulatedTag: View {
    var body: some View {
        Text("x86")
            .modifier(RowTag())
            .help("x86_64: runs through emulation, slower than native")
            .accessibilityLabel("x86, emulated")
    }
}

/// A screen and "Desktop" in a hairline capsule: the machine has a graphical desktop, not only a terminal.
struct DesktopTag: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "display").imageScale(.small)
            Text("Desktop")
        }
        .modifier(RowTag())
        .help("Has a screen: a full desktop")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Desktop")
    }
}

private struct RowTag: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(.secondary.opacity(0.6), lineWidth: 0.5))
    }
}

/// A row action: a borderless symbol button with a tooltip.
struct RowAction: View {
    let symbol: String
    let help: String
    let action: () -> Void

    init(_ symbol: String, _ help: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The top of a detail pane: the item's icon, its name, and one line about it.
struct DetailHeader<Icon: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        HStack(spacing: 14) {
            icon().frame(width: Metrics.headerIcon, height: Metrics.headerIcon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                if !subtitle.isEmpty {
                    Text(subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// `com.docker.compose.service` with the namespace dimmed and the meaningful last part bright.
struct LabelKey: View {
    let key: String
    var body: some View {
        if let dot = key.lastIndex(of: "."), dot != key.startIndex {
            (Text(key[...dot]).foregroundStyle(.secondary) + Text(key[key.index(after: dot)...]).foregroundStyle(.primary))
                .lineLimit(1).truncationMode(.head)
        } else {
            Text(key).lineLimit(1)
        }
    }
}

/// A labels section: keys with their namespace dimmed, long values cut in the middle (the whole value is the tooltip).
struct LabelsSection: View {
    var title = "Labels"
    let labels: [String: String]

    var body: some View {
        if !labels.isEmpty {
            Section(title) {
                ForEach(labels.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                    LabeledContent {
                        Text(v.isEmpty ? "—" : v).foregroundStyle(v.isEmpty ? .tertiary : .primary)
                            .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: 320, alignment: .trailing)
                            .help(v)
                    } label: {
                        LabelKey(key: k)
                    }
                }
            }
        }
    }
}

/// AppKit's own search field (magnifier, clear button), for filtering inside a pane.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    var small = false
    /// Set for a field that opens from a button: it takes focus on appearing, and this runs when it's left empty (focus lost, or Esc).
    var close: (() -> Void)? = nil
    /// Takes the keyboard whenever this changes.
    var focus = 0

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        if small {
            field.controlSize = .small
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        if close != nil { DispatchQueue.main.async { field.window?.makeFirstResponder(field) } }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        context.coordinator.close = close
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, close: close, focus: focus) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let text: Binding<String>
        var close: (() -> Void)?
        var focus: Int
        init(text: Binding<String>, close: (() -> Void)?, focus: Int) { self.text = text; self.close = close; self.focus = focus }
        func controlTextDidChange(_ note: Notification) {
            if let f = note.object as? NSSearchField { text.wrappedValue = f.stringValue }
        }
        func controlTextDidEndEditing(_ note: Notification) {
            if text.wrappedValue.isEmpty { close?() }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Esc clears the text first (AppKit's default), then closes the field.
            guard let close, selector == #selector(NSResponder.cancelOperation(_:)), text.wrappedValue.isEmpty else { return false }
            close()
            return true
        }
    }
}

func copy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

func bytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

func matches(_ search: String, _ fields: String...) -> Bool {
    search.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(search) }
}

extension EnvironmentValues {
    /// False for a page of `Pages` that isn't the open one.
    @Entry var isOpenPage = true
}

/// What tabs switch between. A page is made when it's first opened and then kept, so going back to it shows it as it was: its
/// shell, its place in the log, its chart. The others can't be seen, clicked or typed into, and do no work that only shows.
/// A view of its own, not a Group: what's put on a Group, such as the toolbar with the tabs, is made again for each page.
struct Pages<Tab: Hashable, Page: View>: View {
    let open: Tab
    let tabs: [Tab]
    @ViewBuilder let page: (Tab) -> Page
    @State private var opened: Set<Tab> = []

    var body: some View {
        let open = tabs.contains(open) ? open : tabs[0]
        ZStack {
            ForEach(tabs.filter { $0 == open || opened.contains($0) }, id: \.self) { t in
                page(t)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.isOpenPage, t == open)
                    .opacity(t == open ? 1 : 0)
                    .disabled(t != open)
                    .accessibilityHidden(t != open)
            }
        }
        .onChange(of: open, initial: true) { opened.insert(open) }
    }
}

/// The detail view switcher: AppKit's NSSegmentedControl with equal, fixed-width segments, so every label
/// gets the same margins (SwiftUI's segmented Picker sizes segments to their labels).
struct SegmentedTabs: NSViewRepresentable {
    @Binding var selection: DetailTab
    var tabs = DetailTab.container
    var segmentWidth: CGFloat = 76

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: tabs.map(\.rawValue), trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually
        for i in tabs.indices { control.setWidth(segmentWidth, forSegment: i) }
        control.selectedSegment = tabs.firstIndex(of: selection) ?? 0
        control.setAccessibilityLabel("View")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        let now = tabs.firstIndex(of: selection) ?? 0
        if control.selectedSegment != now { control.selectedSegment = now }  // setting it again cuts its animation short
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection, tabs: tabs) }

    final class Coordinator: NSObject {
        var selection: Binding<DetailTab>
        let tabs: [DetailTab]
        init(selection: Binding<DetailTab>, tabs: [DetailTab]) {
            self.selection = selection
            self.tabs = tabs
        }
        @objc func changed(_ sender: NSSegmentedControl) {
            if tabs.indices.contains(sender.selectedSegment) { selection.wrappedValue = tabs[sender.selectedSegment] }
        }
    }
}

/// A group's header row with a chevron at its end; clicking the row or the chevron expands and collapses it.
/// Plain rows that come and go, rather than DisclosureGroup, whose outline animation stutters inside a refreshing List.
/// A collapsible group in a list: its header row, then its rows one step in, joined to it by a light tree. It uses
/// the list's own outline, so opening slides the rows below down (plain `if open { rows }` made them jump). Clicking
/// anywhere on the header toggles it too. Mark the rows with `groupChild(last:)`.
struct GroupHeader<Row: View, Content: View>: View {
    let expanded: Bool
    let toggle: () -> Void
    @ViewBuilder let row: () -> Row
    @ViewBuilder let content: () -> Content

    var body: some View {
        DisclosureGroup(isExpanded: .init(get: { expanded }, set: { if $0 != expanded { toggle() } })) {
            content()
        } label: {
            row()
                .background(alignment: .leading) { if expanded { GroupTree(header: true).stroke(GroupTree.ink, style: GroupTree.stroke).transition(.opacity) } }
                // The list lines its arrow up with the label's first text baseline; this puts it at the row's middle.
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                .contentShape(Rectangle())
                .onTapGesture(perform: toggle)
                .selectionDisabled()
                .listRowSeparator(.hidden)
        }
    }
}

/// The light tree joining a group's rows to its header: a line down from under the header's icon with a square
/// branch into each row. Each row draws its own slice, reaching a little past its edges so the slices meet.
struct GroupTree: Shape {
    var header = false
    var last = false

    /// The header's icon centre, in its row; the list's outline indents rows 13 pt, so in a row it's at x - 13.
    static let x: CGFloat = 13.5, outline: CGFloat = 13
    /// Extra indent for a group's rows, room for the branch.
    static let indent: CGFloat = 12
    static let ink = Color.primary.opacity(0.12)
    static let stroke = StrokeStyle(lineWidth: 1)

    func path(in r: CGRect) -> Path {
        let reach: CGFloat = 6
        var p = Path()
        if header {
            p.move(to: CGPoint(x: Self.x, y: r.midY + Metrics.rowIcon / 2 + 4))
            p.addLine(to: CGPoint(x: Self.x, y: r.maxY + reach))
            return p
        }
        // A square tree: ├ into each row, └ into the last.
        let x = Self.x - Self.outline
        p.move(to: CGPoint(x: x, y: r.minY - reach))
        p.addLine(to: CGPoint(x: x, y: r.midY))
        p.addLine(to: CGPoint(x: Self.indent - 4, y: r.midY))
        if !last {
            p.move(to: CGPoint(x: x, y: r.midY))
            p.addLine(to: CGPoint(x: x, y: r.maxY + reach))
        }
        return p
    }
}

extension View {
    /// A row inside an open group: indented, with its branch of the group's tree.
    func groupChild(last: Bool) -> some View {
        padding(.leading, GroupTree.indent)
            .background(alignment: .leading) { GroupTree(last: last).stroke(GroupTree.ink, style: GroupTree.stroke) }
    }
}

/// Which groups of a list are collapsed, kept across launches. Lists hold it in @State and change it inside
/// withAnimation: an @AppStorage write doesn't carry the animation.
enum CollapsedGroups {
    static func load(_ key: String) -> Set<String> {
        Set((UserDefaults.standard.string(forKey: key) ?? "").split(separator: "\n").map(String.init))
    }

    static func save(_ groups: Set<String>, _ key: String) {
        UserDefaults.standard.set(groups.sorted().joined(separator: "\n"), forKey: key)
    }
}

/// A group's images (a compose project's, a namespace's) as stacked cards: the first whole, the next two peeking out behind it.
struct StackedBadges: View {
    @Environment(AppModel.self) private var model
    let images: [(image: String, imageID: String)]
    var dim = false
    var symbol: String? = nil

    /// Up to three different images, those with a logo first: the front card is the group's most telling one.
    var faces: [(id: String, image: String, imageID: String)] {
        var seen = Set<String>()
        let distinct = images.map { (id: $0.imageID.isEmpty ? $0.image : $0.imageID, image: $0.image, imageID: $0.imageID) }
            .filter { seen.insert($0.id).inserted }
        let logo = distinct.filter { model.isPulled($0.image, imageID: $0.imageID) && LogoStore.shared.logo(for: $0.image) != nil }
        return Array((logo + distinct.filter { c in !logo.contains { $0.id == c.id } }).prefix(3))
    }

    var body: some View {
        // Each card behind is 10% smaller and shows 5 pt past the one in front: 34 pt in all, 4 pt short of the title.
        let front: CGFloat = 24, cards = Array(faces.enumerated())
        ZStack(alignment: .leading) {
            ForEach(cards.reversed(), id: \.element.id) { i, c in
                let scale = 1 - CGFloat(i) * 0.1
                ImageBadge(image: c.image, imageID: c.imageID, size: front, symbol: symbol)
                    // Opaque, so a card's tint never shows the one behind it through.
                    .background(RoundedRectangle(cornerRadius: front * 0.24, style: .continuous).fill(.background))
                    .scaleEffect(scale)
                    .offset(x: CGFloat(i) * 5 + front * (1 - scale) / 2)
                    // Each card casts a shadow on the one behind it.
                    .shadow(color: .black.opacity(0.45), radius: 2, x: 1.5, y: 0.5)
            }
        }
        // A stopped project fades as one picture, not card by card (which would make them see-through).
        .compositingGroup()
        .saturation(dim ? 0 : 1)
        .opacity(dim ? 0.5 : 1)
        .frame(width: Metrics.rowIcon, height: Metrics.rowIcon, alignment: .leading)
        .accessibilityHidden(true)
    }
}

extension View {
    /// The list's search in its own column's toolbar: a magnifying glass that opens into a field, and folds back when left empty.
    func listSearch(_ text: Binding<String>, prompt: String) -> some View {
        toolbar { ToolbarItem { ToolbarSearch(text: text, prompt: prompt) } }
    }
}

struct ToolbarSearch: View {
    @Environment(AppModel.self) private var model
    @Binding var text: String
    let prompt: String
    @State private var open = false

    var body: some View {
        Group { field }.onChange(of: model.searches) { withAnimation(Motion.move) { open = true } }
    }

    @ViewBuilder var field: some View {
        if open || !text.isEmpty {
            SearchField(text: $text, prompt: prompt, close: { withAnimation(Motion.move) { open = false } }, focus: model.searches)
                .frame(width: 180)
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
        } else {
            Button { withAnimation(Motion.move) { open = true } } label: { Label(prompt, systemImage: "magnifyingglass") }
                .help("\(prompt) (⌥⌘F)")
        }
    }
}
