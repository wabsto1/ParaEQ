import XCTest
@testable import ParaEQ

private enum Material {
    static let count = 24000

    static func sine(_ f: Double, _ amplitude: Double, _ phase: Double = 0) -> [Double] {
        (0..<count).map { amplitude * sin(2 * .pi * f * Double($0) + phase) }
    }

    /// Everything above `cutoff` × the sample rate removed.
    static func lowPass(_ x: [Double], _ cutoff: Double) -> [Double] {
        let half = 200
        let h = (-half...half).map { k -> Double in
            let t = Double(k), u = .pi * t / Double(half)
            return (k == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * t) / (.pi * t)) * (0.42 + 0.5 * cos(u) + 0.08 * cos(2 * u))
        }
        return Array(ReferenceDSP.convolve(x + [Double](repeating: 0, count: half), h, latency: 0)[half...])
    }

    /// Sharp transients: solid blocks, one flipping every sample, and a comb.
    static let impulses: [Double] = {
        var x = [Double](repeating: 0, count: count)
        for i in 0..<20 { x[8000 + i] = 1.5; x[12000 + i] = i % 2 == 0 ? 1.5 : -1.5 }
        for i in stride(from: 15000, to: 20000, by: 7) { x[i] = 1.8 }
        return x
    }()

    /// Name, samples (frequencies relative to the sample rate).
    static let all: [(String, [Double])] = {
        let noise = Signals.noise(amplitude: 2, count: count).map(Double.init)
        let square = sine(0.0123, 1).map { $0 > 0 ? 1.3 : -1.3 }
        let tones = zip(zip(sine(0.21, 0.5, 1), sine(0.33, 0.6)), sine(0.40, 0.7, 2)).map { $0.0 + $0.1 + $1 }
        let bursts = sine(0.25, 1.4, .pi / 4).enumerated().map { ($0.offset / 800) % 3 == 0 ? $0.element : 0.05 * $0.element }
        return [("quarter-rate sine", sine(0.25, 1.4, .pi / 4)), ("sine 0.4", sine(0.4, 1.4)), ("multitone", tones),
                ("bursts", bursts), ("impulses", impulses), ("square", square), ("noise", noise),
                ("band-limited noise", lowPass(noise, 0.44)), ("band-limited impulses", lowPass(impulses, 0.44))]
    }()
}

final class TruePeakEstimatorTests: XCTestCase {
    private func estimate(_ l: [Double], _ r: [Double]? = nil, blocks: [Int] = [512]) -> [Double] {
        let e = TruePeakEstimator(), r = r ?? l
        var out = [Double](repeating: 0, count: l.count), pos = 0, k = 0
        while pos < l.count {
            let n = min(blocks[k % blocks.count], l.count - pos)
            l.withUnsafeBufferPointer { l in r.withUnsafeBufferPointer { r in out.withUnsafeMutableBufferPointer { o in
                e.process(l: l.baseAddress! + pos, r: r.baseAddress! + pos, frames: n, into: o.baseAddress! + pos)
            } } }
            pos += n; k += 1
        }
        return out
    }

    /// Sines have a known peak, whatever the phase the samples hit.
    func testSinesAgainstTheirKnownPeak() {
        for f in [0.001, 0.05, 0.1, 0.2, 0.25, 0.3, 0.35, 0.4, 0.42, 0.44, 0.45] {
            for phase in stride(from: 0, to: Double.pi, by: .pi / 8) {
                let n = 3000
                let x = (0..<n).map { sin(2 * .pi * f * Double($0) + phase) }
                let y = estimate(x)[500...].max()!
                XCTAssertEqual(Metrics.dB(y), 0, accuracy: 0.05, "\(f) phase \(phase)")
            }
        }
    }

    /// Samples of this sine never exceed −3 dB.
    func testFindsPeaksTheSamplesHide() {
        let x = Material.sine(0.25, 1, .pi / 4)
        XCTAssertEqual(Metrics.dB(x.max()!), -3.01, accuracy: 0.01)
        XCTAssertEqual(Metrics.dB(estimate(x)[500...].max()!), 0, accuracy: 0.02)
    }

    /// The reference interpolates with other filters at 32 points per sample.
    func testAgainstTheReference() {
        // Silence around it, as the reference skips the edges.
        let pad = [Double](repeating: 0, count: 200)
        for (name, x) in Material.all.map({ ($0.0, pad + $0.1 + pad) }) {
            let error = Metrics.dB(estimate(x).max()! / Metrics.truePeak(x, phases: 32))
            XCTAssertEqual(error, 0, accuracy: name.hasPrefix("band") ? 0.02 : 0.1, name)
        }
    }

    func testTimingChannelsAndBlockSizes() {
        let hit = Signals.impulse(at: 300, count: 1000).map(Double.init), silence = [Double](repeating: 0, count: 1000)
        for (l, r) in [(hit, silence), (silence, hit)] {
            let y = estimate(l, r)
            XCTAssertEqual(y.firstIndex(of: y.max()!), 300 + TruePeakEstimator.delay)
        }
        let x = Array(Material.all[6].1[..<5000])
        let whole = estimate(x), split = estimate(x, blocks: [1, 7, 512, 64])
        for (a, b) in zip(whole, split) { XCTAssertEqual(a, b, accuracy: 1e-12) }
    }
}

final class TruePeakLimiterTests: XCTestCase {
    private func limit(_ l: [Double], _ r: [Double], fs: Double, ceilingDB: Double, block: Int = 512)
        -> (l: [Double], r: [Double], limiter: TruePeakLimiter) {
        let limiter = TruePeakLimiter(sampleRate: fs, ceiling: pow(10, ceilingDB / 20))
        var l = l, r = r
        l.withUnsafeMutableBufferPointer { l in r.withUnsafeMutableBufferPointer { r in
            for pos in stride(from: 0, to: l.count, by: block) {
                limiter.process(l: l.baseAddress! + pos, r: r.baseAddress! + pos, frames: min(block, l.count - pos))
            }
        } }
        return (l, r, limiter)
    }

    /// The finished waveform, checked by the independent reference: 0.1 dB
    /// over the ceiling at most, at every rate.
    private func checkOvershoot(_ rates: [Double]) {
        let quiet = Material.sine(0.01, 0.1)
        for fs in rates {
            for (name, x) in Material.all {
                for left in [true, false] {
                    let y = limit(left ? x : quiet, left ? quiet : x, fs: fs, ceilingDB: -1)
                    let over = Metrics.dB(Metrics.truePeak(left ? y.l : y.r)) + 1
                    XCTAssertLessThan(over, 0.1, "\(name) at \(fs)")
                    XCTAssertGreaterThan(over, -0.5, "\(name) at \(fs): no lower than needed")
                }
            }
        }
    }
    func testOvershootAtLowRates() { checkOvershoot([44100, 48000]) }
    func testOvershootAtDoubleRates() { checkOvershoot([88200, 96000]) }
    func testOvershootAtHighRates() { checkOvershoot([176400, 192000, 384000]) }

    func testOtherCeilings() {
        for ceiling in [-6.0, -3, 0] {
            for (name, x) in Material.all {
                let y = limit(x, x, fs: 48000, ceilingDB: ceiling)
                XCTAssertLessThan(Metrics.dB(Metrics.truePeak(y.l)) - ceiling, 0.1, name)
                XCTAssertLessThanOrEqual(y.l.map(abs).max()!, pow(10, ceiling / 20) * (1 + 1e-9), "samples stay below")
            }
        }
    }

    /// Below the ceiling, only a delay.
    func testTransparentBelowTheCeiling() {
        for fs in [16000] + Profiles.rates {
            let x = Material.sine(0.25, 0.88, .pi / 4), silence = [Double](repeating: 0, count: x.count)
            let y = limit(x, silence, fs: fs, ceilingDB: -1)
            let delay = y.limiter.latency
            if fs > 16000 { XCTAssertEqual(delay, Int(fs * 0.005), "5 ms, like the other limiter") }
            XCTAssertEqual(Array(y.l[delay...]), Array(x[..<(x.count - delay)]), "\(fs)")
            XCTAssertTrue(y.l[..<delay].allSatisfy { $0 == 0 })
            XCTAssertTrue(y.r.allSatisfy { $0 == 0 })
            XCTAssertEqual(y.limiter.lowestGain, 1)
        }
    }

    /// Both channels get the same gain, which moves without jumps.
    func testLinkedSmoothGainAndRelease() {
        let fs = 48000.0
        var l = [Double](repeating: 0.5, count: 48000), r = [Double](repeating: 0.25, count: 48000)
        for i in 10000..<10010 { l[i] = 3 }
        for i in 10200..<10210 { l[i] = 3 }
        l = Material.lowPass(l, 0.4); r = Material.lowPass(r, 0.4)
        let y = limit(l, r, fs: fs, ceilingDB: -1)
        let delay = y.limiter.latency
        let gain = (2000..<40000).map { y.r[$0 + delay] / r[$0] }, gainL = (2000..<40000).map { y.l[$0 + delay] / l[$0] }
        for (a, b) in zip(gain, gainL) where b.isFinite { XCTAssertEqual(a, b, accuracy: 1e-6) }
        XCTAssertLessThan(gain.min()!, 0.4)
        XCTAssertLessThan(zip(gain, gain.dropFirst()).map { abs($0 - $1) }.max()!, 0.02)
        XCTAssertGreaterThan(gain[8000 + 210 + Int(0.4 * fs)], 0.99, "released")
        XCTAssertEqual(gain.last!, 1, accuracy: 1e-3)
        XCTAssertTrue(gain.allSatisfy { $0 <= 1 })
    }

    func testBadSamplesAndSilence() {
        for bad in [Double.nan, .infinity, -.infinity] {
            var x = Material.sine(0.01, 0.5)
            x[5000] = bad; x[5001] = bad
            let y = limit(x, x, fs: 48000, ceilingDB: -1)
            XCTAssertTrue(y.l.allSatisfy(\.isFinite))
            XCTAssertEqual(Array(y.l[(6000 + y.limiter.latency)...]), Array(x[6000..<(x.count - y.limiter.latency)]), "recovers")
        }
        // Far louder than any real signal, then silence, then music.
        var x = [Double](repeating: 0, count: 200_000)
        for i in 1000..<1100 { x[i] = 1e30 }
        for i in 100_000..<200_000 { x[i] = 0.5 * sin(Double(i) / 20) }
        let y = limit(x, x, fs: 48000, ceilingDB: -1)
        XCTAssertLessThanOrEqual(y.l.map(abs).max()!, pow(10, -0.05) * (1 + 1e-9))
        XCTAssertEqual(y.l[150_000 + y.limiter.latency], x[150_000], accuracy: 1e-6)
    }

    // MARK: In the chain

    private func chain(_ edit: (inout OfflineChain.Config) -> Void) throws -> OfflineChain {
        var c = OfflineChain.Config(); c.truePeakCeilingDB = -1; edit(&c); return try XCTUnwrap(OfflineChain(c))
    }

    func testChainReportsTruePeaks() throws {
        // Samples at −0.1 dBFS, true peak at +2.9.
        let x = [Float](repeating: 0, count: 200)
            + Signals.sine(12000, amplitude: 1.398, count: 48000, sampleRate: 48000, phase: .pi / 4)
        let c = try chain { _ in }
        let y = c.run(x, x).l
        XCTAssertLessThan(Metrics.dB(Metrics.truePeak(y)), -0.9)
        XCTAssertEqual(Metrics.dB(Double(c.levels.truePeakIn)), Metrics.dB(Metrics.truePeak(x)), accuracy: 0.05)
        XCTAssertEqual(Metrics.dB(Double(c.levels.truePeakOut)), -1, accuracy: 0.1)
        XCTAssertEqual(Metrics.dB(Double(c.levels.limiterGain)), -4, accuracy: 0.1)
        XCTAssertEqual(c.levels.clipped, 0)
        XCTAssertEqual(c.chain.latency, 240)

        // The sample limiter lets the same signal through.
        let old = try chain { $0.truePeakCeilingDB = nil }
        XCTAssertGreaterThan(Metrics.dB(Metrics.truePeak(old.run(x, x).l)), 1.5)
        XCTAssertEqual(old.levels.truePeakIn, 0, "not measured")
    }

    func testCeilingChangesLive() throws {
        let x = Signals.sine(1000, amplitude: 1, count: 48000, sampleRate: 48000)
        let c = try chain { _ in }
        let y = c.run(x, x) { if $0 == 512 * 40 { c.controls.truePeakCeiling = pow(10, -6.0 / 20) } }.l
        XCTAssertEqual(Metrics.dB(Metrics.peak(Array(y[5000..<20000]))), -1, accuracy: 0.02)
        XCTAssertEqual(Metrics.dB(Metrics.peak(Array(y[24000...]))), -6, accuracy: 0.02)
    }
}
