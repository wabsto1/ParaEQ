import CAtomics
import Foundation

// MARK: - A/B comparison
//
// Two versions of the sound, computed side by side from the same input:
//
//   input ─┬─ normal path ──────────────────────────────┐
//          ├─ side A → align → level ─┐                 ├─ fade → volume …
//          └─ side B → align → level ─┴─ fade between ──┘
//
// Both sides always run, so switching only moves a fade. Their loudness is
// measured continuously, and the louder one is turned down to match. The
// comparison exists only while the user compares; it fades in over the normal
// path once its filters have filled, and back out at the end.

final class Comparison {
    /// What a side plays.
    enum Source {
        /// The normal path, including live edits.
        case live
        /// The input as it is.
        case reference
        case stages(TonalStages)
    }

    struct Controls: Equatable {
        var showingB = false
        /// Turn the louder side down until both are equally loud.
        var matching = true
        /// Extra level of B relative to A, dB.
        var offsetDB = 0.0
        /// Measure afresh whenever this changes: a side sounds different now.
        var restarts = 0
        /// For sides with their own stages.
        var a = TonalStages.Settings(), b = TonalStages.Settings()
    }

    struct Reading: Equatable {
        enum Phase { case warming, measuring, matched }
        var phase = Phase.warming
        /// The music is loud enough to measure.
        var hasSignal = false
        /// Automatic level change of B relative to A, dB.
        var matchDB = 0.0
    }

    /// Switching must not click, but should feel immediate.
    static let fadeSeconds = 0.03
    /// Time for the filters to fill, on top of the latency.
    static let warmUpSeconds = 0.1
    /// Level corrections glide, so that they are not heard as steps.
    static let glideSeconds = 0.3
    static let maxMatchDB = 24.0

    /// Added to every side that has less delay than the slowest.
    let latency: Int
    /// What the render thread last measured. Main thread.
    var reading: Reading {
        if let new = readings.take() { lastReading = new }
        return lastReading
    }

    private let a, b: Side
    private let inputL, inputR: UnsafeMutablePointer<Double>
    private var warmUp: Int
    private var presence, side, gainA, gainB: GainRamp
    private var matcher: LoudnessMatcher
    private var matchDB = 0.0
    private var restarts: Int
    private var controls: Controls
    private let mailbox: Mailbox<Controls>
    private let readings = Mailbox<Reading> { .init() }
    private var posted = Reading()
    private var lastReading = Reading()
    private var ending = false
    /// Set to 1 when the render thread is done with this object.
    let finished: UnsafeMutablePointer<Int32>

    private final class Side {
        let source: Source
        let l, r: UnsafeMutablePointer<Double>
        private let delayL, delayR: UnsafeMutablePointer<Double>
        private let delay: Int
        private var index = 0

        init(_ source: Source, delay: Int) {
            func zeros(_ n: Int) -> UnsafeMutablePointer<Double> {
                let p = UnsafeMutablePointer<Double>.allocate(capacity: max(n, 1))
                p.initialize(repeating: 0, count: max(n, 1))
                return p
            }
            self.source = source
            self.delay = delay
            l = zeros(RenderChain.maxFrames)
            r = zeros(RenderChain.maxFrames)
            delayL = zeros(delay)
            delayR = zeros(delay)
        }

        deinit { for p in [l, r, delayL, delayR] { p.deallocate() } }

        func align(_ frames: Int) {
            guard delay > 0 else { return }
            for f in 0..<frames {
                swap(&l[f], &delayL[index])
                swap(&r[f], &delayR[index])
                index += 1
                if index == delay { index = 0 }
            }
        }
    }

    init(a: Source, b: Source, liveLatency: Int, sampleRate: Double, controls: Controls) {
        func latency(_ s: Source) -> Int {
            switch s {
            case .live: liveLatency
            case .reference: 0
            case .stages(let stages): stages.latency
            }
        }
        let longest = max(latency(a), latency(b), liveLatency)
        self.latency = longest
        self.a = Side(a, delay: longest - latency(a))
        self.b = Side(b, delay: longest - latency(b))
        self.controls = controls
        restarts = controls.restarts
        mailbox = Mailbox { controls }
        warmUp = longest + Int(sampleRate * Self.warmUpSeconds)
        matcher = LoudnessMatcher(sampleRate: sampleRate)
        presence = GainRamp(0, sampleRate: sampleRate, seconds: Self.fadeSeconds)
        side = GainRamp(controls.showingB ? 1 : 0, sampleRate: sampleRate, seconds: Self.fadeSeconds)
        let gains = Self.gains(controls, matchDB: 0)
        gainA = GainRamp(gains.a, sampleRate: sampleRate, seconds: Self.glideSeconds)
        gainB = GainRamp(gains.b, sampleRate: sampleRate, seconds: Self.glideSeconds)
        inputL = .allocate(capacity: RenderChain.maxFrames)
        inputL.initialize(repeating: 0, count: RenderChain.maxFrames)
        inputR = .allocate(capacity: RenderChain.maxFrames)
        inputR.initialize(repeating: 0, count: RenderChain.maxFrames)
        finished = .allocate(capacity: 1)
        finished.initialize(to: 0)
    }

    deinit {
        inputL.deallocate()
        inputR.deallocate()
        finished.deallocate()
    }

    /// Main thread: use these controls from the next callback on.
    func post(_ controls: Controls) { mailbox.post { $0 = controls } }

    /// The change that makes B louder than A by `matchDB + offsetDB`, using
    /// only attenuation, so that comparing never costs headroom.
    static func gains(_ c: Controls, matchDB: Double) -> (a: Double, b: Double) {
        let raise = (c.matching ? matchDB : 0) + c.offsetDB
        return (pow(10, -max(raise, 0) / 20), pow(10, min(raise, 0) / 20))
    }

    // MARK: Render thread

    func end() { ending = true }
    var isOver: Bool { ending && presence.isSilent }

    /// Keep the input before the normal path works on it in place.
    func takeInput(l: UnsafePointer<Double>, r: UnsafePointer<Double>, frames: Int) {
        inputL.update(from: l, count: frames)
        inputR.update(from: r, count: frames)
    }

    /// `l` and `r` hold the output of the normal path, which goes on running
    /// even when it is bypassed. They are replaced by what should be heard.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>, frames: Int,
                 bypassed: Bool) {
        if let new = mailbox.take() { controls = new }
        if controls.restarts != restarts {
            restarts = controls.restarts
            matcher.restart()
        }
        render(a, controls.a, l, r, frames)
        render(b, controls.b, l, r, frames)
        if bypassed {
            l.update(from: inputL, count: frames)
            r.update(from: inputR, count: frames)
        }
        if warmUp > 0 {
            warmUp -= frames
        } else {
            matcher.process(aL: a.l, aR: a.r, bL: b.l, bR: b.r, frames: frames)
            // Small wobbles are not worth following.
            if let excess = matcher.excessDB, abs(matchDB + excess) > 0.1 {
                matchDB = min(max(-excess, -Self.maxMatchDB), Self.maxMatchDB)
            }
            presence.setTarget(ending ? 0 : 1)
        }
        let gains = Self.gains(controls, matchDB: matchDB)
        gainA.setTarget(gains.a)
        gainB.setTarget(gains.b)
        side.setTarget(controls.showingB ? 1 : 0)

        gainA.multiply(a.l, frames: frames)
        gainA.multiply(a.r, frames: frames)
        gainB.multiply(b.l, frames: frames)
        gainB.multiply(b.r, frames: frames)
        // Linear fades: both ends play the same music in time with each other,
        // so their levels add up without a dip or a bump. Written so that equal
        // signals come out exactly unchanged.
        side.forEach(frames) { f, g in
            a.l[f] += (b.l[f] - a.l[f]) * g
            a.r[f] += (b.r[f] - a.r[f]) * g
        }
        presence.forEach(frames) { f, g in
            l[f] += (a.l[f] - l[f]) * g
            r[f] += (a.r[f] - r[f]) * g
        }
        gainA.advance(frames)
        gainB.advance(frames)
        side.advance(frames)
        presence.advance(frames)

        let now = Reading(phase: warmUp > 0 ? .warming : matcher.isSettled ? .matched : .measuring,
                          hasSignal: matcher.hasSignal, matchDB: matchDB)
        if now != posted {
            posted = now
            readings.post { $0 = now }
        }
    }

    private func render(_ side: Side, _ settings: TonalStages.Settings,
                        _ liveL: UnsafePointer<Double>, _ liveR: UnsafePointer<Double>, _ frames: Int) {
        let isLive = if case .live = side.source { true } else { false }
        side.l.update(from: isLive ? liveL : UnsafePointer(inputL), count: frames)
        side.r.update(from: isLive ? liveR : UnsafePointer(inputR), count: frames)
        if case .stages(let stages) = side.source {
            stages.apply(settings)
            stages.process(l: side.l, r: side.r, frames: frames, settings: settings)
        }
        side.align(frames)
    }
}

// MARK: - Loudness matching

/// Compares how loud two versions of the same music are: mean square after
/// K-weighting (the BS.1770 filter, which roughly follows the ear), over the
/// last 20 seconds or so. Quiet passages are left out, so the result holds
/// during silence. Good for matching two sides, not a loudness meter: the
/// gating is simpler than the standard's.
struct LoudnessMatcher {
    private static let hopSeconds = 0.1
    private static let windowHops = 200
    /// Audio needed before the result is called settled.
    static let settledHops = 30
    /// −60 dB, for both channels together.
    private static let gate = 1e-6

    private var filters: (aL: KWeighting, aR: KWeighting, bL: KWeighting, bR: KWeighting)
    private let fresh: KWeighting
    private let hop: Int
    private var position = 0
    private var hopA = 0.0, hopB = 0.0
    private var levelA = 0.0, levelB = 0.0
    private var hops = 0
    private(set) var hasSignal = false

    init(sampleRate: Double) {
        fresh = KWeighting(sampleRate: sampleRate)
        filters = (fresh, fresh, fresh, fresh)
        hop = max(1, Int(sampleRate * Self.hopSeconds))
    }

    var isSettled: Bool { hops >= Self.settledHops }

    /// How much louder B is than A; nil until something was measured.
    var excessDB: Double? {
        hops > 0 && levelA > 0 && levelB > 0 ? 10 * log10(levelB / levelA) : nil
    }

    mutating func restart() {
        hops = 0
        levelA = 0
        levelB = 0
        hopA = 0
        hopB = 0
        position = 0
    }

    mutating func process(aL: UnsafePointer<Double>, aR: UnsafePointer<Double>,
                          bL: UnsafePointer<Double>, bR: UnsafePointer<Double>, frames: Int) {
        for f in 0..<frames {
            let al = filters.aL.process(aL[f]), ar = filters.aR.process(aR[f])
            let bl = filters.bL.process(bL[f]), br = filters.bR.process(bR[f])
            hopA += al * al + ar * ar
            hopB += bl * bl + br * br
            position += 1
            if position == hop { finishHop() }
        }
    }

    private mutating func finishHop() {
        let a = hopA / Double(hop), b = hopB / Double(hop)
        position = 0
        hopA = 0
        hopB = 0
        guard a.isFinite, b.isFinite else {
            filters = (fresh, fresh, fresh, fresh)
            hasSignal = false
            return
        }
        hasSignal = max(a, b) > Self.gate
        guard hasSignal else { return }
        // A plain average at first, then one that slowly forgets.
        hops = min(hops + 1, Self.windowHops)
        levelA += (a - levelA) / Double(hops)
        levelB += (b - levelB) / Double(hops)
    }
}

/// The two filters of BS.1770's K-weighting, recalculated for any rate: a
/// treble shelf for the head and a high-pass for the ear's weak bass hearing.
struct KWeighting {
    private var shelf = StatefulBiquad(), highPass = StatefulBiquad()

    init(sampleRate: Double) {
        func normalized(_ b: (Double, Double, Double), _ k: Double, _ q: Double) -> BiquadCoefficients {
            let a0 = 1 + k / q + k * k
            return BiquadCoefficients(b0: b.0 / a0, b1: b.1 / a0, b2: b.2 / a0,
                                      a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        }
        var k = tan(.pi * 1681.974450955533 / sampleRate), q = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416)
        shelf.c = normalized((vh + vb * k / q + k * k, 2 * (k * k - vh), vh - vb * k / q + k * k), k, q)
        k = tan(.pi * 38.13547087602444 / sampleRate)
        q = 0.5003270373238773
        // The standard leaves this numerator at 1, −2, 1.
        let a0 = 1 + k / q + k * k
        highPass.c = normalized((a0, -2 * a0, a0), k, q)
    }

    mutating func process(_ x: Double) -> Double { highPass.process(shelf.process(x)) }
}
