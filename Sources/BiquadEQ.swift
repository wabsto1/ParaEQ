import Accelerate
import Foundation

// MARK: - RBJ Audio-EQ-Cookbook biquad coefficients
//
// Single source of truth for the filter math: the audio engine runs these
// exact coefficients (via vDSP), and the response graph evaluates their
// transfer function — so what you see is precisely what you hear.

struct BiquadCoefficients: Equatable {
    // Normalized by a0
    var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

    static let unity = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// Cascade of biquad sections realizing this band. Simple types return a
    /// single section; Butterworth/Linkwitz-Riley orders return their stage
    /// cascade (fixed per-stage Q from the pole angles; LR = squared BW).
    static func cascade(for band: EQBand, sampleRate: Double) -> [BiquadCoefficients] {
        guard band.enabled else { return [.unity] }
        let f0 = min(max(Double(band.frequency), 10.0), sampleRate * 0.499)

        func stage(_ type: FilterType, q: Double) -> BiquadCoefficients {
            var b = band
            b.filterType = type
            b.q = Float(q)
            return compute(for: b, sampleRate: sampleRate)
        }
        func firstOrder(lowPass: Bool) -> BiquadCoefficients {
            let t = tan(.pi * f0 / sampleRate)
            let a1 = (t - 1.0) / (t + 1.0)
            return lowPass
                ? BiquadCoefficients(b0: t / (t + 1.0), b1: t / (t + 1.0), b2: 0, a1: a1, a2: 0)
                : BiquadCoefficients(b0: 1.0 / (t + 1.0), b1: -1.0 / (t + 1.0), b2: 0, a1: a1, a2: 0)
        }
        // 4th-order Butterworth per-stage Q from pole angles 22.5° / 67.5°
        let bw4Q: [Double] = [0.5412, 1.3066]

        switch band.filterType {
        case .bwLowPass6:   return [firstOrder(lowPass: true)]
        case .bwHighPass6:  return [firstOrder(lowPass: false)]
        case .bwLowPass24:  return bw4Q.map { stage(.lowPass, q: $0) }
        case .bwHighPass24: return bw4Q.map { stage(.highPass, q: $0) }
        case .lrLowPass12:  return [stage(.lowPass, q: 0.5)]
        case .lrHighPass12: return [stage(.highPass, q: 0.5)]
        case .lrLowPass24:  return [stage(.lowPass, q: 0.7071), stage(.lowPass, q: 0.7071)]
        case .lrHighPass24: return [stage(.highPass, q: 0.7071), stage(.highPass, q: 0.7071)]
        default:            return [compute(for: band, sampleRate: sampleRate)]
        }
    }

    /// Combined magnitude of a band's full cascade.
    static func cascadeMagnitudeDB(for band: EQBand, atFrequency freq: Double,
                                   sampleRate: Double) -> Double {
        cascade(for: band, sampleRate: sampleRate)
            .reduce(0) { $0 + $1.magnitudeDB(atFrequency: freq, sampleRate: sampleRate) }
    }

    static func compute(for band: EQBand, sampleRate: Double) -> BiquadCoefficients {
        guard band.enabled else { return .unity }

        let f0 = min(max(Double(band.frequency), 10.0), sampleRate * 0.499)
        let Q = max(0.01, Double(band.q))
        let gainDB = Double(band.gain)
        let w0 = 2.0 * .pi * f0 / sampleRate
        let cosw0 = cos(w0)
        let sinw0 = sin(w0)
        let alpha = sinw0 / (2.0 * Q)
        let A = pow(10.0, gainDB / 40.0) // sqrt of linear gain

        var b0: Double, b1: Double, b2: Double
        var a0: Double, a1: Double, a2: Double

        switch band.filterType {
        case .parametric:
            b0 = 1.0 + alpha * A
            b1 = -2.0 * cosw0
            b2 = 1.0 - alpha * A
            a0 = 1.0 + alpha / A
            a1 = -2.0 * cosw0
            a2 = 1.0 - alpha / A

        case .lowShelf:
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            b0 =       A * ((A + 1.0) - (A - 1.0) * cosw0 + twoSqrtAAlpha)
            b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosw0)
            b2 =       A * ((A + 1.0) - (A - 1.0) * cosw0 - twoSqrtAAlpha)
            a0 =             (A + 1.0) + (A - 1.0) * cosw0 + twoSqrtAAlpha
            a1 =    -2.0 * ((A - 1.0) + (A + 1.0) * cosw0)
            a2 =             (A + 1.0) + (A - 1.0) * cosw0 - twoSqrtAAlpha

        case .highShelf:
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            b0 =       A * ((A + 1.0) + (A - 1.0) * cosw0 + twoSqrtAAlpha)
            b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosw0)
            b2 =       A * ((A + 1.0) + (A - 1.0) * cosw0 - twoSqrtAAlpha)
            a0 =             (A + 1.0) - (A - 1.0) * cosw0 + twoSqrtAAlpha
            a1 =     2.0 * ((A - 1.0) - (A + 1.0) * cosw0)
            a2 =             (A + 1.0) - (A - 1.0) * cosw0 - twoSqrtAAlpha

        // Crossover types are realized in cascade(); grouped here only for
        // switch exhaustiveness (single-section 2nd-order approximation).
        case .lowPass, .bwLowPass6, .bwLowPass24, .lrLowPass12, .lrLowPass24:
            b0 = (1.0 - cosw0) / 2.0
            b1 =  1.0 - cosw0
            b2 = (1.0 - cosw0) / 2.0
            a0 =  1.0 + alpha
            a1 = -2.0 * cosw0
            a2 =  1.0 - alpha

        case .highPass, .bwHighPass6, .bwHighPass24, .lrHighPass12, .lrHighPass24:
            b0 =  (1.0 + cosw0) / 2.0
            b1 = -(1.0 + cosw0)
            b2 =  (1.0 + cosw0) / 2.0
            a0 =   1.0 + alpha
            a1 =  -2.0 * cosw0
            a2 =   1.0 - alpha

        case .bandPass:
            b0 =  alpha
            b1 =  0.0
            b2 = -alpha
            a0 =  1.0 + alpha
            a1 = -2.0 * cosw0
            a2 =  1.0 - alpha

        case .bandStop:
            b0 =  1.0
            b1 = -2.0 * cosw0
            b2 =  1.0
            a0 =  1.0 + alpha
            a1 = -2.0 * cosw0
            a2 =  1.0 - alpha
        }

        return BiquadCoefficients(
            b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    /// |H(e^jw)| in dB at a given frequency.
    func magnitudeDB(atFrequency freq: Double, sampleRate: Double) -> Double {
        let w = 2.0 * .pi * freq / sampleRate
        let cosw = cos(w)
        let cos2w = cos(2.0 * w)
        let sinw = sin(w)
        let sin2w = sin(2.0 * w)

        let numReal = b0 + b1 * cosw + b2 * cos2w
        let numImag = b1 * sinw + b2 * sin2w
        let denReal = 1.0 + a1 * cosw + a2 * cos2w
        let denImag = a1 * sinw + a2 * sin2w

        let numMagSq = numReal * numReal + numImag * numImag
        let denMagSq = denReal * denReal + denImag * denImag
        guard denMagSq > 0 else { return 0 }
        let magSq = numMagSq / denMagSq
        guard magSq > 0 else { return -100 }
        return 10.0 * log10(magSq)
    }
}

// MARK: - Realtime stereo biquad chain (vDSP)
//
// vDSP_biquadmD runs all sections per channel in one SIMD-optimized call.
// Samples, filter memory and coefficients are all Float64: in Float32, low
// bands at high rates drift by whole decibels (see docs/baseline).
//
// Live edits glide: the render thread moves the coefficients to their new
// values in small steps. vDSP cannot do this for us: its Float64 variant
// ignores the smoothing arguments of SetTargets and switches at once (seen on
// macOS 27). A straight line between two stable biquads is always stable.

final class BiquadEQ {
    /// How long an edit takes to glide in, and the frames between steps.
    /// Under 20 ms, bass edits visibly kink the waveform.
    static let glideSeconds = 0.02
    private static let glideStep = 32

    private let setup: vDSP_biquadm_SetupD
    private let sections: Int
    private let channels = 2
    /// How bands become coefficients. The rate is fixed; the reference rate
    /// can change with any update. Main thread only.
    private(set) var design: FilterDesign
    var sampleRate: Double { design.sampleRate }

    // Preallocated channel-pointer tables for vDSP_biquadm — building Swift
    // array literals in process() would malloc on the audio thread.
    private let inPtrs: UnsafeMutablePointer<UnsafePointer<Double>>
    private let outPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Double>>
    private let ptrScratch: UnsafeMutablePointer<Double>

    // Coefficients, `coeffCount` doubles each. The mailbox carries new ones
    // from the main thread; the rest belong to the render thread.
    private let coeffCount: Int
    private let mailbox: Mailbox<UnsafeMutablePointer<Double>>
    private let mailboxSlots: [UnsafeMutablePointer<Double>]
    private let current, start, target: UnsafeMutablePointer<Double>
    private let glideFrames: Int
    private var glideLeft = 0

    /// Total biquad sections a band set needs (crossover types expand to
    /// multi-stage cascades). The same for every rate and design.
    static func sectionCount(for bands: [EQBand]) -> Int {
        bands.reduce(0) { $0 + BiquadCoefficients.cascade(for: $1, sampleRate: 48000).count }
    }

    /// Sections required for a channel pair (each channel can carry its own
    /// band set; the shorter chain is padded with unity sections).
    static func sectionCount(bandsA: [EQBand], bandsB: [EQBand]?) -> Int {
        max(sectionCount(for: bandsA), sectionCount(for: bandsB ?? bandsA))
    }

    /// `bandsB == nil` → both channels run bandsA (linked stereo).
    /// Otherwise channel 0 runs bandsA and channel 1 runs bandsB
    /// (independent L/R, or M/S when the caller encodes around process()).
    init?(bandsA: [EQBand], bandsB: [EQBand]? = nil, design: FilterDesign) {
        self.sections = Self.sectionCount(bandsA: bandsA, bandsB: bandsB)
        self.design = design
        let coeffs = Self.coefficientArray(bandsA: bandsA, bandsB: bandsB,
                                           sections: sections, design: design)
        guard let setup = vDSP_biquadm_CreateSetupD(
            coeffs, vDSP_Length(sections), vDSP_Length(channels)) else { return nil }
        self.setup = setup
        ptrScratch = .allocate(capacity: 1)
        ptrScratch.initialize(to: 0)
        inPtrs = .allocate(capacity: channels)
        inPtrs.initialize(repeating: UnsafePointer(ptrScratch), count: channels)
        outPtrs = .allocate(capacity: channels)
        outPtrs.initialize(repeating: ptrScratch, count: channels)

        func copy() -> UnsafeMutablePointer<Double> {
            let p = UnsafeMutablePointer<Double>.allocate(capacity: coeffs.count)
            p.initialize(from: coeffs, count: coeffs.count)
            return p
        }
        coeffCount = coeffs.count
        var slots = [copy(), copy(), copy()]
        mailboxSlots = slots
        mailbox = Mailbox { slots.removeLast() }
        current = copy()
        start = copy()
        target = copy()
        glideFrames = max(1, Int(design.sampleRate * Self.glideSeconds))
    }

    convenience init?(bands: [EQBand], sampleRate: Double) {
        self.init(bandsA: bands, bandsB: nil, design: FilterDesign(sampleRate: sampleRate))
    }

    deinit {
        vDSP_biquadm_DestroySetupD(setup)
        inPtrs.deallocate()
        outPtrs.deallocate()
        ptrScratch.deallocate()
        for p in mailboxSlots + [current, start, target] { p.deallocate() }
    }

    /// Glitch-free live update; safe to call from the main thread while the
    /// render thread is processing, which glides to the new coefficients.
    /// Returns false when the section count no longer matches (band count or
    /// a crossover type changed) — the caller must rebuild the engine.
    @discardableResult
    func update(bandsA: [EQBand], bandsB: [EQBand]?, referenceRate: Double?) -> Bool {
        guard Self.sectionCount(bandsA: bandsA, bandsB: bandsB) == sections else { return false }
        design.referenceRate = referenceRate
        let coeffs = Self.coefficientArray(bandsA: bandsA, bandsB: bandsB,
                                           sections: sections, design: design)
        mailbox.post { $0.update(from: coeffs, count: coeffCount) }
        return true
    }

    @discardableResult
    func update(bands: [EQBand]) -> Bool {
        update(bandsA: bands, bandsB: nil, referenceRate: design.referenceRate)
    }

    /// Process planar stereo in place. Realtime-safe.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>,
                 frames: Int) {
        if let new = mailbox.take() {
            start.update(from: current, count: coeffCount)
            target.update(from: new, count: coeffCount)
            glideLeft = glideFrames
        }
        var done = 0
        while glideLeft > 0 && done < frames {
            let n = min(Self.glideStep, glideLeft, frames - done)
            glideLeft -= n
            let t = 1 - Double(glideLeft) / Double(glideFrames)
            for i in 0..<coeffCount {
                current[i] = glideLeft == 0 ? target[i] : start[i] + (target[i] - start[i]) * t
            }
            // Rate and threshold 0 mean "switch now", keeping the filter
            // memory (SetCoefficients would clear it). The offsets come
            // before the counts: start section, start channel, then sizes.
            vDSP_biquadm_SetTargetsDoubleD(setup, current, 0, 0, 0, 0,
                                           vDSP_Length(sections), vDSP_Length(channels))
            run(l + done, r + done, n)
            done += n
        }
        if done < frames { run(l + done, r + done, frames - done) }
    }

    private func run(_ l: UnsafeMutablePointer<Double>, _ r: UnsafeMutablePointer<Double>,
                     _ frames: Int) {
        inPtrs[0] = UnsafePointer(l)
        inPtrs[1] = UnsafePointer(r)
        outPtrs[0] = l
        outPtrs[1] = r
        vDSP_biquadmD(setup, inPtrs, 1, outPtrs, 1, vDSP_Length(frames))
    }

    /// 5 doubles per section per channel: [b0 b1 b2 a1 a2]. Cascade stages
    /// become consecutive sections; shorter chains are padded with unity.
    private static func coefficientArray(bandsA: [EQBand], bandsB: [EQBand]?,
                                         sections: Int, design: FilterDesign) -> [Double] {
        func flat(_ bands: [EQBand]) -> [BiquadCoefficients] {
            var list = design.sections(for: bands)
            while list.count < sections { list.append(.unity) }
            return list
        }
        let chainA = flat(bandsA)
        let chainB = flat(bandsB ?? bandsA)
        var result: [Double] = []
        for s in 0..<sections {
            for c in [chainA[s], chainB[s]] {
                result.append(contentsOf: [c.b0, c.b1, c.b2, c.a1, c.a2])
            }
        }
        return result
    }
}
