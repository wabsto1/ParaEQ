import XCTest
@testable import ParaEQ

/// Pink-ish music stand-in: repeatable, broadband, stereo.
private func music(_ seconds: Double, amplitude: Double = 0.2, fs: Double = 48000) -> (l: [Float], r: [Float]) {
    let n = Int(seconds * fs)
    let tilt = [Profiles.band(300, 0, 0.5, .bwLowPass6)]
    func channel(_ seed: UInt64) -> [Float] {
        let white = Signals.noise(amplitude: amplitude, count: n, seed: seed)
        return zip(white, ReferenceDSP.biquads(white, bands: tilt, sampleRate: fs)).map { Float(Double($0) * 0.3 + $1 * 2) }
    }
    return (channel(11), channel(12))
}

private let warmUp = 0.2    // seconds: filters filled and faded in

final class ComparisonTests: XCTestCase {
    private let fs = 48000.0

    private func chain(_ edit: (inout OfflineChain.Config) -> Void = { _ in }) throws -> OfflineChain {
        var c = OfflineChain.Config(); c.limiter = false; edit(&c); return try XCTUnwrap(OfflineChain(c))
    }
    private func stages(_ edit: (inout OfflineChain.Config) -> Void) -> Comparison.Source {
        var c = OfflineChain.Config(); edit(&c); return .stages(OfflineChain.stages(c))
    }
    private func comparison(_ a: Comparison.Source, _ b: Comparison.Source, live: Int = 0,
                            _ controls: Comparison.Controls = .init()) -> Comparison {
        Comparison(a: a, b: b, liveLatency: live, sampleRate: fs, controls: controls)
    }

    // MARK: Transparency

    /// Two identical sides: nothing changes, whatever is switched when.
    func testIdenticalSidesAreExactlyTheNormalSound() throws {
        let x = music(4)
        let plain = try chain { $0.bands = Profiles.headphone; $0.preampDB = -6 }.run(x.l, x.r)
        let c = try chain { $0.bands = Profiles.headphone; $0.preampDB = -6 }
        var settings = TonalStages.Settings(); settings.preamp = pow(10, -6.0 / 20)
        var controls = Comparison.Controls(a: settings, b: settings)
        let cmp = comparison(.live, stages { $0.bands = Profiles.headphone; $0.preampDB = -6 }, controls)
        let y = c.run(x.l, x.r) { pos in
            if pos == 0 { c.chain.compare(cmp) }
            if pos > 0, pos % (512 * 20) == 0 { controls.showingB.toggle(); cmp.post(controls) }
            if pos == 512 * 330 { c.chain.compare(nil) }
        }
        XCTAssertEqual(y.l, plain.l)
        XCTAssertEqual(y.r, plain.r)
        XCTAssertEqual(cmp.reading, .init(phase: .matched, hasSignal: true, matchDB: 0))
    }

    func testReferenceIsTheInput() throws {
        let x = music(1)
        let c = try chain { $0.bands = Profiles.headphone }
        c.chain.compare(comparison(.live, .reference, .init(showingB: true, matching: false)))
        let y = c.run(x.l, x.r)
        let from = Int(warmUp * fs)
        XCTAssertEqual(Array(y.l[from...]), Array(x.l[from...]))
        XCTAssertEqual(Array(y.r[from...]), Array(x.r[from...]))
    }

    /// A side sounds like the same settings in a chain of their own.
    func testStagesMatchTheirOwnChain() throws {
        let x = music(1)
        let edit: (inout OfflineChain.Config) -> Void = {
            $0.bands = Profiles.fifteenBand; $0.crossfeed = .janMeier; $0.preampDB = -5; $0.limiter = false
        }
        let own = try chain(edit).run(x.l, x.r)
        let c = try chain()
        var controls = Comparison.Controls(showingB: true, matching: false)
        controls.b.preamp = pow(10, -5.0 / 20)
        c.chain.compare(comparison(.live, stages(edit), controls))
        let y = c.run(x.l, x.r)
        let from = Int(warmUp * fs)
        XCTAssertLessThan(Metrics.residualDB(y.l, own.l.map(Double.init), range: from..<x.l.count), -140)
        XCTAssertLessThan(Metrics.residualDB(y.r, own.r.map(Double.init), range: from..<x.l.count), -140)
    }

    // MARK: Matching

    func testKnownGainIsMatched() throws {
        let x = music(5)
        for gain in [-9.0, -3, 0.5, 6] {
            let c = try chain()
            var controls = Comparison.Controls(showingB: true)
            controls.b.preamp = pow(10, gain / 20)
            let cmp = comparison(.reference, stages { $0.preampDB = gain }, controls)
            c.chain.compare(cmp)
            let y = c.run(x.l, x.r).l
            XCTAssertEqual(cmp.reading.phase, .matched)
            XCTAssertEqual(cmp.reading.matchDB, -gain, accuracy: 0.15)
            // Heard: the quieter of the two levels.
            let range = 4 * 48000..<5 * 48000
            let heard = Metrics.dB(Metrics.rms(y[range].map(Double.init)) / Metrics.rms(x.l[range].map(Double.init)))
            XCTAssertEqual(heard, min(gain, 0), accuracy: 0.25)
        }
    }

    func testPresetsEndUpEquallyLoud() throws {
        let x = music(8)
        func render(_ b: Bool, matching: Bool) throws -> (l: [Float], r: [Float]) {
            let c = try chain()
            var controls = Comparison.Controls(showingB: b, matching: matching)
            controls.a.preamp = pow(10, -6.0 / 20)
            controls.b.preamp = pow(10, -5.5 / 20)
            c.chain.compare(comparison(stages { $0.bands = EQPreset.bassBoost.bands },
                                       stages { $0.bands = Profiles.headphone }, controls))
            return c.run(x.l, x.r)
        }
        // An independent loudness figure over the last four seconds.
        func loudness(_ y: (l: [Float], r: [Float])) -> Double {
            [y.l, y.r].map { ch -> Double in
                var k = KWeighting(sampleRate: fs)
                let w = ch.map { k.process(Double($0)) }
                return pow(Metrics.rms(w[(4 * 48000)...]), 2)
            }.reduce(0, +)
        }
        let off = 10 * log10(try loudness(render(true, matching: false)) / loudness(render(false, matching: false)))
        let on = 10 * log10(try loudness(render(true, matching: true)) / loudness(render(false, matching: true)))
        XCTAssertGreaterThan(abs(off), 0.5, "the test needs a difference to remove")
        XCTAssertLessThan(abs(on), 0.25)
    }

    func testOnlyAttenuates() {
        for match in [-8.0, 0, 5] { for offset in [-12.0, 0, 12] { for matching in [true, false] {
            let g = Comparison.gains(.init(matching: matching, offsetDB: offset), matchDB: match)
            XCTAssertEqual(max(g.a, g.b), 1, "one side is never touched")
            XCTAssertEqual(Metrics.dB(g.b / g.a), (matching ? match : 0) + offset, accuracy: 1e-9)
        } } }
    }

    func testManualLevelWithoutMatching() throws {
        let x = music(2)
        let c = try chain()
        c.chain.compare(comparison(.reference, .reference, .init(showingB: true, matching: false, offsetDB: -4)))
        let y = c.run(x.l, x.r).l
        XCTAssertLessThan(Metrics.residualDB(y, x.l.map { Double($0) * pow(10, -4.0 / 20) }, range: 48000..<96000), -140)
    }

    /// Music, a long silence, music again: the correction holds still.
    func testSilenceDoesNotMoveTheMatch() throws {
        let x = music(4)
        let c = try chain()
        var controls = Comparison.Controls()
        controls.b.preamp = 0.5
        let cmp = comparison(.reference, stages { $0.preampDB = -6 }, controls)
        c.chain.compare(cmp)
        _ = c.run(x.l, x.r)
        let before = cmp.reading.matchDB
        XCTAssertEqual(before, 6, accuracy: 0.15)
        for amplitude in [0, 1e-5] {
            let quiet = Signals.noise(amplitude: amplitude, count: 5 * 48000)
            _ = c.run(quiet, quiet)
            XCTAssertEqual(cmp.reading, .init(phase: .matched, hasSignal: false, matchDB: before))
        }
        // Clicks with silence between them.
        var clicks = [Float](repeating: 0, count: 4 * 48000)
        for i in stride(from: 100, to: clicks.count, by: 24000) { clicks[i] = 0.9 }
        _ = c.run(clicks, clicks)
        XCTAssertEqual(cmp.reading.matchDB, 6, accuracy: 0.3)
    }

    /// Nothing measurable yet: no correction, however long it lasts.
    func testSilenceFromTheStart() throws {
        let c = try chain()
        let cmp = comparison(.live, .reference)
        c.chain.compare(cmp)
        let silence = [Float](repeating: 0, count: 5 * 48000)
        XCTAssertTrue(c.run(silence, silence).l.allSatisfy { $0 == 0 })
        XCTAssertEqual(cmp.reading, .init(phase: .measuring, hasSignal: false, matchDB: 0))
    }

    /// One side mutes nearly everything: the correction has a limit.
    func testCorrectionIsLimited() throws {
        let x = music(4)
        let c = try chain()
        let cmp = comparison(.reference, stages { $0.bands = [Profiles.band(20, 0, 0.7, .lrLowPass24)] })
        c.chain.compare(cmp)
        _ = c.run(x.l, x.r)
        XCTAssertEqual(cmp.reading.matchDB, Comparison.maxMatchDB)
    }

    func testRestartMeasuresAgain() throws {
        let x = music(4)
        let c = try chain()
        var controls = Comparison.Controls()
        controls.b.preamp = 0.5
        let cmp = comparison(.reference, stages { $0.preampDB = -6 }, controls)
        c.chain.compare(cmp)
        _ = c.run(x.l, x.r)
        controls.b.preamp = 0.25
        controls.restarts += 1
        cmp.post(controls)
        _ = c.run(Array(x.l[..<48000]), Array(x.r[..<48000]))
        XCTAssertEqual(cmp.reading.phase, .measuring)
        XCTAssertEqual(cmp.reading.matchDB, 12, accuracy: 0.5)
    }

    func testKWeightingMatchesThePublishedCoefficients() {
        // BS.1770's own response at 48 kHz, from its coefficient tables.
        func published(_ f: Double) -> Double {
            let shelf = BiquadCoefficients(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                                           a1: -1.69065929318241, a2: 0.73248077421585)
            let highPass = BiquadCoefficients(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
            return shelf.magnitudeDB(atFrequency: f, sampleRate: 48000) + highPass.magnitudeDB(atFrequency: f, sampleRate: 48000)
        }
        for rate in Profiles.rates { for f in [30.0, 100, 1000, 2000, 8000] {
            var k = KWeighting(sampleRate: rate)
            let n = Int(rate)
            let y = (0..<n).map { k.process(sin(2 * .pi * f * Double($0) / rate)) }
            let gain = Metrics.dB(Metrics.rms(y[(n / 2)...]) * sqrt(2))
            XCTAssertEqual(gain, published(f), accuracy: rate == 48000 ? 0.01 : 0.2, "\(f) Hz at \(rate)")
        } }
    }

    // MARK: Alignment and transitions

    /// One side through a FIR (512 samples late), the other without.
    func testSidesAreAligned() throws {
        let x = music(2), late = 512
        for showingB in [false, true] {
            let c = try chain()
            let cmp = comparison(.reference, stages { $0.impulseResponses = [[1]] }, .init(showingB: showingB, matching: false))
            XCTAssertEqual(cmp.latency, late)
            c.chain.compare(cmp)
            let y = c.run(x.l, x.r, blocks: [512, 100, 4096, 333]).l
            let expected = [Double](repeating: 0, count: late) + x.l.dropLast(late).map(Double.init)
            XCTAssertLessThan(Metrics.residualDB(y, expected, range: 48000..<96000), -140, "B: \(showingB)")
        }
    }

    /// Switching between a delayed-FIR side and a plain one that sound the
    /// same must be inaudible; between different ones, free of clicks.
    func testSwitchingDoesNotClick() throws {
        let n = 96000
        let x = Signals.sine(200, amplitude: 0.5, count: n, sampleRate: fs)
        func run(_ b: Comparison.Source, _ controls: Comparison.Controls) throws -> [Float] {
            var controls = controls
            let c = try chain()
            let cmp = comparison(.reference, b, controls)
            c.chain.compare(cmp)
            return c.run(x, x) { pos in
                if pos > 24000, (pos / 512) % 12 == 0 { controls.showingB.toggle(); cmp.post(controls) }
            }.l
        }
        let largest = zip(x, x.dropFirst()).map { abs($1 - $0) }.max()!
        func step(_ y: [Float]) -> Float { zip(y[24000...], y[24001...]).map { abs($1 - $0) }.max()! }

        let same = try run(stages { $0.impulseResponses = [[1]] }, .init())
        let expected = [Double](repeating: 0, count: 512) + x.dropLast(512).map(Double.init)
        XCTAssertLessThan(Metrics.residualDB(same, expected, range: 24000..<n), -120)

        var controls = Comparison.Controls(matching: false)
        controls.b.preamp = 0.25
        XCTAssertLessThan(step(try run(stages { $0.preampDB = -12.04 }, controls)), 1.1 * largest)
    }

    func testStartingReplacingAndEndingDoNotClick() throws {
        let x = Signals.sine(200, amplitude: 0.5, count: 96000, sampleRate: fs)
        let largest = zip(x, x.dropFirst()).map { abs($1 - $0) }.max()!
        for bypassed in [false, true] {
            let c = try chain { $0.preampDB = -3; $0.bypassed = bypassed }
            let y = c.run(x, x) { pos in
                switch pos / 512 {
                case 10: c.chain.compare(self.comparison(.live, .reference, .init(showingB: true, matching: false, offsetDB: -6)))
                case 50: c.chain.compare(self.comparison(.live, .reference, .init(matching: false)))
                case 100: c.chain.compare(nil)
                default: break
                }
            }.l
            XCTAssertLessThan(zip(y, y.dropFirst()).map { abs($1 - $0) }.max()!, 1.1 * largest)
            // Before and after: the same normal sound, bypassed or not.
            let gain = bypassed ? 1 : pow(10, -3.0 / 20), normal = x.map { Double($0) * gain }
            XCTAssertLessThan(Metrics.residualDB(y, normal, range: 0..<5000), -140)
            XCTAssertLessThan(Metrics.residualDB(y, normal, range: 60000..<96000), -140)
        }
    }

    /// The extra work and memory go away with the comparison.
    func testEndedComparisonsAreFreed() throws {
        let x = music(1)
        let c = try chain()
        weak var first: Comparison?
        weak var second: Comparison?
        weak var third: Comparison?
        try autoreleasepool {
            let a = comparison(.live, .reference), b = comparison(.live, .reference), d = comparison(.live, .reference)
            (first, second, third) = (a, b, d)
            _ = c.run(x.l, x.r) { pos in
                switch pos / 512 {
                case 5: c.chain.compare(a)
                case 30: c.chain.compare(b)     // waits for a to fade out …
                case 31: c.chain.compare(d)     // … and is replaced before that
                case 70: c.chain.compare(nil)
                default: break
                }
            }
            XCTAssertTrue([a, b, d].allSatisfy { $0.finished.pointee == 1 })
        }
        c.chain.releaseFinishedComparisons()
        XCTAssertNil(first); XCTAssertNil(second); XCTAssertNil(third)
    }

    /// Replaced before a callback could take it, or while callbacks stand still.
    func testComparisonThatNeverPlayedIsFreed() throws {
        let c = try chain()
        weak var first: Comparison?
        weak var second: Comparison?
        autoreleasepool {
            let a = comparison(.live, .reference), b = comparison(.live, .reference)
            (first, second) = (a, b)
            c.chain.compare(a)
            c.chain.compare(b)
            c.chain.compare(nil)
        }
        c.chain.releaseFinishedComparisons()
        XCTAssertNil(first); XCTAssertNil(second)
    }

    // MARK: With the rest of the chain

    /// Both sides share the limiter, also with extra level.
    func testProtectionAppliesToBothSides() throws {
        let x = Signals.sine(1000, amplitude: 1, count: 96000, sampleRate: fs)
        for truePeak in [nil, -1.0] {
            let c = try chain { $0.limiter = true; $0.truePeakCeilingDB = truePeak }
            var controls = Comparison.Controls(matching: false, offsetDB: 12)
            controls.b.preamp = 4
            let cmp = comparison(.reference, stages { $0.preampDB = 12 }, controls)
            c.chain.compare(cmp)
            let y = c.run(x, x) { if $0 == 48128 { controls.showingB = true; cmp.post(controls) } }.l
            XCTAssertLessThanOrEqual(Metrics.peak(y), truePeak == nil ? Limiter.defaultCeiling + 1e-6 : 0.8925)
            XCTAssertLessThan(c.levels.limiterGain, 0.3)
            XCTAssertEqual(c.levels.clipped, 0)
        }
    }

    func testEditsOfTheCurrentEQAreHeard() throws {
        let x = Signals.sine(1000, amplitude: 0.25, count: 96000, sampleRate: fs)
        let c = try chain { $0.bands = [Profiles.band(1000, 0, 1)] }
        c.chain.compare(comparison(.live, .reference, .init(matching: false)))
        let y = c.run(x, x) {
            if $0 == 48128 { c.eq.update(bandsA: [Profiles.band(1000, 6, 1)], bandsB: nil, referenceRate: nil) }
        }.l
        XCTAssertEqual(Metrics.dB(Metrics.peak(Array(y[24000..<48000])) / 0.25), 0, accuracy: 0.01)
        XCTAssertEqual(Metrics.dB(Metrics.peak(Array(y[72000...])) / 0.25), 6, accuracy: 0.01)
    }

    func testEverySampleRate() throws {
        for rate in Profiles.rates {
            let x = music(4, fs: rate)
            let c = try chain { $0.sampleRate = rate }
            var controls = Comparison.Controls()
            controls.b.preamp = 0.5
            let cmp = Comparison(a: .reference, b: stages { $0.sampleRate = rate; $0.preampDB = -6 }, liveLatency: 0,
                                 sampleRate: rate, controls: controls)
            c.chain.compare(cmp)
            _ = c.run(x.l, x.r)
            XCTAssertEqual(cmp.reading.phase, .matched)
            XCTAssertEqual(cmp.reading.matchDB, 6.02, accuracy: 0.15)
        }
    }
}

/// The engine's side, as far as it goes without audio hardware.
@MainActor
final class ComparisonEngineTests: XCTestCase {
    func testNeedsARunningEngine() {
        let engine = AudioEngine()
        engine.compare(.current, .reference)
        XCTAssertNil(engine.comparison)
        engine.toggleAB()
        XCTAssertTrue(engine.bypassed, "still the plain bypass")
        engine.toggleAB()
        XCTAssertFalse(engine.bypassed)
        engine.setComparison(showingB: true)
        engine.keepComparisonChoice()
        engine.endComparison()
        XCTAssertNil(engine.comparison)
        XCTAssertNil(engine.keptPreset)
    }

    /// Presets are heard with the headroom they would get when applied.
    func testPresetHeadroom() {
        let engine = AudioEngine()
        engine.setHeadroomMargin(0)
        let boost = EQPreset(id: "x", name: "x", bands: [Profiles.band(1000, 6, 1.41)])
        var own = boost; own.preamp = -9
        func preampDB(_ p: EQPreset) -> Double { Metrics.dB(engine.comparisonSettings(.preset(p)).preamp) }
        engine.setHeadroomMode(.auto)
        XCTAssertEqual(preampDB(boost), -6, accuracy: 0.01)
        XCTAssertEqual(preampDB(own), -9, accuracy: 0.01)
        engine.setHeadroomMode(.manual)
        engine.setPreamp(-2)
        XCTAssertEqual(preampDB(boost), -2, accuracy: 0.01)
        engine.setHeadroomMode(.adaptive)
        XCTAssertEqual(preampDB(boost), 0, accuracy: 0.01)
        engine.setOutputProtection(.limiter)
        XCTAssertEqual(engine.comparisonSettings(.preset(boost)).adaptiveCeiling, Limiter.defaultCeiling, accuracy: 1e-6)
        engine.setOutputProtection(.truePeak)
        XCTAssertEqual(Metrics.dB(engine.comparisonSettings(.preset(boost)).adaptiveCeiling),
                       Double(engine.truePeakCeilingDB), accuracy: 0.01)
        XCTAssertEqual(engine.comparisonSettings(.reference), .init())
        engine.setHeadroomMode(.auto)
    }

    func testTruePeakSettingsPersist() {
        let engine = AudioEngine()
        engine.setOutputProtection(.truePeak)
        engine.setTruePeakCeiling(-20)
        XCTAssertEqual(engine.truePeakCeilingDB, -6)
        engine.setTruePeakCeiling(-1.5)
        engine.saveState()
        let next = AudioEngine()
        XCTAssertEqual(next.outputProtection, .truePeak)
        XCTAssertEqual(next.truePeakCeilingDB, -1.5)
        next.setOutputProtection(.limiter)
        next.setTruePeakCeiling(-1)
        next.saveState()
    }
}
