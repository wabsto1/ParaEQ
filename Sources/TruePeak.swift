import Accelerate
import Foundation

// MARK: - True-peak estimate
//
// A DAC draws a smooth curve through the samples, and that curve can rise above
// all of them. This finds how high it gets: a 96-tap windowed-sinc filter fills
// in three points between every two samples, and a parabola through each crest
// finds its top. Accurate up to about 0.45 × the sample rate; closer to Nyquist
// it reads low, as a DAC's own filter does. Not a certified BS.1770 meter.

final class TruePeakEstimator {
    private static let taps = 96
    /// Peaks come out this many samples after the audio they belong to.
    static let delay = taps / 2
    /// Audio is worked on in pieces of at most this many frames.
    static let maxFrames = 512

    /// One per point between samples (at 1/4, 1/2 and 3/4), back to back.
    private let filters: UnsafeMutablePointer<Double>
    private var left, right: Channel

    private struct Channel {
        /// The last `taps - 1` samples, then the new ones.
        let history: UnsafeMutablePointer<Double>
        /// Points at 1/4, 1/2 and 3/4; element 0 is the previous piece's last.
        let quarter, half, threeQuarter: UnsafeMutablePointer<Double>

        init() {
            func zeros(_ n: Int) -> UnsafeMutablePointer<Double> {
                let p = UnsafeMutablePointer<Double>.allocate(capacity: n)
                p.initialize(repeating: 0, count: n)
                return p
            }
            history = zeros(taps - 1 + maxFrames)
            quarter = zeros(maxFrames + 1)
            half = zeros(maxFrames + 1)
            threeQuarter = zeros(maxFrames + 1)
        }

        func deallocate() {
            for p in [history, quarter, half, threeQuarter] { p.deallocate() }
        }
    }

    init() {
        filters = .allocate(capacity: 3 * Self.taps)
        for phase in 1...3 {
            let h = Self.interpolator(at: Double(phase) / 4)
            (filters + (phase - 1) * Self.taps).initialize(from: h, count: Self.taps)
        }
        left = Channel()
        right = Channel()
    }

    deinit {
        filters.deallocate()
        left.deallocate()
        right.deallocate()
    }

    /// Kaiser-windowed sinc giving the value `fraction` of a sample after the
    /// tap at `delay - 1`.
    private static func interpolator(at fraction: Double) -> [Double] {
        func bessel(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0
            for k in 1...30 { term *= x * x / Double(4 * k * k); sum += term }
            return sum
        }
        let beta = 5.0
        let h = (0..<taps).map { k -> Double in
            let t = Double(k - (delay - 1)) - fraction, u = t / Double(delay)
            return sin(.pi * t) / (.pi * t) * bessel(beta * sqrt(1 - u * u)) / bessel(beta)
        }
        let sum = h.reduce(0, +)
        return h.map { $0 / sum }
    }

    /// Set `peaks[i]` to the highest level around sample `i - delay`: from about
    /// half a sample before it to half a sample after, of the louder channel.
    /// At most `maxFrames`. Input must be finite. Realtime-safe.
    func process(l: UnsafePointer<Double>, r: UnsafePointer<Double>, frames: Int,
                 into peaks: UnsafeMutablePointer<Double>) {
        vDSP_vclrD(peaks, 1, vDSP_Length(frames))
        add(left, l, frames, peaks)
        add(right, r, frames, peaks)
    }

    private func add(_ c: Channel, _ x: UnsafePointer<Double>, _ frames: Int,
                     _ peaks: UnsafeMutablePointer<Double>) {
        let old = Self.taps - 1
        (c.history + old).update(from: x, count: frames)
        let n = vDSP_Length(frames), taps = vDSP_Length(Self.taps)
        vDSP_convD(c.history, 1, filters, 1, c.quarter + 1, 1, n, taps)
        vDSP_convD(c.history, 1, filters + Self.taps, 1, c.half + 1, 1, n, taps)
        vDSP_convD(c.history, 1, filters + 2 * Self.taps, 1, c.threeQuarter + 1, 1, n, taps)
        let samples = c.history + Self.delay - 1
        for i in 0..<frames {
            let s0 = c.half[i], s1 = c.threeQuarter[i], s2 = samples[i]
            let s3 = c.quarter[i + 1], s4 = c.half[i + 1], s5 = c.threeQuarter[i + 1]
            peaks[i] = max(peaks[i], max(max(Self.crest(s0, s1, s2), Self.crest(s1, s2, s3)),
                                         max(Self.crest(s2, s3, s4), Self.crest(s3, s4, s5))))
        }
        c.half[0] = c.half[frames]
        c.threeQuarter[0] = c.threeQuarter[frames]
        c.history.update(from: c.history + frames, count: old)
    }

    /// Size of the middle point, or of the parabola's top if that is nearest
    /// to the middle point.
    @inline(__always)
    private static func crest(_ a: Double, _ b: Double, _ c: Double) -> Double {
        let bend = 2 * b - a - c, tilt = c - a
        return b * bend > 0 && abs(tilt) <= abs(bend) ? abs(b) + tilt * tilt / (8 * abs(bend)) : abs(b)
    }
}

// MARK: - True-peak limiter
//
// Keeps the curve between the samples under a ceiling, not just the samples.
// Turning the level down abruptly would itself create new peaks between
// samples, so the gain moves smoothly: the lowest gain needed nearby is held,
// released slowly, then averaged over exactly the time it is held. The average
// has therefore reached that gain when the peak comes out. Both channels share
// it. Below the ceiling the gain is exactly 1.

final class TruePeakLimiter {
    static let defaultCeilingDB: Float = -1
    static let ceilingRange: ClosedRange<Float> = -6...0

    /// Highest level to let through, linear. May change between calls.
    var ceiling: Double
    /// Samples from input to output: 5 ms like `Limiter` at 44.1 kHz and up,
    /// slightly more at rates too low for the estimator to fit into that.
    let latency: Int
    /// During the last `process` call: the lowest gain, and the highest true
    /// peak going in and coming out.
    private(set) var lowestGain = 1.0, inputPeak = 0.0, outputPeak = 0.0

    /// The gain is held this many samples longer on both sides of a peak.
    private static let margin = 4
    /// Gains are summed as integers, so the averages never drift and full gain
    /// is exactly 1.
    private static let unit = Double(1 << 36)

    private let input = TruePeakEstimator(), output = TruePeakEstimator()
    private let peaks, delayL, delayR: UnsafeMutablePointer<Double>
    private var delayIndex = 0
    private var needed: SlidingMinimum
    private var envelope = 1.0
    private let releaseCoef: Double
    private var first, second: MovingSum
    private let fullSum: Double

    init(sampleRate: Double, ceiling: Double, releaseMs: Double = 60) {
        self.ceiling = ceiling
        releaseCoef = 1 - exp(-1 / (releaseMs / 1000 * sampleRate))
        let average = max(16, Int(sampleRate * 0.005) - TruePeakEstimator.delay - Self.margin + 1)
        latency = TruePeakEstimator.delay + average - 1 + Self.margin
        needed = SlidingMinimum(window: average + 2 * Self.margin)
        // Two averages in a row weight the middle most, like a triangle.
        let a = (average + 1) / 2, b = average + 1 - a
        first = MovingSum(length: a, filledWith: Int(Self.unit))
        second = MovingSum(length: b, filledWith: Int(Self.unit) * a)
        fullSum = Double(Int(Self.unit) * a * b)
        peaks = .allocate(capacity: TruePeakEstimator.maxFrames)
        peaks.initialize(repeating: 0, count: TruePeakEstimator.maxFrames)
        delayL = .allocate(capacity: latency)
        delayL.initialize(repeating: 0, count: latency)
        delayR = .allocate(capacity: latency)
        delayR.initialize(repeating: 0, count: latency)
    }

    deinit {
        needed.deallocate()
        first.deallocate()
        second.deallocate()
        for p in [peaks, delayL, delayR] { p.deallocate() }
    }

    /// Process planar stereo in place. Realtime-safe.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>, frames: Int) {
        lowestGain = 1
        inputPeak = 0
        outputPeak = 0
        var done = 0
        while done < frames {
            let n = min(frames - done, TruePeakEstimator.maxFrames)
            limit(l + done, r + done, n)
            output.process(l: l + done, r: r + done, frames: n, into: peaks)
            outputPeak = max(outputPeak, samplePeak(peaks, n))
            done += n
        }
    }

    private func limit(_ l: UnsafeMutablePointer<Double>, _ r: UnsafeMutablePointer<Double>, _ frames: Int) {
        // One bad sample would spoil the estimate for all its neighbours.
        for i in 0..<frames {
            if !l[i].isFinite { l[i] = 0 }
            if !r[i].isFinite { r[i] = 0 }
        }
        input.process(l: l, r: r, frames: frames, into: peaks)
        for i in 0..<frames {
            let peak = peaks[i]
            inputPeak = max(inputPeak, peak)
            let held = needed.push(peak > ceiling ? ceiling / peak : 1)
            envelope = held < envelope ? held : envelope + releaseCoef * (held - envelope)
            let sum = second.push(first.push(Int((envelope * Self.unit).rounded())))
            let gain = Double(sum) / fullSum
            lowestGain = min(lowestGain, gain)

            let outL = delayL[delayIndex] * gain, outR = delayR[delayIndex] * gain
            delayL[delayIndex] = l[i]
            delayR[delayIndex] = r[i]
            l[i] = outL
            r[i] = outR
            delayIndex += 1
            if delayIndex == latency { delayIndex = 0 }
        }
    }
}

/// Sum of the last `length` integers. The owner must call `deallocate`.
private struct MovingSum {
    private let ring: UnsafeMutablePointer<Int>
    private let length: Int
    private var index = 0, sum: Int

    init(length: Int, filledWith value: Int) {
        self.length = length
        ring = .allocate(capacity: length)
        ring.initialize(repeating: value, count: length)
        sum = value * length
    }

    func deallocate() { ring.deallocate() }

    mutating func push(_ value: Int) -> Int {
        sum += value - ring[index]
        ring[index] = value
        index += 1
        if index == length { index = 0 }
        return sum
    }
}
