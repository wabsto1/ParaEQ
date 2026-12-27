import Foundation

// MARK: - Tonal stages
//
//   preamp → [M/S] → EQ → [M/S decode] → FIR → crossfeed → [adaptive trim]
//
// Everything A/B bypass skips. The normal path has one of these; an A/B
// comparison runs more of them side by side, each with its own filter memory.

final class TonalStages {
    struct Settings: Equatable {
        var preamp = 1.0            // linear
        /// Adaptive headroom: highest peak to allow, 0 = off.
        var adaptiveCeiling = 0.0
        /// Adaptive gain to start from. Later values only count when
        /// `trimResets` changes with them.
        var trim = 1.0
        var trimResets = 0
    }

    let eq: BiquadEQ
    /// Samples from input to output.
    let latency: Int
    private let convolver: FIRConvolver?
    private let crossfeed: Crossfeed?
    private let midSide: Bool
    private var preamp: GainRamp
    private var trim: AdaptiveTrim
    private var trimResets: Int

    init(eq: BiquadEQ, convolver: FIRConvolver?, crossfeed: Crossfeed?, midSide: Bool, settings: Settings) {
        self.eq = eq
        self.convolver = convolver
        self.crossfeed = crossfeed
        self.midSide = midSide
        latency = convolver?.latency ?? 0
        preamp = GainRamp(settings.preamp, sampleRate: eq.sampleRate)
        trim = AdaptiveTrim(gain: settings.trim, sampleRate: eq.sampleRate)
        trimResets = settings.trimResets
    }

    /// Gain adaptive headroom is holding.
    var heldTrim: Double { trim.gain }

    func apply(_ settings: Settings) {
        preamp.setTarget(settings.preamp)
        if settings.trimResets != trimResets {
            trimResets = settings.trimResets
            trim.reset(to: settings.trim)
        }
    }

    /// Process planar stereo in place, after `apply`. When skipped, the audio
    /// is left alone and only the preamp's ramp moves on: it belongs to the EQ
    /// curve, so bypass switches both at once. Realtime-safe.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>, frames: Int,
                 settings: Settings, skipped: Bool = false) {
        defer { preamp.advance(frames) }
        if skipped { return }
        preamp.multiply(l, frames: frames)
        preamp.multiply(r, frames: frames)
        if midSide {
            for f in 0..<frames {
                let m = (l[f] + r[f]) * 0.5
                let s = (l[f] - r[f]) * 0.5
                l[f] = m
                r[f] = s
            }
        }
        eq.process(l: l, r: r, frames: frames)
        if midSide {
            for f in 0..<frames {
                let m = l[f]
                let s = r[f]
                l[f] = m + s
                r[f] = m - s
            }
        }
        convolver?.process(l: l, r: r, frames: frames)
        crossfeed?.process(l: l, r: r, frames: frames)
        trim.process(l: l, r: r, frames: frames, ceiling: settings.adaptiveCeiling)
    }
}
