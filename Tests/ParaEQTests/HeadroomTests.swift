import XCTest
@testable import ParaEQ

/// The whole-chain gain estimate against the gain of the real render chain,
/// measured from its impulse responses.
final class HeadroomEstimateTests: XCTestCase {
    private func estimate(_ c: OfflineChain.Config) -> Double {
        Headroom.peakGainDB(bands: c.bands, bandsB: c.bandsB ?? c.bands,
                            channelMode: c.midSide ? .midSide : c.bandsB == nil ? .linked : .stereo,
                            crossfeed: c.crossfeed,
                            fir: c.impulseResponses.map { FIRMagnitude(impulseResponses: $0, sampleRate: c.sampleRate) },
                            design: .init(sampleRate: c.sampleRate, referenceRate: c.referenceRate))
    }

    private func check(_ what: String, logN: Int = 16, line: UInt = #line,
                       _ edit: (inout OfflineChain.Config) -> Void) throws {
        var c = OfflineChain.Config()
        edit(&c)
        let (e, m) = (estimate(c), try XCTUnwrap(OfflineChain.worstGainDB(c, logN: logN)))
        // Too low lets peaks through; too high only costs a little level.
        XCTAssertGreaterThan(e, m - 0.1, what, line: line)
        XCTAssertLessThan(e, m + 0.3, what, line: line)
    }

    func testEstimateCoversTheRealChain() throws {
        let left = Profiles.headphone, right = Profiles.headphone.reversed().map { b -> EQBand in
            var b = b; b.gain = -b.gain; return b
        }
        try check("flat") { _ in }
        try check("headphone profile") { $0.bands = left }
        try check("overlapping boosts") {
            $0.bands = [Profiles.band(900, 6, 1), Profiles.band(1100, 6, 1), Profiles.band(1000, 3, 4)]
        }
        try check("left/right") { $0.bands = left; $0.bandsB = right }
        try check("mid/side") { $0.bands = left; $0.bandsB = right; $0.midSide = true }
        try check("mid/side, opposite phase") {
            $0.bands = [Profiles.band(1000, 0, 0.7, .lowPass)]
            $0.bandsB = [Profiles.band(1000, 0, 0.7, .highPass)]; $0.midSide = true
        }
        for mode in CrossfeedMode.allCases where mode != .off {
            try check("crossfeed \(mode)") { $0.bands = left; $0.crossfeed = mode }
        }
        try check("reference rate") {
            $0.bands = [Profiles.band(16000, 9, 1.41)]; $0.sampleRate = 44100; $0.referenceRate = 48000
        }
        try check("everything") {
            $0.bands = left; $0.bandsB = right; $0.midSide = true; $0.crossfeed = .chuMoy
            $0.impulseResponses = [Signals.ir(amplitude: 0.05, count: 3000), Signals.ir(amplitude: 0.03, count: 3000, seed: 9)]
        }
    }

    func testNarrowAndInfrasonicBands() throws {
        try check("Q 30") { $0.bands = [Profiles.band(1015, 12, 30)] }
        try check("15 Hz", logN: 19) { $0.bands = [Profiles.band(15, 12, 10)] }
        // A +6 dB band can never need less than 6 dB.
        for f in [20, 50, 333, 1015, 7777, 20000] as [Float] {
            for q in [0.3, 1.41, 30] as [Float] {
                var c = OfflineChain.Config()
                c.bands = [Profiles.band(f, 6, q)]
                XCTAssertEqual(estimate(c), 6, accuracy: 0.001, "\(f) Hz Q \(q)")
            }
        }
    }

    func testFIRStage() throws {
        try check("gain only") { $0.impulseResponses = [[2]] }
        try check("comb: echo adds up") { h in
            var ir = [Double](repeating: 0, count: 501); ir[0] = 0.8; ir[500] = 0.6
            h.impulseResponses = [ir]
        }
        try check("dense room response") { $0.impulseResponses = [Signals.ir(amplitude: 0.05, count: 20000)] }
        // One long resonance at 100 Hz, far narrower than the grid.
        let ring = (0..<48000).map { 0.0005 * exp(-Double($0) / 16000) * sin(2 * .pi * 100.3 * Double($0) / 48000) }
        try check("room mode", logN: 18) { $0.impulseResponses = [[1] + ring] }
    }

    func testCutsNeedNothingAndDisabledBandsDoNotCount() {
        var c = OfflineChain.Config()
        c.bands = [Profiles.band(1000, -6, 1.41)]
        XCTAssertEqual(estimate(c), 0, accuracy: 0.01)
        c.bands = [Profiles.band(1000, 12, 1.41)]
        c.bands[0].enabled = false
        XCTAssertEqual(estimate(c), 0, accuracy: 1e-9)
    }

    /// With this preamp, a full-scale sine at the worst frequency fits.
    func testPreampKeepsSinesBelowFullScale() throws {
        var c = OfflineChain.Config()
        c.bands = [Profiles.band(1000, 6, 1.41), Profiles.band(1500, 5, 1)]
        c.limiter = false
        c.preampDB = -estimate(c)
        var loudest = 0.0
        for f in stride(from: 700.0, to: 2000, by: 50) {
            let x = Signals.sine(f, amplitude: 1, count: 9600, sampleRate: 48000)
            loudest = max(loudest, Metrics.peak(Array(try XCTUnwrap(OfflineChain(c)).run(x, x).l[4800...])))
        }
        XCTAssertLessThanOrEqual(loudest, 1)
        XCTAssertGreaterThan(loudest, 0.98, "and no lower than needed")
    }
}

final class AdaptiveHeadroomTests: XCTestCase {
    private let fs = 48000.0

    private func chain(_ edit: (inout OfflineChain.Config) -> Void = { _ in }) throws -> OfflineChain {
        var c = OfflineChain.Config()
        c.adaptiveCeiling = Limiter.defaultCeiling
        edit(&c)
        return try XCTUnwrap(OfflineChain(c))
    }
    private func tone(_ amplitude: Double, seconds: Double = 0.5) -> [Float] {
        Signals.sine(1000, amplitude: amplitude, count: Int(fs * seconds), sampleRate: fs)
    }

    func testLowersOnceAndHolds() throws {
        let c = try chain { $0.bands = [Profiles.band(1000, 6, 1.41)] }
        let quiet = tone(0.25), loud = tone(0.9)
        _ = c.run(quiet, quiet)
        XCTAssertEqual(c.levels.trim, 1, "enough room: full level")
        _ = c.run(loud, loud)
        // 0.9 at +6 dB peaks at +5.08 dBFS; the ceiling is −0.13.
        let held = Metrics.dB(Double(c.levels.trim))
        XCTAssertEqual(held, -5.5, accuracy: 1e-4, "in half-dB steps")
        let y = c.run(loud, loud).l
        XCTAssertLessThan(Metrics.peak(y), Limiter.defaultCeiling)
        _ = c.run(quiet, quiet)
        XCTAssertEqual(Metrics.dB(Double(c.levels.trim)), held, accuracy: 1e-6, "no recovery by itself")

        c.controls.trimResets += 1
        _ = c.run(quiet, quiet)
        XCTAssertEqual(c.levels.trim, 1, "until reset")
    }

    func testLimiterCoversTheTransition() throws {
        let c = try chain { $0.bands = [Profiles.band(1000, 12, 1.41)] }
        let x = tone(0.9)
        XCTAssertLessThanOrEqual(Metrics.peak(c.run(x, x).l), Limiter.defaultCeiling + 1e-6)
        XCTAssertLessThan(c.levels.limiterGain, 0.5)
    }

    /// The step down is a slow fade with no sudden jump.
    func testTransitionIsGradual() throws {
        // A constant signal shows the gain itself.
        var trim = AdaptiveTrim(gain: 1, sampleRate: fs)
        var l = [Double](repeating: 1.5, count: 9600), r = l
        for i in 0..<20 {
            l.withUnsafeMutableBufferPointer { l in r.withUnsafeMutableBufferPointer { r in
                trim.process(l: l.baseAddress! + i * 480, r: r.baseAddress! + i * 480, frames: 480, ceiling: 1)
            } }
        }
        let steps = zip(l, l.dropFirst()).map { $0 - $1 }
        XCTAssertTrue(steps.allSatisfy { $0 >= -1e-12 && $0 < 0.001 }, "falls steadily")
        XCTAssertEqual(l.last!, 1.5 * trim.gain, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(l.last!, 1)
        XCTAssertEqual(l, r, "channels stay together")
    }

    func testBadInputDoesNotMoveIt() throws {
        for bad in [Float.nan, .infinity, -.infinity] {
            let c = try chain()
            var x = tone(0.25)
            x[5000] = bad
            let y = c.run(x, x).l
            XCTAssertEqual(c.levels.trim, 1)
            XCTAssertTrue(y.allSatisfy(\.isFinite))
        }
        let c = try chain { $0.limiter = false }
        let x = tone(1e6)
        _ = c.run(x, x)
        XCTAssertEqual(Metrics.dB(Double(c.levels.trim)), AdaptiveTrim.lowestDB, accuracy: 1e-4, "there is a floor")
    }

    /// Switching to a manual preamp at the held level must not dip on the way.
    func testHandsOverToThePreampWithoutADip() throws {
        let c = try chain { $0.limiter = false }
        let loud = [Float](repeating: 1.5, count: 9600)     // shows the gain itself
        _ = c.run(loud, loud)
        let held = Double(c.levels.trim)
        XCTAssertLessThan(held, 0.7)
        c.controls.preamp = held
        c.controls.adaptiveCeiling = 0
        c.controls.trim = 1
        c.controls.trimResets += 1
        let quiet = [Float](repeating: 0.1, count: 9600)
        let y = c.run(quiet, quiet).l.dropFirst().map(Double.init)
        XCTAssertGreaterThan(Metrics.dB(y.min()! / (0.1 * held)), -0.01)
        XCTAssertLessThan(Metrics.dB(y.max()! / 0.1), 0.01)
    }

    func testIgnoredWhileOffOrBypassed() throws {
        let x = tone(1.5)
        for c in [try chain { $0.adaptiveCeiling = 0 }, try chain { $0.bypassed = true }] {
            _ = c.run(x, x)
            XCTAssertEqual(c.levels.trim, 1)
        }
    }

    /// Volume comes later: turning down does not hide that the EQ needs room,
    /// so turning up again is safe.
    func testDoesNotDependOnVolume() throws {
        let x = tone(1.5)
        let loud = try chain(), quiet = try chain { $0.volume = 0.1 }
        _ = loud.run(x, x); _ = quiet.run(x, x)
        XCTAssertEqual(loud.levels.trim, quiet.levels.trim)
        XCTAssertLessThan(loud.levels.trim, 0.7)
    }
}

final class OutputProtectionTests: XCTestCase {
    private func chain(_ edit: (inout OfflineChain.Config) -> Void) throws -> OfflineChain {
        var c = OfflineChain.Config(); edit(&c); return try XCTUnwrap(OfflineChain(c))
    }

    /// Neutral settings without protection: the very same samples come out,
    /// with no delay, up to and including full scale.
    func testNeutralPathWithoutProtectionIsBitExact() throws {
        var l = Signals.noise(amplitude: 1, count: 20000), r = Signals.noise(amplitude: 1, count: 20000, seed: 4)
        l[100] = 1; r[101] = -1
        for bypassed in [false, true] {
            let c = try chain { $0.limiter = false; $0.bypassed = bypassed; $0.bands = Profiles.headphone.map {
                var b = $0; b.gain = 0; return b
            } }
            let y = c.run(l, r, blocks: [512, 64, 1000])
            XCTAssertEqual(y.l, l)
            XCTAssertEqual(y.r, r)
            XCTAssertEqual(c.levels.clipped, 0)
            XCTAssertEqual(c.levels.limiterGain, 1)
        }
    }

    /// The default filter design must not touch a flat curve either.
    func testFlatReferenceDesignIsBitExactAtEveryRate() throws {
        let x = Signals.noise(amplitude: 1, count: 20000)
        for rate in [44100.0, 88200, 96000, 176400, 192000, 384000] {
            let c = try chain {
                $0.limiter = false; $0.sampleRate = rate
                $0.bands = EQPreset.flat.bands; $0.referenceRate = EQPreset.flat.referenceRate
            }
            XCTAssertEqual(c.run(x, x).l, x, "\(rate) Hz")
        }
    }

    func testOversAreCutAndCounted() throws {
        let x: [Float] = [0.5, 1, 1.5, -2, -1, 0]
        let c = try chain { $0.limiter = false; $0.bypassed = true }
        XCTAssertEqual(c.run(x, [Float](repeating: 0, count: x.count)).l, [0.5, 1, 1, -1, -1, 0])
        XCTAssertEqual(c.levels.clipped, 2)
        XCTAssertGreaterThanOrEqual(c.levels.demand, 2)
    }

    /// A/B bypass skips the curve but not the protection.
    func testProtectionStaysOnInBypass() throws {
        let x = Signals.sine(1000, amplitude: 2, count: 9600, sampleRate: 48000)
        for bypassed in [false, true] {
            let c = try chain { $0.bypassed = bypassed }
            XCTAssertLessThanOrEqual(Metrics.peak(c.run(x, x).l), Limiter.defaultCeiling + 1e-6)
            XCTAssertEqual(c.levels.clipped, 0)
            XCTAssertEqual(Double(c.levels.limiterGain), Limiter.defaultCeiling / 2, accuracy: 0.01)
        }
    }

    func testLimiterReportsNothingBelowItsCeiling() throws {
        let x = Signals.sine(1000, amplitude: 0.9, count: 9600, sampleRate: 48000)
        let c = try chain { _ in }
        _ = c.run(x, x)
        XCTAssertEqual(c.levels.limiterGain, 1)
        XCTAssertEqual(Double(c.levels.demand), 0.9, accuracy: 0.001)
    }
}

final class GainMeterTests: XCTestCase {
    func testHoldsBriefEvents() {
        var m = GainMeter()
        XCTAssertEqual(m.reading, .init())
        m.update(.init(demand: 2, limiterGain: 0.5, clipped: 3, trim: 0.5))
        XCTAssertEqual(m.reading, .init(demandDB: 6, limitingDB: -6, isClipping: true, trimDB: -6))
        for _ in 0..<GainMeter.clipHoldTicks { m.update(.init(demand: 0.5)) }
        XCTAssertEqual(m.reading, .init(demandDB: 6, limitingDB: 0, isClipping: false, trimDB: 0),
                       "limiting fades, clipping expires, the level is still held")
        for _ in 0..<GainMeter.demandHoldTicks { m.update(.init(demand: 0.5)) }
        XCTAssertEqual(m.reading.demandDB, -6)
        XCTAssertEqual(m.clippedSamples, 3)
        m.update(.init())
        XCTAssertEqual(m.reading.trimDB, 0)
    }

    func testMergeKeepsTheExtremes() {
        var a = RenderChain.Levels(peakL: 0.5, peakR: 0.1, demand: 0.5, limiterGain: 0.9, clipped: 1, trim: 1)
        a.merge(.init(peakL: 0.2, peakR: 0.3, demand: 0.7, limiterGain: 0.8, clipped: 2, trim: 0.5))
        XCTAssertEqual(a, .init(peakL: 0.5, peakR: 0.3, demand: 0.7, limiterGain: 0.8, clipped: 3, trim: 0.5))
    }
}

final class HeadroomSettingsTests: XCTestCase {
    func testMigration() {
        func mode(_ mode: String?, _ auto: Bool?) -> HeadroomMode {
            AudioEngine.savedHeadroomMode(mode: mode, autoPreamp: auto)
        }
        XCTAssertEqual(mode(nil, nil), .auto, "first launch")
        XCTAssertEqual(mode(nil, true), .auto)
        XCTAssertEqual(mode(nil, false), .manual, "a manual preamp must stay manual")
        XCTAssertEqual(mode("adaptive", true), .adaptive)
        XCTAssertEqual(mode("adaptive", false), .manual, "turned off since, in an older version")
        XCTAssertEqual(mode("manual", true), .auto, "turned on since, in an older version")
        XCTAssertEqual(mode("something new", true), .auto)
    }

    /// The test runner has its own settings, but an earlier run may have
    /// left some there.
    private func clearSettings() {
        for key in ["bands", "bandsB", "outputProtection", "truePeakCeiling", "referenceRate",
                    "headroomMode", "headroomMargin", "autoPreamp"] {
            UserDefaults.standard.removeObject(forKey: "paraeq." + key)
        }
    }

    @MainActor
    func testDefaults() {
        clearSettings()
        let engine = AudioEngine()
        XCTAssertEqual(engine.headroomMode, .auto)
        XCTAssertEqual(engine.headroomMargin, 0)
        XCTAssertEqual(engine.outputProtection, .truePeak)
        XCTAssertEqual(engine.truePeakCeilingDB, -1)
        XCTAssertEqual(engine.referenceRate, 48000)
        XCTAssertEqual(engine.referenceRate, EQPreset.flat.referenceRate, "a new install isn't an edited preset")
    }

    /// 2.3 saved bands, but neither protection nor filter design. New defaults
    /// must not change how that setup sounds.
    @MainActor
    func testUpgradeFrom23KeepsLimiterAndNativeFilters() throws {
        clearSettings()
        defer { clearSettings() }
        let store = UserDefaults.standard
        store.set(true, forKey: "paraeq.autoPreamp")
        store.set(try JSONEncoder().encode(Profiles.headphone), forKey: "paraeq.bands")
        var engine = AudioEngine()
        XCTAssertEqual(engine.bands, Profiles.headphone)
        XCTAssertEqual(engine.headroomMode, .auto)
        XCTAssertEqual(engine.outputProtection, .limiter)
        XCTAssertNil(engine.referenceRate)

        // A flat curve is the same in either design.
        store.set(try JSONEncoder().encode(EQPreset.flat.bands), forKey: "paraeq.bands")
        engine = AudioEngine()
        XCTAssertEqual(engine.outputProtection, .limiter)
        XCTAssertEqual(engine.referenceRate, 48000)
    }

    @MainActor
    func testSavedChoicesBeatTheDefaults() throws {
        clearSettings()
        defer { clearSettings() }
        let store = UserDefaults.standard
        store.set(try JSONEncoder().encode(EQPreset.flat.bands), forKey: "paraeq.bands")
        store.set(0.0, forKey: "paraeq.referenceRate")      // native
        for protection in OutputProtection.allCases {
            store.set(protection.rawValue, forKey: "paraeq.outputProtection")
            let engine = AudioEngine()
            XCTAssertEqual(engine.outputProtection, protection)
            XCTAssertNil(engine.referenceRate)
        }
        store.set("something new", forKey: "paraeq.outputProtection")
        store.set(48000.0, forKey: "paraeq.referenceRate")
        let engine = AudioEngine()
        XCTAssertEqual(engine.outputProtection, .limiter)
        XCTAssertEqual(engine.referenceRate, 48000)
    }

    @MainActor
    func testModesSetThePreamp() {
        let engine = AudioEngine()
        engine.setHeadroomMargin(0)
        engine.setHeadroomMode(.auto)
        engine.applyPreset(EQPreset(id: "x", name: "x", bands: [Profiles.band(1000, 6, 1.41)]))
        XCTAssertEqual(engine.preamp, -6, accuracy: 0.001)
        engine.setHeadroomMargin(2)
        XCTAssertEqual(engine.preamp, -8, accuracy: 0.001)
        engine.setHeadroomMargin(100)
        XCTAssertEqual(engine.headroomMargin, AudioEngine.marginRange.upperBound)
        engine.setHeadroomMargin(0)
        XCTAssertNil(engine.preampShortfallDB)

        engine.setHeadroomMode(.adaptive)
        XCTAssertEqual(engine.preamp, 0)
        XCTAssertTrue(engine.exportEqualizerAPOText().contains("Preamp: -6.0 dB"), "other programs get the fixed one")

        engine.setHeadroomMode(.manual)
        engine.setPreamp(-4)
        XCTAssertEqual(engine.preampShortfallDB ?? 0, 2, accuracy: 0.001)
        engine.setPreamp(-6)
        XCTAssertNil(engine.preampShortfallDB)
    }

    /// The calculated preamp also depends on settings that undo leaves alone.
    @MainActor
    func testUndoAndRedoInAutoAfterAMarginChange() {
        clearSettings()
        defer { clearSettings() }
        let engine = AudioEngine()
        let flat = engine.bands
        engine.bands[0].gain = 6
        engine.applyAllBands()
        let edited = engine.bands
        engine.setHeadroomMargin(2)
        engine.undoEdit()
        XCTAssertEqual(engine.bands, flat)
        XCTAssertFalse(engine.canUndo)
        XCTAssertTrue(engine.canRedo)
        engine.redoEdit()
        XCTAssertEqual(engine.bands, edited)
        XCTAssertLessThan(engine.preamp, -7.9)
        XCTAssertFalse(engine.canRedo)
    }

    @MainActor
    func testFlatCurveHasNoNegativeZeroPreamp() {
        clearSettings()
        defer { clearSettings() }
        XCTAssertEqual(AudioEngine().preamp.sign, .plus)
    }

    @MainActor
    func testVolumeZeroSurvivesARelaunch() {
        let store = UserDefaults.standard, key = "paraeq.volume"
        defer { store.removeObject(forKey: key) }
        store.removeObject(forKey: key)
        XCTAssertEqual(AudioEngine().volume, 1)
        let engine = AudioEngine()
        engine.setVolume(0)
        engine.saveState()
        XCTAssertEqual(AudioEngine().volume, 0)
    }

    @MainActor
    func testPresetWithPreampSwitchesToManual() {
        let engine = AudioEngine()
        engine.setHeadroomMode(.auto)
        let before = engine.preamp
        engine.applyPreset(EQPreset(id: "x", name: "x", bands: Profiles.headphone, preamp: -5.4))
        XCTAssertEqual(engine.headroomMode, .manual)
        XCTAssertEqual(engine.preamp, -5.4)
        engine.undoEdit()
        XCTAssertEqual(engine.headroomMode, .auto)
        XCTAssertEqual(engine.preamp, before)
    }
}

final class SelectedPresetTests: XCTestCase {
    private let presets = [EQPreset.flat, EQPreset(id: "mine", name: "Mine", bands: Profiles.headphone)]

    private func clearSettings() {
        for key in ["bands", "bandsB", "referenceRate", "selectedPreset", "headroomMode", "autoPreamp"] {
            UserDefaults.standard.removeObject(forKey: "paraeq." + key)
        }
    }
    override func setUp() { clearSettings() }
    override func tearDown() { clearSettings() }

    @MainActor
    private func relaunch() -> AudioEngine {
        let engine = AudioEngine()
        engine.restoreSelectedPreset(from: presets)
        return engine
    }

    @MainActor
    func testSurvivesARelaunch() {
        var engine = relaunch()
        XCTAssertEqual(engine.selectedPresetID, "flat")
        engine.applyPreset(presets[1])
        engine.bands[0].gain += 1       // edited, but still based on it
        engine.applyAllBands()
        engine.saveState()
        engine = relaunch()
        XCTAssertEqual(engine.selectedPresetID, "mine")
        XCTAssertNotEqual(engine.bands, presets[1].bands)

        engine.setLayout(.thirtyOne)
        XCTAssertEqual(relaunch().selectedPresetID, "flat")
        XCTAssertEqual(relaunch().bands.count, 31)
    }

    /// Saving names the curve; it must not replace either channel's.
    @MainActor
    func testSavingSelectsWithoutApplying() {
        var engine = relaunch()
        engine.setChannelMode(.midSide)
        defer { engine.setChannelMode(.linked); engine.saveState() }
        engine.bandsB[0].gain = 5
        engine.markSaved(as: presets[1])
        engine = relaunch()
        XCTAssertEqual(engine.selectedPresetID, "mine")
        XCTAssertEqual(engine.bands, EQPreset.flat.bands)
        XCTAssertEqual(engine.bandsB[0].gain, 5)
    }

    @MainActor
    func testWithoutASavedSelection() {
        relaunch().applyPreset(presets[1])
        UserDefaults.standard.removeObject(forKey: "paraeq.selectedPreset")
        XCTAssertEqual(relaunch().selectedPresetID, "mine", "recognized by its curve")
        UserDefaults.standard.set("deleted", forKey: "paraeq.selectedPreset")
        XCTAssertEqual(relaunch().selectedPresetID, "flat")
    }
}

final class PresetSavingTests: XCTestCase {
    private let key = "paraeq.customPresets"
    override func setUp() { UserDefaults.standard.removeObject(forKey: key) }
    override func tearDown() { UserDefaults.standard.removeObject(forKey: key) }

    func testSavingUnderACustomNameUpdatesThatPreset() {
        let manager = PresetManager()
        func save(_ name: String, _ bands: [EQBand], selected: String = "flat") -> EQPreset {
            manager.save(name: name, bands: bands, preamp: nil, referenceRate: 48000, selectedID: selected)
        }
        let first = save("Mine", Profiles.flat), other = save("Other", Profiles.flat)
        let updated = save("Mine", Profiles.headphone, selected: first.id)
        XCTAssertEqual(updated.id, first.id, "pins refer to the ID")
        XCTAssertEqual(manager.customPresets, [updated, other])
        XCTAssertEqual(PresetManager().customPresets, [updated, other], "stored")

        // Older versions could save the same name twice.
        let twin = EQPreset(id: "twin", name: "Mine", bands: Profiles.flat)
        manager.addImported(twin)
        XCTAssertEqual(save("Mine", Profiles.fifteenBand, selected: "twin").id, "twin")
        XCTAssertEqual(manager.customPresets[0], updated)
    }

    func testBuiltInPresetsAreNeverReplaced() {
        let manager = PresetManager()
        let saved = manager.save(name: EQPreset.flat.name, bands: Profiles.headphone, preamp: nil,
                                 referenceRate: nil, selectedID: "flat")
        XCTAssertNotEqual(saved.id, "flat")
        XCTAssertEqual(manager.allPresets, EQPreset.builtIn + [saved])
    }
}
