import Foundation

/// What Harbor can run, each a tab in the app that can be moved and turned off.
public enum Feature: String, CaseIterable, Sendable, Identifiable {
    case machines, docker, kubernetes
    public var id: String { rawValue }
}

/// The tabs' order, and which are on.
public struct Features: Equatable, Sendable {
    public var order: [Feature]
    public var on: Set<Feature>

    /// From what was saved: nothing the first time, and maybe names that only another version of Harbor knows.
    public init(order: [String]? = nil, on: [String]? = nil) {
        var known: [Feature] = []
        for f in (order ?? []).compactMap(Feature.init) + Feature.allCases where !known.contains(f) { known.append(f) }
        self.order = known
        // Kubernetes turns itself on here once its cluster is seen running.
        self.on = on.map { Set($0.compactMap(Feature.init)) } ?? [.machines, .docker]
    }

    public var shown: [Feature] { order.filter(on.contains) }

    /// Docker runs in the Linux VM, and Kubernetes and Linux machines on that Docker. Desktops have VMs of their own.
    public func needsVM(linuxMachines: Bool) -> Bool { on.contains(.docker) || on.contains(.kubernetes) || linuxMachines }

    /// Moves `f` one place up or down among those that are shown.
    public mutating func move(_ f: Feature, by step: Int) {
        let s = shown
        guard let i = s.firstIndex(of: f), s.indices.contains(i + step),
              let a = order.firstIndex(of: f), let b = order.firstIndex(of: s[i + step]) else { return }
        order.swapAt(a, b)
    }

    /// Puts `f` where `place` is, which makes room.
    public mutating func put(_ f: Feature, at place: Feature) {
        guard let from = order.firstIndex(of: f), let to = order.firstIndex(of: place) else { return }
        order.insert(order.remove(at: from), at: to)
    }

    public static var saved: Features {
        get { Features(order: UserDefaults.standard.stringArray(forKey: "features.order"), on: UserDefaults.standard.stringArray(forKey: "features.on")) }
        set {
            UserDefaults.standard.set(newValue.order.map(\.rawValue), forKey: "features.order")
            UserDefaults.standard.set(newValue.on.map(\.rawValue).sorted(), forKey: "features.on")
        }
    }
}
