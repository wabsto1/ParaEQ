import Accelerate
import Foundation

// MARK: - Headroom policy and output protection

/// How the gain in front of the EQ makes room for its boosts.
enum HeadroomMode: String, CaseIterable, Identifiable {
    /// The user's own preamp setting.
    case manual
    /// A fixed preamp calculated from the active response.
    case auto
    /// Full level until the music would clip, then lowered and held there.
    case adaptive

    var id: String { rawValue }
    var name: String {
        switch self {
        case .manual: "Manual"
        case .auto: "Auto"
        case .adaptive: "Adaptive"
        }
    }
}

/// What happens to peaks that are too high anyway. Applies during bypass too.
enum OutputProtection: String, CaseIterable, Identifiable {
    /// Lookahead limiter: turns the level down around the peak, 5 ms latency.
    case limiter
    /// Also keeps the curve between samples under an adjustable ceiling.
    case truePeak
    /// No processing and no latency. Peaks over full scale are cut off, which
    /// distorts; that is a last resort, not a kind of limiting.
    case none

    var id: String { rawValue }
    var name: String {
        switch self {
        case .limiter: "Limiter"
        case .truePeak: "True Peak"
        case .none: "Off"
        }
    }
}

// MARK: - Whole-chain gain estimate
//
// The largest factor by which the tonal stages can raise the level of a sine
// wave: at each frequency, both input channels at full scale with whatever
// phases add up worst, and the louder output channel. In matrix terms, the
// largest induced ∞-norm of the 2×2 stereo transfer matrix over frequency.
// Volume and balance only attenuate, so they are left out, as is per-app gain.
//
// This is an estimate for music, not a guarantee: a waveform built to line up
// with the impulse response can peak higher than any sine.

enum Headroom {
    static func peakGainDB(bands: [EQBand], bandsB: [EQBand], channelMode: ChannelMode,
                           crossfeed: CrossfeedMode, fir: FIRMagnitude?, design: FilterDesign) -> Double {
        let fs = design.sampleRate
        let independent = channelMode != .linked
        let sectionsA = design.sections(for: bands.filter(\.enabled))
        let sectionsB = independent ? design.sections(for: bandsB.filter(\.enabled)) : []
        let xfeed = crossfeed == .off ? nil : Crossfeed.parameters(mode: crossfeed, sampleRate: fs)

        // 0 Hz, where low shelves peak, even spacing, and a cluster around
        // every band: a Q 30 bell is narrower than the even grid.
        var freqs = [0] + FrequencyGrid(sampleRate: fs).frequencies
        for band in independent ? bands + bandsB : bands where band.enabled {
            let octaves = min(1, 1 / Double(max(band.q, 0.1)))
            freqs += (-8...8).map { Double(band.frequency) * pow(2, Double($0) / 8 * octaves) }
                .filter { $0 < fs / 2 }
        }
        let peak = freqs.reduce(0.0) { peak, f in
            let z = Complex(angle: -2 * .pi * f / fs)
            let a = response(sectionsA, z), b = independent ? response(sectionsB, z) : a
            // How much each EQ output can carry with both inputs at full scale.
            var left = a.magnitude, right = b.magnitude
            if channelMode == .midSide {
                left = ((a + b).magnitude + (a - b).magnitude) / 2
                right = left
            }
            if let fir {
                left *= fir.left(at: f)
                right *= fir.right(at: f)
            }
            if let xfeed {
                let cross = xfeed.crossGain * response([xfeed.lowPass], z).magnitude
                (left, right) = (left * xfeed.directGain + right * cross, right * xfeed.directGain + left * cross)
            }
            return max(peak, left, right)
        }
        return peak > 0 ? 20 * log10(peak) : -120
    }

    private static func response(_ sections: [BiquadCoefficients], _ z: Complex) -> Complex {
        let z2 = z * z
        return sections.reduce(Complex(re: 1, im: 0)) { h, c in
            h * (Complex(re: c.b0, im: 0) + z * c.b1 + z2 * c.b2)
                / (Complex(re: 1, im: 0) + z * c.a1 + z2 * c.a2)
        }
    }
}

private struct Complex {
    var re: Double, im: Double
    init(re: Double, im: Double) { self.re = re; self.im = im }
    init(angle: Double) { re = cos(angle); im = sin(angle) }
    var magnitude: Double { (re * re + im * im).squareRoot() }
    static func + (a: Complex, b: Complex) -> Complex { Complex(re: a.re + b.re, im: a.im + b.im) }
    static func - (a: Complex, b: Complex) -> Complex { Complex(re: a.re - b.re, im: a.im - b.im) }
    static func * (a: Complex, k: Double) -> Complex { Complex(re: a.re * k, im: a.im * k) }
    static func * (a: Complex, b: Complex) -> Complex {
        Complex(re: a.re * b.re - a.im * b.im, im: a.re * b.im + a.im * b.re)
    }
    static func / (a: Complex, b: Complex) -> Complex {
        let d = b.re * b.re + b.im * b.im
        return Complex(re: (a.re * b.re + a.im * b.im) / d, im: (a.im * b.re - a.re * b.im) / d)
    }
}

/// Log-spaced frequencies from 5 Hz to just under Nyquist.
struct FrequencyGrid {
    static let count = 600
    private static let lowest = 5.0
    private let span: Double

    init(sampleRate: Double) { span = log(sampleRate * 0.4999 / Self.lowest) }

    var frequencies: [Double] {
        (0..<Self.count).map { Self.lowest * exp(span * Double($0) / Double(Self.count - 1)) }
    }
    func nearestIndex(to frequency: Double) -> Int {
        let i = log(max(frequency, Self.lowest) / Self.lowest) / span * Double(Self.count - 1)
        return min(max(Int(i.rounded()), 0), Self.count - 1)
    }
}

/// The FIR stage's gain, as the highest value around each grid frequency.
/// Room responses have peaks far narrower than the grid, so sampling it at the
/// grid's points would miss them.
struct FIRMagnitude {
    private let grid: FrequencyGrid
    private let channels: [[Double]]

    init(impulseResponses irs: [[Double]], sampleRate: Double) {
        let grid = FrequencyGrid(sampleRate: sampleRate)
        self.grid = grid
        let centres = grid.frequencies
        channels = irs.prefix(2).map { taps in
            let (bins, spacing) = Self.magnitudes(taps, sampleRate: sampleRate)
            // The bins either side of the grid frequency, and at higher
            // frequencies every bin that is closest to it.
            var cells = centres.map { f -> Double in
                let k = min(Int(f / spacing), bins.count - 2)
                return max(bins[k], bins[k + 1])
            }
            for (k, m) in bins.enumerated() {
                let i = grid.nearestIndex(to: Double(k) * spacing)
                cells[i] = max(cells[i], m)
            }
            return cells
        }
    }

    func left(at frequency: Double) -> Double { channels[0][grid.nearestIndex(to: frequency)] }
    func right(at frequency: Double) -> Double { channels[channels.count - 1][grid.nearestIndex(to: frequency)] }

    /// |H| at evenly spaced frequencies from 0 to Nyquist.
    private static func magnitudes(_ taps: [Double], sampleRate: Double) -> (bins: [Double], spacing: Double) {
        // At least four times the length: the highest point between two bins
        // is then at most 0.3 dB above them, and usually far less.
        var logN = 10
        while 1 << logN < taps.count * 4 { logN += 1 }
        let n = 1 << logN, half = n / 2
        guard let setup = vDSP_create_fftsetupD(vDSP_Length(logN), FFTRadix(kFFTRadix2)) else {
            // Out of memory: the sum of all taps' sizes is a safe upper bound.
            let bound = taps.reduce(0) { $0 + abs($1) }
            return ([bound, bound], sampleRate / 2)
        }
        defer { vDSP_destroy_fftsetupD(setup) }
        var re = [Double](repeating: 0, count: half), im = re
        for (i, x) in taps.enumerated() {
            if i % 2 == 0 { re[i / 2] = x } else { im[i / 2] = x }
        }
        var bins = [Double](repeating: 0, count: half + 1)
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var split = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            vDSP_fft_zripD(setup, &split, 1, vDSP_Length(logN), FFTDirection(FFT_FORWARD))
            // vDSP doubles the result, and packs Nyquist into bin 0.
            for k in 1..<half { bins[k] = (r[k] * r[k] + i[k] * i[k]).squareRoot() / 2 }
            bins[0] = abs(r[0]) / 2
            bins[half] = abs(i[0]) / 2
        } }
        return (bins, sampleRate / Double(n))
    }
}

// MARK: - Adaptive headroom

/// Lowers the level when a peak would exceed the ceiling, and holds it there.
/// Recovering by itself would turn loud and quiet passages up and down, so only
/// `reset` raises it. Render-thread state; nothing allocates.
struct AdaptiveTrim {
    /// Steps of half a dB: a slowly growing peak then costs a few small
    /// changes rather than one per wave.
    static let stepDB = 0.5
    static let lowestDB = -24.0
    /// Slow enough to be heard as turning down the volume, not as a dip. The
    /// output protection covers the peaks until then.
    static let rampSeconds = 0.1

    /// The level being held.
    private(set) var gain: Double
    private var ramp: GainRamp
    private let resetFrames: Int

    init(gain: Double, sampleRate: Double) {
        self.gain = gain
        resetFrames = max(1, Int(sampleRate * GainRamp.seconds))
        ramp = GainRamp(gain, sampleRate: sampleRate, seconds: Self.rampSeconds)
    }

    /// As fast as the preamp, which may be taking over this gain.
    mutating func reset(to gain: Double) {
        self.gain = gain
        ramp.setTarget(gain, frames: resetFrames)
    }

    /// With a ceiling of 0 it stops watching, but still finishes its ramp.
    mutating func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>,
                          frames: Int, ceiling: Double) {
        if ceiling > 0 {
            let peak = max(samplePeak(l, frames), samplePeak(r, frames))
            if peak * gain > ceiling, peak.isFinite {
                let steps = (20 * log10(ceiling / peak) / Self.stepDB).rounded(.down)
                gain = min(gain, pow(10, max(steps * Self.stepDB, Self.lowestDB) / 20))
                ramp.setTarget(gain)
            }
        }
        ramp.multiply(l, frames: frames)
        ramp.multiply(r, frames: frames)
        ramp.advance(frames)
    }
}

/// Largest absolute sample; NaN is ignored.
func samplePeak(_ x: UnsafePointer<Double>, _ frames: Int) -> Double {
    var peak = 0.0
    for i in 0..<frames {
        let a = abs(x[i])
        if a > peak { peak = a }
    }
    return peak
}
