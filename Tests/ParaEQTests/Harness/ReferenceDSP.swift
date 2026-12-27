import Accelerate
import Foundation
@testable import ParaEQ

/// Straightforward double-precision versions of the DSP stages, sharing no
/// processing code with the engine. They do use the engine's coefficients:
/// they check how filters are run, not how they are designed.
enum ReferenceDSP {
    /// Cascaded biquads, transposed direct form II.
    static func biquads(_ x: [some BinaryFloatingPoint], bands: [EQBand], sampleRate: Double) -> [Double] {
        biquads(x, sections: sections(bands, sampleRate: sampleRate))
    }

    static func sections(_ bands: [EQBand], sampleRate: Double) -> [BiquadCoefficients] {
        bands.flatMap { BiquadCoefficients.cascade(for: $0, sampleRate: sampleRate) }
    }

    /// The same sections with coefficients rounded to single precision, to
    /// tell coefficient rounding apart from rounding in the arithmetic.
    static func singlePrecision(_ sections: [BiquadCoefficients]) -> [BiquadCoefficients] {
        sections.map {
            BiquadCoefficients(b0: Double(Float($0.b0)), b1: Double(Float($0.b1)), b2: Double(Float($0.b2)),
                               a1: Double(Float($0.a1)), a2: Double(Float($0.a2)))
        }
    }

    /// Apple's double-precision cascade: a second opinion on `biquads`.
    static func vDSPDouble(_ x: [Float], sections: [BiquadCoefficients]) -> [Double] {
        let coeffs = sections.flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
        guard let setup = vDSP_biquadm_CreateSetupD(coeffs, vDSP_Length(sections.count), 1) else { return [] }
        defer { vDSP_biquadm_DestroySetupD(setup) }
        let input = x.map(Double.init)
        var output = [Double](repeating: 0, count: x.count)
        input.withUnsafeBufferPointer { i in output.withUnsafeMutableBufferPointer { o in
            var ip = i.baseAddress!, op = o.baseAddress!
            vDSP_biquadmD(setup, &ip, 1, &op, 1, vDSP_Length(x.count))
        } }
        return output
    }

    static func biquads(_ x: [some BinaryFloatingPoint], sections: [BiquadCoefficients]) -> [Double] {
        var y = x.map { Double($0) }
        for c in sections {
            var s1 = 0.0, s2 = 0.0
            y.withUnsafeMutableBufferPointer { y in
                for i in 0..<y.count {
                    let v = y[i], out = c.b0 * v + s1
                    s1 = c.b1 * v - c.a1 * out + s2
                    s2 = c.b2 * v - c.a2 * out
                    y[i] = out
                }
            }
        }
        return y
    }

    /// Direct (time-domain) convolution, delayed by `latency` samples.
    static func convolve(_ x: [some BinaryFloatingPoint], _ h: [Double], latency: Int) -> [Double] {
        let x = x.map { Double($0) }
        var y = [Double](repeating: 0, count: x.count)
        x.withUnsafeBufferPointer { x in y.withUnsafeMutableBufferPointer { y in
            for (k, tap) in h.enumerated() where tap != 0 && k + latency < x.count {
                var tap = tap
                let out = y.baseAddress! + k + latency
                vDSP_vsmaD(x.baseAddress!, 1, &tap, out, 1, out, 1, vDSP_Length(x.count - k - latency))
            }
        } }
        return y
    }

    /// The limiter's definition, computed the slow way: each output sample is
    /// scaled by an envelope that follows the lowest gain any sample in the
    /// lookahead window needs, dropping at once and recovering over 60 ms.
    static func limiter(_ l: [Float], _ r: [Float], sampleRate: Double) -> (l: [Double], r: [Double]) {
        let lookahead = Int(sampleRate * 0.005), ceiling = 0.985
        let release = 1 - exp(-1 / (0.060 * sampleRate))
        let gains = zip(l, r).map { min(1, ceiling / max(abs(Double($0)), abs(Double($1)))) }
        var envelope = 1.0
        var outL = [Double](repeating: 0, count: l.count), outR = outL
        for i in 0..<l.count {
            let lowest = gains[max(0, i - lookahead)...i].min()!
            envelope = lowest < envelope ? lowest : envelope + release * (lowest - envelope)
            guard i >= lookahead else { continue }
            outL[i] = Double(l[i - lookahead]) * envelope
            outR[i] = Double(r[i - lookahead]) * envelope
        }
        return (outL, outR)
    }

    static func crossfeed(_ l: [some BinaryFloatingPoint], _ r: [some BinaryFloatingPoint], cutoff: Float, sampleRate: Double)
        -> (l: [Double], r: [Double]) {
        let lp = [EQBand(frequency: cutoff, gain: 0, q: 0.7071, filterType: .lowPass, enabled: true)]
        let cross = pow(10, -9.5 / 20), direct = 1 / (1 + cross * 0.5)
        let lowL = biquads(l, bands: lp, sampleRate: sampleRate)
        let lowR = biquads(r, bands: lp, sampleRate: sampleRate)
        return (zip(l, lowR).map { Double($0) * direct + $1 * cross },
                zip(r, lowL).map { Double($0) * direct + $1 * cross })
    }
}

enum Signals {
    static func sine(_ freq: Double, amplitude: Double, count: Int, sampleRate: Double,
                     phase: Double = 0) -> [Float] {
        (0..<count).map { Float(amplitude * sin(2 * .pi * freq * Double($0) / sampleRate + phase)) }
    }

    /// Exponential sweep, 20 Hz to 20 kHz (or just below Nyquist).
    static func sweep(amplitude: Double, count: Int, sampleRate: Double) -> [Float] {
        let f0 = 20.0, f1 = min(20000, sampleRate * 0.49)
        let k = log(f1 / f0), t = Double(count) / sampleRate
        return (0..<count).map {
            Float(amplitude * sin(2 * .pi * f0 * t / k * (exp(Double($0) / Double(count) * k) - 1)))
        }
    }

    /// Uniform white noise, repeatable for a given seed (xorshift64).
    static func noise(amplitude: Double, count: Int, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> [Float] {
        var s = seed
        return (0..<count).map { _ in
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            return Float(amplitude * (Double(s >> 11) / Double(1 << 52) - 1))
        }
    }

    /// Noise as a stand-in for a dense impulse response.
    static func ir(amplitude: Double, count: Int, seed: UInt64 = 3) -> [Double] {
        noise(amplitude: amplitude, count: count, seed: seed).map(Double.init)
    }

    static func impulse(amplitude: Float = 1, at index: Int = 0, count: Int) -> [Float] {
        var x = [Float](repeating: 0, count: count)
        x[index] = amplitude
        return x
    }
}

enum Metrics {
    static func dB(_ linear: Double) -> Double { linear > 0 ? 20 * log10(linear) : -.infinity }

    static func rms(_ x: some Collection<Double>) -> Double {
        x.isEmpty ? 0 : sqrt(x.reduce(0) { $0 + $1 * $1 } / Double(x.count))
    }

    /// RMS of (a − b) in dBFS over `range`.
    static func residualDB(_ a: [some BinaryFloatingPoint], _ b: [Double], range: Range<Int>? = nil) -> Double {
        let r = range ?? 0..<min(a.count, b.count)
        return dB(rms(r.map { Double(a[$0]) - b[$0] }))
    }

    static func peak(_ x: [Float]) -> Double { Double(x.map(abs).max() ?? 0) }

    /// Highest reconstructed level between samples: windowed-sinc
    /// interpolation (Blackman, ±`half` samples) at `phases` points per
    /// sample. An offline yardstick, not a BS.1770 meter. Skips the edges,
    /// where the window is incomplete.
    static func truePeak(_ x: [some BinaryFloatingPoint], half: Int = 64, phases: Int = 16) -> Double {
        let x = x.map { Double($0) }
        guard x.count > 2 * half else { return x.map(abs).max() ?? 0 }
        var best = x.map(abs).max()!
        var y = [Double](repeating: 0, count: x.count - 2 * half + 1)
        for p in 1..<phases {
            let frac = Double(p) / Double(phases)
            let h = (-half + 1...half).map { k -> Double in
                let t = Double(k) - frac, u = t / Double(half)
                return sin(.pi * t) / (.pi * t) * (0.42 + 0.5 * cos(.pi * u) + 0.08 * cos(2 * .pi * u))
            }
            vDSP_convD(x, 1, h, 1, &y, 1, vDSP_Length(y.count), vDSP_Length(h.count))
            best = max(best, vDSP.maximumMagnitude(y))
        }
        return best
    }

    /// Highest combined gain of a band set on a grid far finer than the
    /// engine's, with every band centre included.
    static func densePeakDB(_ bands: [EQBand], sampleRate: Double) -> Double {
        let c = bands.flatMap { BiquadCoefficients.cascade(for: $0, sampleRate: sampleRate) }
        let grid = (0..<20000).map { 20 * pow(1000, Double($0) / 19999) } + bands.map { Double($0.frequency) }
        return grid.map { f in c.reduce(0) { $0 + $1.magnitudeDB(atFrequency: f, sampleRate: sampleRate) } }.max()!
    }
}

/// EQ settings used for the baseline, so later phases compare like with like.
enum Profiles {
    static func band(_ f: Float, _ g: Float, _ q: Float, _ t: FilterType = .parametric) -> EQBand {
        EQBand(frequency: f, gain: g, q: q, filterType: t, enabled: true)
    }
    static let flat = makeDefaultBands()
    /// Shaped like a typical AutoEQ headphone correction.
    static let headphone = [
        band(105, 5.5, 0.7, .lowShelf), band(38, -1.2, 1.1), band(180, -3.1, 0.6),
        band(620, 1.4, 1.2), band(1350, -2.2, 1.8), band(2900, 4.1, 1.9),
        band(4700, -4.6, 3.2), band(6100, 3.3, 4.5), band(8800, -2.7, 2.4),
        band(10000, -3.0, 0.7, .highShelf),
    ]
    static let fifteenBand = headphone + [
        band(75, 1.1, 2), band(300, 0.8, 1.4), band(2100, -1.3, 3), band(7400, -2.0, 5), band(12500, 1.8, 2),
    ]
    /// Poles crowd z = 1: the hard case for single precision.
    static let lowNarrow = [band(20, 6, 10), band(25, -6, 10), band(32, 6, 8), band(40, -4, 8)]
    static let all: [(name: String, bands: [EQBand])] = [
        ("Flat 10-band", flat), ("Headphone 10-band", headphone),
        ("15-band", fifteenBand), ("Low narrow Q", lowNarrow),
    ]
    static let rates: [Double] = [44100, 48000, 88200, 96000, 176400, 192000, 384000]
}
