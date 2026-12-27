import Foundation

// MARK: - Filter design
//
// The usual (RBJ) filter formulas squeeze the response near half the sample
// rate, so the same band sounds different at 44.1 and 192 kHz: a 16 kHz bell
// differs by over 2 dB at the top of the audible range. With a reference rate
// set, a band means "what these numbers give at that rate", and other rates
// get coefficients fitted to that response.

struct FilterDesign: Equatable {
    /// The rate the filters run at.
    var sampleRate: Double = 48000
    /// The rate the band parameters were chosen at; nil = whatever
    /// `sampleRate` is (native, how every version up to 2.3 works).
    var referenceRate: Double?

    /// Reference rates a preset may ask for.
    static let supportedReferenceRates: [Double] = [48000]
    /// For new curves, and for profiles that don't say what they are meant for.
    static let defaultReferenceRate = 48000.0

    /// The coefficients the audio engine runs for a band, and the graph shows.
    func sections(for band: EQBand) -> [BiquadCoefficients] {
        guard let referenceRate, referenceRate != sampleRate, band.enabled else {
            return BiquadCoefficients.cascade(for: band, sampleRate: sampleRate)
        }
        return ReferenceFit.fit(band, sampleRate: sampleRate, referenceRate: referenceRate).sections
    }

    /// One after another; a disabled band is a section that does nothing.
    func sections(for bands: [EQBand]) -> [BiquadCoefficients] {
        bands.flatMap(sections(for:))
    }

    /// How closely the running filters follow the reference response.
    struct Accuracy: Equatable {
        var maxErrorDB = 0.0
        var rmsErrorDB = 0.0
        /// Bands that could not be fitted and run their native design.
        var fallbacks = 0
    }

    /// Compares the whole cascade from 20 Hz to 18 kHz (or 90% of the lower
    /// Nyquist frequency). Points over 40 dB below the curve's top don't count.
    /// nil when nothing is fitted.
    func accuracy(for bands: [EQBand]) -> Accuracy? {
        guard let referenceRate, referenceRate != sampleRate else { return nil }
        let actual = sections(for: bands)
        let target = FilterDesign(sampleRate: referenceRate).sections(for: bands)
        let top = min(18000, 0.45 * min(sampleRate, referenceRate))
        let points = (0..<300).map { i -> (target: Double, error: Double) in
            let f = 20 * pow(top / 20, Double(i) / 299)
            let want = target.magnitudeDB(atFrequency: f, sampleRate: referenceRate)
            return (want, actual.magnitudeDB(atFrequency: f, sampleRate: sampleRate) - want)
        }
        let floor = points.map(\.target).max()! - 40
        let errors = points.filter { $0.target >= floor }.map(\.error)
        return Accuracy(
            maxErrorDB: errors.map(abs).max()!,
            rmsErrorDB: sqrt(errors.reduce(0) { $0 + $1 * $1 } / Double(errors.count)),
            fallbacks: bands.filter {
                $0.enabled && ReferenceFit.fit($0, sampleRate: sampleRate, referenceRate: referenceRate).fellBack
            }.count)
    }
}

extension [BiquadCoefficients] {
    /// Combined magnitude of a cascade.
    func magnitudeDB(atFrequency freq: Double, sampleRate: Double) -> Double {
        reduce(0) { $0 + $1.magnitudeDB(atFrequency: freq, sampleRate: sampleRate) }
    }
}

// MARK: - Fitting
//
// Each biquad section is replaced by one biquad section, so a fitted band costs
// no more to run and live edits still glide. The search runs in the bilinear
// s-plane, where H(s) = (n2 s² + n1 s + n0) / (s² + (w/q) s + w²): any positive
// w and q is stable, and non-negative n keep the filter minimum phase, so its
// phase follows from its magnitude. Never call this from the IO thread.

enum ReferenceFit {
    struct Result {
        var sections: [BiquadCoefficients]
        var fellBack = false
    }

    private struct Key: Hashable {
        var type: FilterType, frequency: Float, gain: Float, q: Float
        var sampleRate: Double, referenceRate: Double
    }
    private static var cache: [Key: Result] = [:]
    private static let lock = NSLock()

    /// Fitted sections for an enabled band. Cached: the engine, the graph and
    /// the headroom estimate all ask for the same ones.
    static func fit(_ band: EQBand, sampleRate: Double, referenceRate: Double) -> Result {
        let key = Key(type: band.filterType, frequency: band.frequency, gain: band.gain, q: band.q,
                      sampleRate: sampleRate, referenceRate: referenceRate)
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        let native = BiquadCoefficients.cascade(for: band, sampleRate: sampleRate)
        let reference = BiquadCoefficients.cascade(for: band, sampleRate: referenceRate)
        var result = Result(sections: [])
        for (n, r) in zip(native, reference) {
            let fitted = fitSection(native: n, sampleRate: sampleRate, reference: r, referenceRate: referenceRate)
            result.sections.append(fitted ?? n)
            if fitted == nil { result.fellBack = true }
        }
        // A drag adds one entry per step; dropping them all now and then is
        // cheap, as refitting a preset takes a few milliseconds.
        if cache.count >= 2048 { cache.removeAll() }
        cache[key] = result
        return result
    }

    /// Damped least squares (Levenberg–Marquardt) on the dB error, starting
    /// from the native design. nil if the outcome is unusable.
    private static func fitSection(native: BiquadCoefficients, sampleRate fs: Double,
                                   reference: BiquadCoefficients, referenceRate: Double) -> BiquadCoefficients? {
        // Native design in the s-plane, scaled so its poles sit at w = 1.
        let den = (1 + native.a1 + native.a2, 2 * (1 - native.a2), 1 - native.a1 + native.a2)
        let w0 = sqrt(den.0 / den.2)
        var n0 = (native.b0 + native.b1 + native.b2) / den.2 / (w0 * w0)
        var n1 = 2 * (native.b0 - native.b2) / den.2 / w0
        var n2 = (native.b0 - native.b1 + native.b2) / den.2
        guard w0.isFinite, w0 > 0, den.1 > 0, n0.isFinite, n1.isFinite, n2.isFinite else { return nil }

        // Zeros at 0 Hz (high pass, band pass) and on the unit circle (notch)
        // define the filter and stay put. Those at Nyquist (low pass) are an
        // artefact of the sample rate and are free to move.
        let tiny = 1e-6
        let free: [Int]     // indices into p: ln w, ln q, n2, n1, n0
        var notchRatio: Double?
        if abs(n0) < tiny {
            n0 = 0
            if abs(n1) < tiny { n1 = 0; free = [0, 1, 2] }
            else if abs(n2) < tiny { n2 = 0; free = [0, 1, 3] }
            else { free = [0, 1, 2, 3] }
        } else if abs(n1) < tiny, abs(n2) > tiny {
            n1 = 0
            // The notch must stay at its frequency, not where rounding put it.
            notchRatio = n0 / n2
            free = [0, 1, 2]
        } else {
            free = [0, 1, 2, 3, 4]
            n1 = max(n1, 1e-2)      // at exactly 0 the search has no slope to follow
            n2 = max(n2, 1e-3)
        }
        var p = [0, log(w0 * den.2 / den.1), n2, n1, n0]

        // Target: the reference response up to 20 kHz or just under Nyquist.
        let top = min(20000, 0.45 * min(fs, referenceRate))
        var freqs = (0..<160).map { 10 * pow(top / 10, Double($0) / 159) }
        // Extra points where the section bends most: around its poles.
        let poleHz = atan(w0) * fs / .pi, width = min(1, den.1 / den.2 / w0)
        freqs += (-8...8).map { poleHz * pow(2, Double($0) / 8 * width) }.filter { $0 > 10 && $0 < top }
        var target = freqs.map { reference.magnitudeDB(atFrequency: $0, sampleRate: referenceRate) }
        // Deep in a stop band, a dB more or less is inaudible.
        var weight = target.map { min(1, pow(10, ($0 + 20) / 20)) }
        let audible = freqs.count
        // Above that there is no reference to follow. Lightly ask for the level
        // it ended at, so the filter cannot do anything wild up there.
        if fs / 2 > top * 1.2 {
            let end = max(-40, reference.magnitudeDB(atFrequency: referenceRate * 0.4999, sampleRate: referenceRate))
            for k in 1...12 {
                freqs.append(top * pow(fs * 0.499 / top, Double(k) / 12))
                target.append(end)
                weight.append(0.02)
            }
        }
        let x = freqs.map { pow(tan(.pi * $0 / fs) / w0, 2) }

        func errors(_ p: [Double]) -> [Double] {
            let w2 = exp(2 * p[0]), b2 = exp(2 * (p[0] - p[1]))
            return x.indices.map { i in
                let x = x[i]
                let num = (p[4] - p[2] * x) * (p[4] - p[2] * x) + p[3] * p[3] * x
                let den = (w2 - x) * (w2 - x) + b2 * x
                return weight[i] * (max(-120, 10 * log10(max(num / den, 1e-300))) - target[i])
            }
        }
        func moved(_ p: [Double], by step: [Double]) -> [Double] {
            var q = p
            for (k, i) in free.enumerated() { q[i] += min(max(step[k], -1), 1) }
            q[2] = max(q[2], 0)
            q[3] = abs(q[3])
            q[4] = notchRatio.map { q[2] * $0 } ?? max(q[4], 0)
            return q
        }
        func sum(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

        var e = errors(p), cost = sum(e, e), damping = 1e-2
        for _ in 0..<80 where cost > 1e-9 && damping < 1e10 {
            let slopes = free.indices.map { k -> [Double] in
                var step = [Double](repeating: 0, count: free.count)
                step[k] = max(1e-6 * abs(p[free[k]]), 1e-6)
                return zip(errors(moved(p, by: step)), e).map { ($0 - $1) / step[k] }
            }
            var m = slopes.map { a in slopes.map { sum(a, $0) } }
            for k in free.indices { m[k][k] = m[k][k] * (1 + damping) + 1e-15 }
            let candidate = moved(p, by: solve(m, slopes.map { -sum($0, e) }))
            let newErrors = errors(candidate), newCost = sum(newErrors, newErrors)
            if newCost < cost {
                let settled = cost - newCost < 1e-6 * cost
                (p, e, cost) = (candidate, newErrors, newCost)
                damping = max(damping / 6, 1e-10)
                if settled { break }
            } else {
                damping *= 8
            }
        }

        let w = exp(p[0]) * w0, d0 = w * w, d1 = w * exp(-p[1])
        let m0 = p[4] * w0 * w0, m1 = p[3] * w0, m2 = p[2], a0 = 1 + d1 + d0
        let c = BiquadCoefficients(b0: (m2 + m1 + m0) / a0, b1: 2 * (m0 - m2) / a0, b2: (m2 - m1 + m0) / a0,
                                   a1: 2 * (d0 - 1) / a0, a2: (1 - d1 + d0) / a0)
        guard c.isFiniteAndStable else { return nil }

        // Judge the coefficients themselves. They must beat the native design.
        // Above the audible range a steep cut may swing up a little (2 dB for
        // −12 dB at 16 kHz); much more would waste headroom on nothing.
        func worst(_ c: BiquadCoefficients) -> Double {
            (0..<audible).map { weight[$0] * abs(c.magnitudeDB(atFrequency: freqs[$0], sampleRate: fs) - target[$0]) }.max()!
        }
        let nativeError = worst(native)
        if nativeError < 0.001 { return native }
        let ultrasonic = freqs[audible...].map { c.magnitudeDB(atFrequency: $0, sampleRate: fs) }.max() ?? -.infinity
        guard worst(c) <= nativeError, ultrasonic <= max(0, target.max()!) + 3 else { return nil }
        return c
    }

    /// Gaussian elimination with pivoting; zeros if there is no solution.
    private static func solve(_ matrix: [[Double]], _ right: [Double]) -> [Double] {
        var m = matrix, v = right
        let n = v.count
        for i in 0..<n {
            let pivot = (i..<n).max { abs(m[$0][i]) < abs(m[$1][i]) }!
            m.swapAt(i, pivot)
            v.swapAt(i, pivot)
            guard abs(m[i][i]) > 1e-300 else { return [Double](repeating: 0, count: n) }
            for j in (i + 1)..<n {
                let f = m[j][i] / m[i][i]
                for k in i..<n { m[j][k] -= f * m[i][k] }
                v[j] -= f * v[i]
            }
        }
        for i in (0..<n).reversed() {
            for k in (i + 1)..<n { v[i] -= m[i][k] * v[k] }
            v[i] /= m[i][i]
        }
        return v
    }
}

extension BiquadCoefficients {
    var isFiniteAndStable: Bool {
        [b0, b1, b2, a1, a2].allSatisfy(\.isFinite) && abs(a2) < 1 && abs(a1) < 1 + a2
    }
}
