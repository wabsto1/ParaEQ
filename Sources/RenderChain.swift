import Accelerate
import CAtomics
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

    init(_ value: Double, sampleRate: Double, seconds: Double = GainRamp.seconds) {
        let value = Self.isValid(value) ? value : 0
        current = value
        target = value
        length = max(1, Int(sampleRate * seconds))
    }

    private static func isValid(_ gain: Double) -> Bool { gain.isFinite && gain >= 0 }

    /// Invalid gains (NaN, infinite, negative) are ignored: the last good
    /// one stays. `frames` overrides the usual length for this change.
    mutating func setTarget(_ value: Double, frames: Int? = nil) {
        guard value != target, Self.isValid(value) else { return }
        target = value
        remaining = frames ?? length
        step = (value - current) / Double(remaining)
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
//   Float32 input → stage + per-app mix → tonal stages → [A/B comparison]
//     → volume × balance → [calibration tone] → [limiter] → Float32 output
//
// Samples are Float64 everywhere between the two buffer formats.

final class RenderChain {
    /// User controls. The chain ramps from one set of gains to the next.
    struct Controls: Equatable {
        var preamp = 1.0            // linear
        var volume = 1.0            // linear
        var balance = 0.0           // -1 full left … +1 full right
        /// A/B comparison: skip the preamp, tonal stages and adaptive trim;
        /// keep volume, balance and output protection.
        var bypassed = false
        /// Adaptive headroom: highest peak to allow before volume, 0 = off.
        var adaptiveCeiling = 0.0
        /// Adaptive gain to start from. Later values only count when
        /// `trimResets` changes with them.
        var trim = 1.0
        var trimResets = 0
        /// Balance calibration: 0 = off, 1 = stimulus to L, 2 = to R.
        var measure: Float = 0
        /// Linear gain per exception tap, in tap order; unused slots 0.
        var appGains = SIMD16<Double>.zero
        /// Highest level the true-peak limiter lets through, linear.
        var truePeakCeiling = pow(10, Double(TruePeakLimiter.defaultCeilingDB) / 20)

        var tonal: TonalStages.Settings {
            .init(preamp: preamp, adaptiveCeiling: adaptiveCeiling, trim: trim, trimResets: trimResets)
        }
        var gainL: Double { volume * (balance > 0 ? 1 - balance : 1) }
        var gainR: Double { volume * (balance < 0 ? 1 + balance : 1) }
    }

    /// What one callback did, or several merged together.
    struct Levels: Equatable {
        /// Highest output sample per channel.
        var peakL: Float = 0, peakR: Float = 0
        /// Highest sample before output protection.
        var demand: Float = 0
        /// Lowest gain the limiter applied.
        var limiterGain: Float = 1
        /// Highest level between samples going into and coming out of the
        /// true-peak limiter; 0 in other modes, which do not measure it.
        var truePeakIn: Float = 0, truePeakOut: Float = 0
        /// Samples over full scale that had to be cut off.
        var clipped = 0
        /// Gain adaptive headroom is holding (the latest, not an extreme).
        var trim: Float = 1

        mutating func merge(_ new: Levels) {
            peakL = max(peakL, new.peakL)
            peakR = max(peakR, new.peakR)
            demand = max(demand, new.demand)
            limiterGain = min(limiterGain, new.limiterGain)
            truePeakIn = max(truePeakIn, new.truePeakIn)
            truePeakOut = max(truePeakOut, new.truePeakOut)
            clipped += new.clipped
            trim = new.trim
        }
    }

    /// The last stage before the device.
    enum Protection {
        /// Only samples over full scale are touched.
        case none
        case limiter(Limiter)
        case truePeak(TruePeakLimiter)

        var latency: Int {
            switch self {
            case .none: 0
            case .limiter(let l): l.latency
            case .truePeak(let l): l.latency
            }
        }
    }

    static let appSlots = SIMD16<Double>.scalarCount
    /// Longer callbacks are processed in slices of this many frames.
    static let maxFrames = 4096
    /// Samples from input to output.
    var latency: Int { tonal.latency + protection.latency }

    private let tonal: TonalStages
    private let protection: Protection
    private let spectrum: SpectrumTap?
    private let tone: MultiTone
    private let stageL, stageR: UnsafeMutablePointer<Double>
    /// What the tonal stages work on while they are bypassed.
    private let unheardL, unheardR: UnsafeMutablePointer<Double>
    private let appRamps: UnsafeMutablePointer<GainRamp>
    private var gainL, gainR: GainRamp
    private let mailbox: Mailbox<Controls>
    private var controls: Controls
    private let tapChannels: Int?

    /// A comparison as the render thread sees it: no reference counting, and
    /// the flag can be set without touching the object.
    private struct ComparisonHandle {
        let object: Unmanaged<Comparison>
        let finished: UnsafeMutablePointer<Int32>
    }
    /// What to play next; no handle means the normal sound.
    private struct ComparisonRequest { var handle: ComparisonHandle? }
    private let comparisons = Mailbox { ComparisonRequest() }
    /// Main thread: keeps comparisons alive until the render thread is done.
    private var owned: [Comparison] = []
    /// Main thread: the one in the latest request.
    private weak var requested: Comparison?
    // Render thread: the one playing, the one to follow, and the one that
    // ended during the last callback.
    private var comparison, nextComparison, endedComparison: ComparisonHandle?

    /// `controls` are the starting values; later ones arrive through `post`.
    /// `taps` is the number of stereo taps at the end of the input; nil = all.
    init(tonal: TonalStages, protection: Protection, spectrum: SpectrumTap?, sampleRate rate: Double,
         controls: Controls, taps: Int? = nil) {
        self.tonal = tonal
        tapChannels = taps.map { 2 * $0 }
        self.protection = protection
        self.spectrum = spectrum
        self.controls = controls
        mailbox = Mailbox { controls }
        tone = MultiTone(sampleRate: rate)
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
        unheardL = .allocate(capacity: Self.maxFrames)
        unheardL.initialize(repeating: 0, count: Self.maxFrames)
        unheardR = .allocate(capacity: Self.maxFrames)
        unheardR.initialize(repeating: 0, count: Self.maxFrames)
    }

    deinit {
        appRamps.deallocate()
        stageL.deallocate()
        stageR.deallocate()
        unheardL.deallocate()
        unheardR.deallocate()
    }

    /// Main thread: use these controls from the next callback on.
    func post(_ controls: Controls) {
        mailbox.post { $0 = controls }
    }

    /// Main thread: fade over to a new comparison (each object only once), or
    /// back to the normal sound with nil.
    func compare(_ new: Comparison?) {
        releaseFinishedComparisons()
        if let new { owned.append(new) }
        let replaced = comparisons.post {
            $0.handle = new.map { .init(object: .passUnretained($0), finished: $0.finished) }
        }
        // The render thread never saw that one, so it won't finish it.
        if replaced, let requested { _ = catomics_exchange(requested.finished, 1) }
        requested = new
    }

    /// Main thread: free comparisons that have faded out. Call now and then.
    func releaseFinishedComparisons() {
        owned.removeAll { catomics_load($0.finished) != 0 }
    }

    /// Render one callback and return its levels. Without input the output is
    /// left alone (Core Audio has already cleared it).
    /// Realtime-safe: no allocation, no locks.
    func render(input: UnsafeMutableAudioBufferListPointer,
                output: UnsafeMutableAudioBufferListPointer) -> Levels {
        if let new = mailbox.take() { controls = new }
        tonal.apply(controls.tonal)
        updateComparison()
        for i in 0..<Self.appSlots { appRamps[i].setTarget(controls.appGains[i]) }
        var levels = Levels()
        var done = 0, frames = Self.maxFrames
        while frames == Self.maxFrames {
            frames = InputStaging.stage(inABL: input, stageL: stageL, stageR: stageR,
                                        appGains: appRamps, tapChannels: tapChannels,
                                        from: done, maxFrames: Self.maxFrames)
            if frames == 0 { break }
            process(frames, &levels)
            write(frames, to: output, at: done, &levels)
            done += frames
        }
        if done > 0 { clear(output, from: done) }
        levels.trim = Float(tonal.heldTrim)
        return levels
    }

    private func process(_ frames: Int, _ levels: inout Levels) {
        for i in 0..<Self.appSlots { appRamps[i].advance(frames) }
        // Pre-EQ spectrum sees the raw source, before preamp.
        spectrum?.writePre(l: stageL, r: stageR, frames: frames)

        if let handle = comparison {
            let c = handle.object.takeUnretainedValue()
            c.takeInput(l: stageL, r: stageR, frames: frames)
            tonal.process(l: stageL, r: stageR, frames: frames, settings: controls.tonal)
            c.process(l: stageL, r: stageR, frames: frames, bypassed: controls.bypassed)
            if c.isOver {
                endedComparison = comparison
                comparison = nextComparison
                nextComparison = nil
            }
        } else if controls.bypassed {
            // The stages keep running unheard. If they stood still, leaving
            // bypass would play the audio left in their memory.
            unheardL.update(from: stageL, count: frames)
            unheardR.update(from: stageR, count: frames)
            var settings = controls.tonal
            settings.adaptiveCeiling = 0
            tonal.process(l: unheardL, r: unheardR, frames: frames, settings: settings)
        } else {
            tonal.process(l: stageL, r: stageR, frames: frames, settings: controls.tonal)
        }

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
        levels.demand = max(levels.demand, Float(max(samplePeak(stageL, frames), samplePeak(stageR, frames))))
        switch protection {
        case .none: break
        case .limiter(let limiter):
            limiter.process(l: stageL, r: stageR, frames: frames)
            levels.limiterGain = min(levels.limiterGain, Float(limiter.lowestGain))
        case .truePeak(let limiter):
            limiter.ceiling = controls.truePeakCeiling
            limiter.process(l: stageL, r: stageR, frames: frames)
            levels.limiterGain = min(levels.limiterGain, Float(limiter.lowestGain))
            levels.truePeakIn = max(levels.truePeakIn, Float(limiter.inputPeak))
            levels.truePeakOut = max(levels.truePeakOut, Float(limiter.outputPeak))
        }
        spectrum?.writePost(l: stageL, r: stageR, frames: frames)
    }

    /// Take over a posted comparison; the current one fades out first.
    private func updateComparison() {
        // Set only now: during the callback it ended in, this thread still
        // held on to the object.
        if let ended = endedComparison {
            _ = catomics_exchange(ended.finished, 1)
            endedComparison = nil
        }
        guard let request = comparisons.take() else { return }
        if let dropped = nextComparison { _ = catomics_exchange(dropped.finished, 1) }
        nextComparison = nil
        if let comparison {
            comparison.object.takeUnretainedValue().end()
            nextComparison = request.handle
        } else {
            comparison = request.handle
        }
    }

    /// Copy the finished audio to Float32 device buffers, interleaved or
    /// planar. Devices with more channels get left/right repeated. Whatever
    /// the settings, the device never gets NaN or a sample over full scale.
    private func write(_ frames: Int, to output: UnsafeMutableAudioBufferListPointer, at offset: Int,
                       _ levels: inout Levels) {
        var channel = 0
        // By index: an iterator over this Core Audio type allocates the first
        // time it is used.
        for b in 0..<output.count {
            let buf = output[b]
            let n = max(Int(buf.mNumberChannels), 1)
            guard let data = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = min(max(Int(buf.mDataByteSize) / (n * 4) - offset, 0), frames)
            for ch in 0..<n {
                let left = channel % 2 == 0
                let src = left ? stageL : stageR
                var peak: Float = 0
                for f in 0..<count {
                    var x = Float(src[f])
                    if !(abs(x) <= 1) {
                        x = x.isNaN ? 0 : x > 0 ? 1 : -1
                        levels.clipped += 1
                    }
                    data[(offset + f) * n + ch] = x
                    peak = max(peak, abs(x))
                }
                if left { levels.peakL = max(levels.peakL, peak) } else { levels.peakR = max(levels.peakR, peak) }
                channel += 1
            }
        }
    }

    /// Silence whatever the input did not cover.
    private func clear(_ output: UnsafeMutableAudioBufferListPointer, from offset: Int) {
        for b in 0..<output.count {
            let buf = output[b]
            let start = offset * max(Int(buf.mNumberChannels), 1) * 4
            guard let data = buf.mData, start < Int(buf.mDataByteSize) else { continue }
            memset(data + start, 0, Int(buf.mDataByteSize) - start)
        }
    }
}
