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

/// What the gain stages are doing, for the UI and the status log. Advanced on
/// every meter tick; values are held so that brief events can be read.
struct GainMeter {
    struct Reading: Equatable {
        /// Highest level before output protection in the last seconds, dBFS.
        var demandDB = GainMeter.silenceDB
        /// Highest true peak entering and leaving the true-peak limiter in the
        /// last seconds, dBTP. Not measured in other modes.
        var truePeakInDB = GainMeter.silenceDB, truePeakOutDB = GainMeter.silenceDB
        /// How far the limiter is turning down, 0 or negative.
        var limitingDB = 0.0
        /// Samples over full scale were cut off moments ago.
        var isClipping = false
        /// What adaptive headroom is holding, 0 or negative.
        var trimDB = 0.0
    }

    static let silenceDB = -120.0
    static let demandHoldTicks = 300    // 10 s
    static let clipHoldTicks = 90       // 3 s

    private(set) var reading = Reading()
    /// Samples cut off since the engine started.
    private(set) var clippedSamples = 0
    private var demandAge = 0, truePeakInAge = 0, truePeakOutAge = 0
    private var clipAge = 0

    mutating func update(_ levels: RenderChain.Levels) {
        // Rounded: a new value redraws the views showing it.
        func dB(_ x: Float) -> Double {
            x > 0 ? max((200 * log10(Double(x))).rounded() / 10, Self.silenceDB) : Self.silenceDB
        }
        func hold(_ held: inout Double, _ age: inout Int, _ new: Double) {
            age += 1
            if new >= held || age > Self.demandHoldTicks {
                held = new
                age = 0
            }
        }
        hold(&reading.demandDB, &demandAge, dB(levels.demand))
        hold(&reading.truePeakInDB, &truePeakInAge, dB(levels.truePeakIn))
        hold(&reading.truePeakOutDB, &truePeakOutAge, dB(levels.truePeakOut))
        // Down at once, back over about a second.
        let recovered = reading.limitingDB * 0.9
        reading.limitingDB = min(dB(levels.limiterGain), recovered > -0.1 ? 0 : (recovered * 10).rounded(.up) / 10)
        clippedSamples += levels.clipped
        clipAge = levels.clipped > 0 ? 0 : clipAge + 1
        reading.isClipping = clippedSamples > 0 && clipAge < Self.clipHoldTicks
        reading.trimDB = dB(levels.trim)
    }
}
