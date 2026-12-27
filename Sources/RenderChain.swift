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
// Everything between the tap's input buffers and the device's output buffers.
// The IOProc and the offline test harness both run this exact code.
//
//   Float32 input → stage + per-app mix → preamp → [M/S] → EQ → [M/S decode]
//     → FIR → crossfeed → volume × balance → [calibration tone] → limiter
//     → Float32 output
//
// Samples are Float64 everywhere between the two buffer formats.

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
    /// Longer callbacks are processed in slices of this many frames.
    static let maxFrames = 4096
    let eq: BiquadEQ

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
        stageL = .allocate(capacity: Self.maxFrames)
        stageL.initialize(repeating: 0, count: Self.maxFrames)
        stageR = .allocate(capacity: Self.maxFrames)
        stageR.initialize(repeating: 0, count: Self.maxFrames)
    }

    deinit {
        appRamps.deallocate()
        stageL.deallocate()
        stageR.deallocate()
    }

    /// Main thread: use these controls from the next callback on.
    func post(_ controls: Controls) {
        mailbox.post { $0 = controls }
    }

    /// Render one callback and return its peaks. Without input the output is
    /// left alone (Core Audio has already cleared it).
    /// Realtime-safe: no allocation, no locks.
    func render(input: UnsafeMutableAudioBufferListPointer,
                output: UnsafeMutableAudioBufferListPointer) -> (peakL: Float, peakR: Float) {
        if let new = mailbox.take() { controls = new }
        for i in 0..<Self.appSlots { appRamps[i].setTarget(controls.appGains[i]) }
        var peaks: (peakL: Float, peakR: Float) = (0, 0)
        var done = 0, frames = Self.maxFrames
        while frames == Self.maxFrames {
            frames = InputStaging.stage(inABL: input, stageL: stageL, stageR: stageR,
                                        appGains: appRamps, from: done, maxFrames: Self.maxFrames)
            if frames == 0 { break }
            process(frames)
            write(frames, to: output, at: done, &peaks)
            done += frames
        }
        if done > 0 { clear(output, from: done) }
        return peaks
    }

    private func process(_ frames: Int) {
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

        // Balance calibration: replace program audio with the multitone
        // stimulus on one channel. Injected after balance/volume so current
        // settings cannot skew the per-ear measurement; the limiter stays as
        // a safety ceiling.
        if controls.measure != 0 {
            let toL = controls.measure == 1
            for f in 0..<frames {
                let s = tone.next() * MeasurementSignal.injectionAmplitude
                stageL[f] = toL ? s : 0
                stageR[f] = toL ? 0 : s
            }
        }
        limiter?.process(l: stageL, r: stageR, frames: frames)
        spectrum?.writePost(l: stageL, r: stageR, frames: frames)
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
        convolver?.process(l: stageL, r: stageR, frames: frames)
        crossfeed?.process(l: stageL, r: stageR, frames: frames)
    }

    /// Copy the finished audio to Float32 device buffers, interleaved or
    /// planar. Devices with more channels get left/right repeated.
    private func write(_ frames: Int, to output: UnsafeMutableAudioBufferListPointer, at offset: Int,
                       _ peaks: inout (peakL: Float, peakR: Float)) {
        var channel = 0
        for buf in output {
            let n = max(Int(buf.mNumberChannels), 1)
            guard let data = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = min(max(Int(buf.mDataByteSize) / (n * 4) - offset, 0), frames)
            for ch in 0..<n {
                let left = channel % 2 == 0
                let src = left ? stageL : stageR
                var peak: Float = 0
                for f in 0..<count {
                    let x = Float(src[f])
                    data[(offset + f) * n + ch] = x
                    peak = max(peak, abs(x))
                }
                if left { peaks.peakL = max(peaks.peakL, peak) } else { peaks.peakR = max(peaks.peakR, peak) }
                channel += 1
            }
        }
    }

    /// Silence whatever the input did not cover.
    private func clear(_ output: UnsafeMutableAudioBufferListPointer, from offset: Int) {
        for buf in output {
            let start = offset * max(Int(buf.mNumberChannels), 1) * 4
            guard let data = buf.mData, start < Int(buf.mDataByteSize) else { continue }
            memset(data + start, 0, Int(buf.mDataByteSize) - start)
        }
    }
}
