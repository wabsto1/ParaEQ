import Foundation

/// The views (menu-bar panel, pop-out window) currently on screen. Both can
/// show the UI at once, so visibility is a set of hosts rather than one flag.
struct VisibleHosts {
    enum Change { case firstShown, lastHidden }

    private var ids: Set<ObjectIdentifier> = []
    var isEmpty: Bool { ids.isEmpty }

    /// Repeated reports of the same state are harmless. Returns a change only
    /// when the UI as a whole appeared or disappeared.
    mutating func set(_ id: ObjectIdentifier, visible: Bool) -> Change? {
        let wasEmpty = ids.isEmpty
        if visible { ids.insert(id) } else { ids.remove(id) }
        if wasEmpty == ids.isEmpty { return nil }
        return wasEmpty ? .firstShown : .lastHidden
    }
}

/// Peak-hold with decay, advanced on every meter tick whether or not the UI is
/// visible, so the status log always has current levels.
struct PeakMeter {
    private(set) var left: Float = 0
    private(set) var right: Float = 0

    mutating func update(rawL: Float, rawR: Float) {
        left = max(rawL, left * 0.85)
        right = max(rawR, right * 0.85)
    }
}
