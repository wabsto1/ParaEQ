import XCTest
@testable import ParaEQ

/// Pins what the offline harness measures on the current engine, so the
/// precision and headroom work has something to be compared against. Limits
/// are regression guards set from measurements, not quality targets.
final class BaselineTests: XCTestCase {
    private func chain(_ edit: (inout OfflineChain.Config) -> Void) throws -> OfflineChain {
        var c = OfflineChain.Config()
        edit(&c)
        return try XCTUnwrap(OfflineChain(c))
    }

    // MARK: Transparency and latency

    /// 0 dB bands still run as filters, so a flat EQ rounds slightly.
    func testFlatChainIsNearlyTransparent() throws {
        let x = Signals.noise(amplitude: 0.25, count: 48000)
        let y = try chain { $0.limiter = false }.run(x, x)
        XCTAssertLessThan(Metrics.residualDB(y.l, x.map(Double.init)), -86)   // measured −91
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
        var ir = Signals.noise(amplitude: 0.05, count: 1300, seed: 3)
        ir[0] = 0.8
        func render(_ blocks: [Int]) throws -> (l: [Float], r: [Float]) {
            try chain {
                $0.bands = Profiles.headphone; $0.preampDB = -6
                $0.crossfeed = .chuMoy; $0.impulseResponses = [ir]
            }.run(l, r, blocks: blocks)
        }
        let base = try render([512])
        for blocks in [[64], [4096], [511, 37, 480, 1000]] {
            let y = try render(blocks)
            XCTAssertTrue(y.l == base.l && y.r == base.r, "\(blocks)")
        }
        // vDSP rounds differently for one-frame callbacks, at the level of
        // the EQ's own rounding noise.
        let y = try render([1, 511, 37, 480, 1000])
        XCTAssertLessThan(Metrics.residualDB(y.l, base.l.map(Double.init)), -90)
        XCTAssertLessThan(Metrics.residualDB(y.r, base.r.map(Double.init)), -90)
    }

    // MARK: Numerical residual against double-precision references

    func testReferenceAgreesWithVDSPDouble() {
        let x = Signals.noise(amplitude: 0.25, count: 48000)
        let sections = ReferenceDSP.sections(Profiles.lowNarrow, sampleRate: 192000)
        let a = ReferenceDSP.biquads(x, sections: sections), b = ReferenceDSP.vDSPDouble(x, sections: sections)
        XCTAssertEqual(a.count, b.count)
        XCTAssertLessThan(Metrics.dB(Metrics.rms(zip(a, b).map { $0 - $1 })), -200)
    }

    /// Single precision loses accuracy as low bands meet high rates; these
    /// limits sit about 5 dB above what was measured.
    func testBiquadResidualAgainstDoubleReference() throws {
        for (fs, limits) in [(48000.0, [-90.0, -82, -100]), (192000, [-68, -42, -85])] {
            let n = Int(fs / 4)
            let signals = [("noise", Signals.noise(amplitude: 0.25, count: n)),
                           ("sweep", Signals.sweep(amplitude: 0.25, count: n, sampleRate: fs)),
                           ("impulse", Signals.impulse(count: n))]
            for ((name, x), limit) in zip(signals, limits) {
                let y = try chain { $0.bands = Profiles.headphone; $0.limiter = false; $0.sampleRate = fs }.run(x, x)
                let ref = ReferenceDSP.biquads(x, bands: Profiles.headphone, sampleRate: fs)
                XCTAssertLessThan(Metrics.residualDB(y.l, ref), limit, "\(name) at \(fs)")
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
        let m = ReferenceDSP.biquads(zip(l, r).map { ($0 + $1) / 2 }, bands: Profiles.headphone, sampleRate: 48000)
        let s = ReferenceDSP.biquads(zip(l, r).map { ($0 - $1) / 2 }, bands: side, sampleRate: 48000)
        XCTAssertLessThan(Metrics.residualDB(y.l, zip(m, s).map { $0 + $1 }), -93)   // measured −98
        XCTAssertLessThan(Metrics.residualDB(y.r, zip(m, s).map { $0 - $1 }), -93)
    }

    /// Run alone: in the full chain the EQ's rounding would hide theirs.
    func testConvolverAndCrossfeedMatchReferences() throws {
        let l = Signals.noise(amplitude: 0.25, count: 9600)
        let r = Signals.noise(amplitude: 0.25, count: 9600, seed: 7)
        let ir = Signals.noise(amplitude: 0.05, count: 1300, seed: 3)
        let fir = try XCTUnwrap(FIRConvolver(impulseResponses: [ir]))
        let conv = OfflineChain.runStage(l, r, fir.process)
        XCTAssertLessThan(Metrics.residualDB(conv.l, ReferenceDSP.convolve(l, ir, latency: fir.latency)), -140)

        for (mode, cutoff) in [(CrossfeedMode.chuMoy, Float(700)), (.janMeier, 650)] {
            let y = OfflineChain.runStage(l, r, Crossfeed(mode: mode, sampleRate: 48000).process)
            let ref = ReferenceDSP.crossfeed(l, r, cutoff: cutoff, sampleRate: 48000)
            XCTAssertLessThan(Metrics.residualDB(y.l, ref.l), -130, "\(mode)")
            XCTAssertLessThan(Metrics.residualDB(y.r, ref.r), -130, "\(mode)")
        }
    }

    /// Different long IRs per channel, through uneven callback sizes.
    func testLongStereoImpulseResponsesMatchReference() throws {
        let l = Signals.noise(amplitude: 0.25, count: 12000)
        let r = Signals.noise(amplitude: 0.25, count: 12000, seed: 7)
        let irL = Signals.noise(amplitude: 0.02, count: 5000, seed: 3)
        let irR = Signals.noise(amplitude: 0.02, count: 3000, seed: 5)
        let refL = ReferenceDSP.convolve(l, irL, latency: 512)
        let refR = ReferenceDSP.convolve(r, irR, latency: 512)
        for block in [512, 97, 4096] {
            let fir = try XCTUnwrap(FIRConvolver(impulseResponses: [irL, irR]))
            let y = OfflineChain.runStage(l, r, block: block, fir.process)
            XCTAssertLessThan(Metrics.residualDB(y.l, refL), -135)
            XCTAssertLessThan(Metrics.residualDB(y.r, refR), -135)
        }
    }

    /// The longest IR at 192 kHz must leave most of the time free. The
    /// original scalar version needed about twice the time available even in
    /// a release build; this takes a few percent, so the limit is loose.
    func testLongestImpulseResponseKeepsUpAt192kHz() throws {
        let ir = Signals.noise(amplitude: 0.001, count: FIRConvolver.maxTaps, seed: 3)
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

    // MARK: Output protection

    /// The limiter holds sample peaks; reconstructed peaks can still exceed
    /// full scale. fs/4 at 45° puts every sample 3 dB below the true crest.
    func testLimiterHoldsSamplePeaksButNotTruePeaks() throws {
        let x = Signals.sine(12000, amplitude: 1.3, count: 4800, sampleRate: 48000, phase: .pi / 4)
        let y = try chain { _ in }.run(x, x).l
        XCTAssertLessThanOrEqual(Metrics.peak(y), 0.986)
        XCTAssertGreaterThan(Metrics.dB(Metrics.truePeak(y)), 2)
    }

    /// Known issue: one NaN sample lodges in the EQ's filter memory and mutes
    /// it. Delete the expected failure once that is fixed.
    func testOneBadSampleDoesNotSilenceTheEQ() throws {
        var x = Signals.sine(1000, amplitude: 0.25, count: 48000, sampleRate: 48000)
        x[4800] = .nan
        let y = try chain { $0.bands = Profiles.headphone }.run(x, x).l
        XCTAssertTrue(y.allSatisfy(\.isFinite))
        XCTExpectFailure("NaN stays in the biquad state") {
            XCTAssertGreaterThan(Metrics.peak(Array(y[24000...])), 0.01)
        }
    }

    func testTruePeakYardstick() {
        let x = Signals.sine(12000, amplitude: 1, count: 2000, sampleRate: 48000, phase: .pi / 4)
        XCTAssertEqual(Metrics.dB(Metrics.peak(x)), -3.01, accuracy: 0.01)
        XCTAssertEqual(Metrics.dB(Metrics.truePeak(Array(x))), 0, accuracy: 0.02)
    }
}
