import XCTest
@testable import ParaEQ

/// Runs the whole render chain offline and compares it with double-precision
/// references. docs/baseline has the numbers from before each phase.
final class BaselineTests: XCTestCase {
    private func chain(_ edit: (inout OfflineChain.Config) -> Void) throws -> OfflineChain {
        var c = OfflineChain.Config()
        edit(&c)
        return try XCTUnwrap(OfflineChain(c))
    }

    // MARK: Transparency and latency

    /// 0 dB bands still run as filters; at high rates a few samples in ten
    /// thousand land on the neighbouring Float32 value.
    func testFlatChainIsTransparent() throws {
        let x = Signals.noise(amplitude: 0.25, count: 48000)
        for fs in [48000.0, 192000] {
            let y = try chain { $0.limiter = false; $0.sampleRate = fs }.run(x, x)
            XCTAssertLessThan(Metrics.residualDB(y.l, x.map(Double.init)), -200, "\(fs)")
            XCTAssertLessThan(Metrics.residualDB(y.r, x.map(Double.init)), -200, "\(fs)")
        }
    }

    /// Bypass still passes through the limiter's delay line, and nothing else.
    func testBypassIsOnlyDelayedByTheLimiter() throws {
        let x = Signals.noise(amplitude: 0.5, count: 4800)
        for (fs, delay) in [(44100.0, 220), (48000, 240), (96000, 480)] {
            let y = try chain { $0.bypassed = true; $0.sampleRate = fs }.run(x, x)
            XCTAssertTrue(y.l[delay...].elementsEqual(x[..<(x.count - delay)]), "\(fs)")
            XCTAssertTrue(y.l[..<delay].allSatisfy { $0 == 0 }, "\(fs)")
        }
    }

    func testCallbackSizeDoesNotChangeTheOutput() throws {
        let l = Signals.noise(amplitude: 0.3, count: 12000)
        let r = Signals.noise(amplitude: 0.3, count: 12000, seed: 7)
        var ir = Signals.ir(amplitude: 0.05, count: 1300)
        ir[0] = 0.8
        func render(_ blocks: [Int]) throws -> (l: [Float], r: [Float]) {
            try chain {
                $0.bands = Profiles.headphone; $0.preampDB = -6
                $0.crossfeed = .chuMoy; $0.impulseResponses = [ir]
            }.run(l, r, blocks: blocks)
        }
        let base = try render([512])
        for blocks in [[64], [4096], [511, 37, 480, 1000], [10000]] {
            let y = try render(blocks)
            XCTAssertTrue(y.l == base.l && y.r == base.r, "\(blocks)")
        }
        // One-frame callbacks may round differently, far below audibility.
        let y = try render([1, 511, 37, 480, 1000])
        XCTAssertLessThan(Metrics.residualDB(y.l, base.l.map(Double.init)), -140)
        XCTAssertLessThan(Metrics.residualDB(y.r, base.r.map(Double.init)), -140)
    }

    // MARK: Numerical residual against double-precision references

    func testReferenceAgreesWithVDSPDouble() {
        let x = Signals.noise(amplitude: 0.25, count: 48000)
        let sections = ReferenceDSP.sections(Profiles.lowNarrow, sampleRate: 192000)
        let a = ReferenceDSP.biquads(x, sections: sections), b = ReferenceDSP.vDSPDouble(x, sections: sections)
        XCTAssertEqual(a.count, b.count)
        XCTAssertLessThan(Metrics.dB(Metrics.rms(zip(a, b).map { $0 - $1 })), -200)
    }

    /// Every profile, rate and signal, including narrow 20 Hz bands at
    /// 384 kHz. What remains is the rounding of the Float32 output.
    func testEQMatchesDoubleReference() throws {
        for (profile, bands) in Profiles.all {
            for fs in [44100.0, 48000, 192000, 384000] {
                let n = 24000
                for (name, x) in [("noise", Signals.noise(amplitude: 0.25, count: n)),
                                  ("sweep", Signals.sweep(amplitude: 0.25, count: n, sampleRate: fs)),
                                  ("impulse", Signals.impulse(count: n))] {
                    let y = try chain { $0.bands = bands; $0.limiter = false; $0.sampleRate = fs }.run(x, x)
                    let ref = ReferenceDSP.biquads(x, bands: bands, sampleRate: fs)
                    XCTAssertLessThan(Metrics.residualDB(y.l, ref), -140, "\(profile), \(name) at \(fs)")
                }
            }
        }
    }

    func testMidSideMatchesReference() throws {
        let l = Signals.noise(amplitude: 0.25, count: 9600)
        let r = Signals.noise(amplitude: 0.25, count: 9600, seed: 7)
        let side = [Profiles.band(1000, -6, 1)]
        let y = try chain {
            $0.bands = Profiles.headphone; $0.bandsB = side; $0.midSide = true; $0.limiter = false
        }.run(l, r)
        let m = ReferenceDSP.biquads(zip(l, r).map { (Double($0) + Double($1)) / 2 }, bands: Profiles.headphone, sampleRate: 48000)
        let s = ReferenceDSP.biquads(zip(l, r).map { (Double($0) - Double($1)) / 2 }, bands: side, sampleRate: 48000)
        XCTAssertLessThan(Metrics.residualDB(y.l, zip(m, s).map { $0 + $1 }), -140)
        XCTAssertLessThan(Metrics.residualDB(y.r, zip(m, s).map { $0 - $1 }), -140)
    }

    /// Run alone, before the Float32 output rounding that would hide theirs.
    func testConvolverCrossfeedAndLimiterMatchReferences() throws {
        let l = Signals.noise(amplitude: 0.25, count: 9600)
        let r = Signals.noise(amplitude: 0.25, count: 9600, seed: 7)
        let ir = Signals.ir(amplitude: 0.05, count: 1300)
        let fir = try XCTUnwrap(FIRConvolver(impulseResponses: [ir]))
        let conv = OfflineChain.runStage(l, r, fir.process)
        XCTAssertLessThan(Metrics.residualDB(conv.l, ReferenceDSP.convolve(l, ir, latency: fir.latency)), -280)

        for (mode, cutoff) in [(CrossfeedMode.chuMoy, Float(700)), (.janMeier, 650)] {
            let y = OfflineChain.runStage(l, r, Crossfeed(mode: mode, sampleRate: 48000).process)
            let ref = ReferenceDSP.crossfeed(l, r, cutoff: cutoff, sampleRate: 48000)
            XCTAssertLessThan(Metrics.residualDB(y.l, ref.l), -280, "\(mode)")
            XCTAssertLessThan(Metrics.residualDB(y.r, ref.r), -280, "\(mode)")
        }

        let loudL = Signals.noise(amplitude: 2, count: 9600), quietR = Signals.noise(amplitude: 0.5, count: 9600, seed: 7)
        let y = OfflineChain.runStage(loudL, quietR, Limiter(sampleRate: 48000).process)
        let ref = ReferenceDSP.limiter(loudL, quietR, sampleRate: 48000)
        XCTAssertLessThan(Metrics.residualDB(y.l, ref.l), -280)
        XCTAssertLessThan(Metrics.residualDB(y.r, ref.r), -280)
    }

    /// Every stage at once: nothing but the output format's rounding is left.
    func testWholeChainStaysInDoublePrecision() throws {
        let l = Signals.noise(amplitude: 0.1, count: 24000), r = Signals.noise(amplitude: 0.1, count: 24000, seed: 7)
        let ir = Signals.ir(amplitude: 0.01, count: 2000)
        let y = try chain {
            $0.bands = Profiles.headphone; $0.preampDB = -6; $0.volume = 0.8
            $0.impulseResponses = [ir]; $0.crossfeed = .chuMoy; $0.limiter = false
        }.run(l, r)
        func filtered(_ x: [Float]) -> [Double] {
            ReferenceDSP.convolve(ReferenceDSP.biquads(x, bands: Profiles.headphone, sampleRate: 48000), ir, latency: 512)
        }
        let ref = ReferenceDSP.crossfeed(filtered(l), filtered(r), cutoff: 700, sampleRate: 48000)
        let gain = pow(10, -6.0 / 20) * 0.8
        XCTAssertLessThan(Metrics.residualDB(y.l, ref.l.map { $0 * gain }), -160)
        XCTAssertLessThan(Metrics.residualDB(y.r, ref.r.map { $0 * gain }), -160)
    }

    /// Different long IRs per channel, through uneven callback sizes. Lengths
    /// sit around 16,384 taps, where the larger tail blocks take over.
    func testLongStereoImpulseResponsesMatchReference() throws {
        let l = Signals.noise(amplitude: 0.25, count: 60000)
        let r = Signals.noise(amplitude: 0.25, count: 60000, seed: 7)
        for (countL, countR, block) in [(16384, 3000, 512), (16385, 16384, 97), (45000, 20000, 4096)] {
            let irL = Signals.ir(amplitude: 0.01, count: countL), irR = Signals.ir(amplitude: 0.01, count: countR, seed: 5)
            let fir = try XCTUnwrap(FIRConvolver(impulseResponses: [irL, irR]))
            let y = OfflineChain.runStage(l, r, block: block, fir.process)
            XCTAssertLessThan(Metrics.residualDB(y.l, ReferenceDSP.convolve(l, irL, latency: 512)), -270, "\(countL)")
            XCTAssertLessThan(Metrics.residualDB(y.r, ReferenceDSP.convolve(r, irR, latency: 512)), -270, "\(countR)")
        }
    }

    /// The longest IR at 192 kHz must leave most of the time free. This takes
    /// a few percent in a release build, so the limit is loose.
    func testLongestImpulseResponseKeepsUpAt192kHz() throws {
        let ir = Signals.ir(amplitude: 0.001, count: Int(192_000 * IRLoader.maxSeconds))
        let x = Signals.noise(amplitude: 0.25, count: 96000)
        let fir = try XCTUnwrap(FIRConvolver(impulseResponses: [ir]))
        let time = ContinuousClock().measure { _ = OfflineChain.runStage(x, x, fir.process) }
        XCTAssertLessThan(time, .seconds(0.5 * 96000 / 192000))
    }

    // MARK: Live edits

    /// Edits must reach the audio and settle on the new response, including
    /// small ones and low bands at high rates, where the coefficients barely
    /// move.
    func testLiveEditsConvergeToTheNewResponse() throws {
        for fs in [48000.0, 192000] {
            for (freq, gain) in [(Float(1000), Float(6)), (1000, 0.5), (40, 6), (40, 0.5)] {
                let n = Int(fs) / 512 * 512, edit = n / 4 / 512 * 512
                let new = [Profiles.band(freq, gain, 1)]
                let x = Signals.sine(Double(freq), amplitude: 0.1, count: n, sampleRate: fs)
                func edited(_ bands: [EQBand], update: Bool) throws -> [Double] {
                    let c = try chain { $0.bands = bands; $0.limiter = false; $0.sampleRate = fs }
                    return c.run(x, x) { if update, $0 == edit { c.eq.update(bands: new) } }.l.map(Double.init)
                }
                let y = try edited([Profiles.band(freq, 0, 1)], update: true)
                let fresh = try edited(new, update: false)
                let tail = (n * 3 / 4)..<n
                XCTAssertEqual(Metrics.dB(Metrics.rms(y[tail]) / Metrics.rms(fresh[tail])), 0,
                               accuracy: 0.02, "\(freq) Hz to +\(gain) dB at \(fs)")
            }
        }
    }

    /// A bass edit must not kink the waveform. Before coefficients glided,
    /// these bent it 24 and 41 times more sharply than the tone itself.
    func testBassEditsAreSmooth() throws {
        for fs in [48000.0, 192000] {
            let n = Int(fs) / 512 * 512, edit = n / 2 / 512 * 512
            let x = Signals.sine(40, amplitude: 0.1, count: n, sampleRate: fs)
            let c = try chain { $0.bands = [Profiles.band(40, 0, 1)]; $0.limiter = false; $0.sampleRate = fs }
            let y = c.run(x, x) { if $0 == edit { c.eq.update(bands: [Profiles.band(40, 6, 1)]) } }.l
            func bend(_ r: Range<Int>) -> Double {
                r.map { abs(Double(y[$0 + 1]) - 2 * Double(y[$0]) + Double(y[$0 - 1])) }.max()!
            }
            XCTAssertLessThan(bend(edit - 1..<edit + Int(fs / 10)), 1.1 * bend(n - Int(fs / 10)..<n - 1), "\(fs)")
        }
    }

    // MARK: Output protection

    /// The limiter holds sample peaks; reconstructed peaks can still exceed
    /// full scale. fs/4 at 45° puts every sample 3 dB below the true crest.
    func testLimiterHoldsSamplePeaksButNotTruePeaks() throws {
        let x = Signals.sine(12000, amplitude: 1.3, count: 4800, sampleRate: 48000, phase: .pi / 4)
        let y = try chain { _ in }.run(x, x).l
        XCTAssertLessThanOrEqual(Metrics.peak(y), 0.986)
        XCTAssertGreaterThan(Metrics.dB(Metrics.truePeak(y)), 2)
    }

    /// A single one used to stay in the EQ's memory and mute it for good.
    func testBadSamplesDoNotSilenceTheEQ() throws {
        for bad in [Float.nan, .infinity, -.infinity] {
            let clean = Signals.sine(1000, amplitude: 0.25, count: 48000, sampleRate: 48000)
            var x = clean, silenced = clean
            x[4800] = bad
            silenced[4800] = 0
            let y = try chain { $0.bands = Profiles.headphone }.run(x, x).l
            XCTAssertEqual(y, try chain { $0.bands = Profiles.headphone }.run(silenced, silenced).l, "\(bad)")
        }
    }

    func testTruePeakYardstick() {
        let x = Signals.sine(12000, amplitude: 1, count: 2000, sampleRate: 48000, phase: .pi / 4)
        XCTAssertEqual(Metrics.dB(Metrics.peak(x)), -3.01, accuracy: 0.01)
        XCTAssertEqual(Metrics.dB(Metrics.truePeak(Array(x))), 0, accuracy: 0.02)
    }
}
