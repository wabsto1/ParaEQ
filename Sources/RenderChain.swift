import Accelerate
import CoreAudio
import Foundation

// MARK: - Click-free gain

/// A linear gain that moves to a new target over a short, fixed time instead
/// of jumping. Render-thread state; a plain value, so nothing allocates.
///
/// Within a callback: `setTarget`, then any number of `forEach`/`multiply`
/// (every channel sees the same ramp), then `advance`.
struct GainRamp {
    /// Matches the EQ, so an edit and its auto-preamp move together.
    static let seconds = BiquadEQ.glideSeconds

    private var current: Double
    private var target: Double
    private var step = 0.0
    private var remaining = 0
    private let length: Int

    init(_ value: Double, sampleRate: Double) {
        let value = Self.isValid(value) ? value : 0
        current = value
        target = value
        length = max(1, Int(sampleRate * Self.seconds))
    }

    private static func isValid(_ gain: Double) -> Bool { gain.isFinite && gain >= 0 }

    /// Invalid gains (NaN, infinite, negative) are ignored: the last good
    /// one stays.
    mutating func setTarget(_ value: Double) {
        guard value != target, Self.isValid(value) else { return }
        target = value
        step = (value - current) / Double(length)
        remaining = length
    }

    var isSilent: Bool { remaining == 0 && target == 0 }

    /// Call `body` with each frame's index and gain.
    @inline(__always)
    func forEach(_ frames: Int, _ body: (Int, Double) -> Void) {
        let ramped = min(frames, remaining)
        for f in 0..<ramped { body(f, current + step * Double(f + 1)) }
        for f in ramped..<frames { body(f, target) }
    }

    func multiply(_ samples: UnsafeMutablePointer<Double>, frames: Int) {
        guard remaining > 0 || target != 1 else { return }
        forEach(frames) { samples[$0] *= $1 }
    }

    mutating func advance(_ frames: Int) {
        let n = min(frames, remaining)
        remaining -= n
        current = remaining == 0 ? target : current + step * Double(n)
    }
}

// MARK: - Render chain
//
// Everything between the tap's input buffers and the finished stereo pair.
// The IOProc and the offline test harness both run this exact code.
//
//   Float32 input → Float64: stage + per-app mix → preamp → [M/S] → EQ
//     → [M/S decode] → (Float32: FIR → crossfeed) → volume × balance
//   → Float32: [calibration tone] → limiter → outL/outR
//
// Samples stay Float64 from staging to the last gain, except while an FIR or
// crossfeed stage is active: those two still run in Float32.

final class RenderChain {
    /// User controls. The chain ramps from one set of gains to the next.
    struct Controls: Equatable {
        var preamp = 1.0            // linear
        var volume = 1.0            // linear
        var balance = 0.0           // -1 full left … +1 full right
        /// A/B comparison: skip the tonal stages, keep volume and limiter.
        var bypassed = false
        /// Balance calibration: 0 = off, 1 = stimulus to L, 2 = to R.
        var measure: Float = 0
        /// Linear gain per exception tap, in tap order; unused slots 0.
        var appGains = SIMD16<Double>.zero

        var gainL: Double { volume * (balance > 0 ? 1 - balance : 1) }
        var gainR: Double { volume * (balance < 0 ? 1 + balance : 1) }
    }

    static let appSlots = SIMD16<Double>.scalarCount
    let maxFrames = 4096
    let eq: BiquadEQ
    /// The finished audio of the last `render`.
    let outL, outR: UnsafeMutablePointer<Float>

    private let limiter: Limiter?
    private let crossfeed: Crossfeed?
    private let convolver: FIRConvolver?
    private let spectrum: SpectrumTap?
    private let midSide: Bool
    private let tone: MultiTone
    private let stageL, stageR: UnsafeMutablePointer<Double>
    private let appRamps: UnsafeMutablePointer<GainRamp>
    private var preamp, gainL, gainR: GainRamp
    private let mailbox: Mailbox<Controls>
    private var controls: Controls

    /// `controls` are the starting values; later ones arrive through `post`.
    /// The engine always limits; tests may not.
    init(eq: BiquadEQ, limiter: Limiter?, crossfeed: Crossfeed?, convolver: FIRConvolver?,
         spectrum: SpectrumTap?, midSide: Bool, controls: Controls) {
        self.eq = eq
        self.limiter = limiter
        self.crossfeed = crossfeed
        self.convolver = convolver
        self.spectrum = spectrum
        self.midSide = midSide
        self.controls = controls
        mailbox = Mailbox { controls }
        let rate = eq.sampleRate
        tone = MultiTone(sampleRate: rate)
        preamp = GainRamp(controls.preamp, sampleRate: rate)
        gainL = GainRamp(controls.gainL, sampleRate: rate)
        gainR = GainRamp(controls.gainR, sampleRate: rate)
        appRamps = .allocate(capacity: Self.appSlots)
        for i in 0..<Self.appSlots {
            (appRamps + i).initialize(to: GainRamp(controls.appGains[i], sampleRate: rate))
        }
        stageL = .allocate(capacity: maxFrames)
        stageL.initialize(repeating: 0, count: maxFrames)
        stageR = .allocate(capacity: maxFrames)
        stageR.initialize(repeating: 0, count: maxFrames)
        outL = .allocate(capacity: maxFrames)
        outL.initialize(repeating: 0, count: maxFrames)
        outR = .allocate(capacity: maxFrames)
        outR.initialize(repeating: 0, count: maxFrames)
    }

    deinit {
        appRamps.deallocate()
        stageL.deallocate()
        stageR.deallocate()
        outL.deallocate()
        outR.deallocate()
    }

    /// Main thread: use these controls from the next callback on.
    func post(_ controls: Controls) {
        mailbox.post { $0 = controls }
    }

    /// Render one callback into outL/outR and return its frame count.
    /// Realtime-safe: no allocation, no locks.
    func render(input: UnsafeMutableAudioBufferListPointer) -> Int {
        if let new = mailbox.take() { controls = new }
        for i in 0..<Self.appSlots { appRamps[i].setTarget(controls.appGains[i]) }
        let frames = InputStaging.stage(inABL: input, stageL: stageL, stageR: stageR,
                                        appGains: appRamps, maxFrames: maxFrames)
        guard frames > 0 else { return 0 }
        for i in 0..<Self.appSlots { appRamps[i].advance(frames) }
        // Pre-EQ spectrum sees the raw source, before preamp.
        spectrum?.writePre(l: stageL, r: stageR, frames: frames)

        // The preamp belongs to the EQ curve, so bypass switches both at once
        // rather than ramping one while the other has already gone.
        preamp.setTarget(controls.preamp)
        if !controls.bypassed { applyTonalStages(frames) }
        preamp.advance(frames)

        gainL.setTarget(controls.gainL)
        gainR.setTarget(controls.gainR)
        gainL.multiply(stageL, frames: frames)
        gainR.multiply(stageR, frames: frames)
        gainL.advance(frames)
        gainR.advance(frames)
        narrow(frames)

        // Balance calibration: replace program audio with the multitone
        // stimulus on one channel. Injected after balance/volume so current
        // settings cannot skew the per-ear measurement; the limiter stays as
        // a safety ceiling.
        if controls.measure != 0 {
            let toL = controls.measure == 1
            for f in 0..<frames {
                let s = tone.next() * MeasurementSignal.injectionAmplitude
                outL[f] = toL ? s : 0
                outR[f] = toL ? 0 : s
            }
        }
        limiter?.process(l: outL, r: outR, frames: frames)
        spectrum?.writePost(l: outL, r: outR, frames: frames)
        return frames
    }

    private func applyTonalStages(_ frames: Int) {
        preamp.multiply(stageL, frames: frames)
        preamp.multiply(stageR, frames: frames)
        if midSide {
            for f in 0..<frames {
                let m = (stageL[f] + stageR[f]) * 0.5
                let s = (stageL[f] - stageR[f]) * 0.5
                stageL[f] = m
                stageR[f] = s
            }
        }
        eq.process(l: stageL, r: stageR, frames: frames)
        if midSide {
            for f in 0..<frames {
                let m = stageL[f]
                let s = stageR[f]
                stageL[f] = m + s
                stageR[f] = m - s
            }
        }
        if convolver != nil || crossfeed != nil {
            narrow(frames)
            convolver?.process(l: outL, r: outR, frames: frames)
            crossfeed?.process(l: outL, r: outR, frames: frames)
            vDSP_vspdp(outL, 1, stageL, 1, vDSP_Length(frames))
            vDSP_vspdp(outR, 1, stageR, 1, vDSP_Length(frames))
        }
    }

    private func narrow(_ frames: Int) {
        vDSP_vdpsp(stageL, 1, outL, 1, vDSP_Length(frames))
        vDSP_vdpsp(stageR, 1, outR, 1, vDSP_Length(frames))
    }
}
