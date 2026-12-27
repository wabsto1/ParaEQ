import XCTest
@testable import ParaEQ

/// Reference-rate filter design: a 48 kHz preset must sound the same at every
/// engine rate.
final class FilterDesignTests: XCTestCase {
    private let otherRates = Profiles.rates.filter { $0 != 48000 }

    private func design(_ rate: Double, reference: Double? = 48000) -> FilterDesign {
        FilterDesign(sampleRate: rate, referenceRate: reference)
    }

    /// Error against the 48 kHz design, 20 Hz to 18 kHz.
    private func errors(_ bands: [EQBand], _ design: FilterDesign) -> (max: Double, rms: Double) {
        let target = bands.flatMap { BiquadCoefficients.cascade(for: $0, sampleRate: 48000) }
        let actual = design.sections(for: bands)
        let e = (0..<1000).map { i -> Double in
            let f = 20 * pow(900, Double(i) / 999)
            return actual.magnitudeDB(atFrequency: f, sampleRate: design.sampleRate)
                - target.magnitudeDB(atFrequency: f, sampleRate: 48000)
        }
        return (e.map(abs).max()!, Metrics.rms(e))
    }

    func testNativeAndReferenceRateUseThePlainFormulas() {
        for bands in Profiles.all.map(\.bands) {
            let plain = bands.flatMap { BiquadCoefficients.cascade(for: $0, sampleRate: 48000) }
            XCTAssertEqual(design(48000).sections(for: bands), plain)
            XCTAssertNil(design(48000).accuracy(for: bands), "nothing is fitted")
            for fs in otherRates {
                XCTAssertEqual(design(fs, reference: nil).sections(for: bands),
                               bands.flatMap { BiquadCoefficients.cascade(for: $0, sampleRate: fs) })
                XCTAssertNil(design(fs, reference: nil).accuracy(for: bands))
            }
        }
    }

    func testCommonProfilesFollowTheReference() {
        for (name, bands) in Profiles.all {
            for fs in otherRates {
                let e = errors(bands, design(fs))
                XCTAssertLessThan(e.max, 0.25, "\(name) at \(fs)")
                XCTAssertLessThan(e.rms, 0.10, "\(name) at \(fs)")
                XCTAssertEqual(design(fs).accuracy(for: bands)!.fallbacks, 0)
            }
        }
        // Without it, the same presets are off by much more.
        XCTAssertGreaterThan(errors(Profiles.fifteenBand, design(192000, reference: nil)).max, 0.5)
    }

    func testHighFrequencyBandsFollowTheReference() {
        let bands: [EQBand] = [
            Profiles.band(16000, 12, 1.41), Profiles.band(16000, -12, 1.41),
            Profiles.band(12000, 6, 0.7), Profiles.band(8000, 9, 5),
            Profiles.band(10000, 6, 0.7, .highShelf), Profiles.band(16000, -9, 1.41, .highShelf),
            Profiles.band(100, 6, 0.7, .lowShelf), Profiles.band(8000, -6, 0.7, .lowShelf),
            Profiles.band(80, 0, 0.707, .highPass), Profiles.band(80, 0, 0.707, .lrHighPass24),
        ]
        for fs in otherRates {
            for band in bands {
                let e = errors([band], design(fs))
                XCTAssertLessThan(e.max, 0.25, "\(band.filterType) \(band.frequency) Hz at \(fs)")
            }
        }
    }

    /// Every kind of band over the whole parameter range: the result must be
    /// stable, finite and no longer than before. One test per rate, as each
    /// takes several seconds and separate tests can run in parallel.
    func testEveryFitIsUsableAt16000() { checkEveryFit(at: 16000) }
    func testEveryFitIsUsableAt32000() { checkEveryFit(at: 32000) }
    func testEveryFitIsUsableAt44100() { checkEveryFit(at: 44100) }
    func testEveryFitIsUsableAt96000() { checkEveryFit(at: 96000) }
    func testEveryFitIsUsableAt384000() { checkEveryFit(at: 384000) }

    private func checkEveryFit(at fs: Double) {
        for type in FilterType.allCases {
            for f in [20, 200, 2000, 7000, 12000, 20000] as [Float] {
                for (g, q) in [(24, 0.1), (-24, 1), (6, 5), (12, 30)] as [(Float, Float)] {
                    let band = Profiles.band(f, g, q, type), what = "\(type) \(f) Hz \(g) dB Q \(q) at \(fs)"
                    let native = BiquadCoefficients.cascade(for: band, sampleRate: fs)
                    let fitted = design(fs).sections(for: band)
                    XCTAssertEqual(fitted.count, native.count, what)
                    XCTAssertTrue(fitted.allSatisfy(\.isFiniteAndStable), what)
                    let a = design(fs).accuracy(for: [band])!
                    XCTAssertTrue(a.maxErrorDB.isFinite, what)
                }
            }
        }
    }

    func testDisabledBandsStayTransparent() {
        var band = Profiles.band(16000, 12, 1)
        band.enabled = false
        XCTAssertEqual(design(96000).sections(for: band),
                       BiquadCoefficients.cascade(for: band, sampleRate: 96000))
    }

    /// Same frequency, amplitude and timing: the fit must not trade phase for
    /// magnitude.
    func testPhaseFollowsToo() {
        for fs in [44100.0, 96000, 192000] {
            for f in [100.0, 1000, 5000, 10000] {
                func phase(_ c: [BiquadCoefficients], _ rate: Double) -> Double {
                    let w = 2 * Double.pi * f / rate
                    return c.reduce(0) { sum, c in
                        sum + atan2(-c.b1 * sin(w) - c.b2 * sin(2 * w), c.b0 + c.b1 * cos(w) + c.b2 * cos(2 * w))
                            - atan2(-c.a1 * sin(w) - c.a2 * sin(2 * w), 1 + c.a1 * cos(w) + c.a2 * cos(2 * w))
                    } * 180 / .pi
                }
                let d = phase(design(fs).sections(for: Profiles.headphone), fs)
                    - phase(design(48000).sections(for: Profiles.headphone), 48000)
                XCTAssertEqual(d, 0, accuracy: 1, "\(f) Hz at \(fs)")
            }
        }
    }

    /// The graph's numbers against what comes out of the render chain.
    func testAudioMatchesTheGraph() throws {
        let bands = [Profiles.band(16000, 9, 1.41), Profiles.band(60, 4, 0.7, .lowShelf)]
        for fs in [44100.0, 96000] {
            for f in [60.0, 1000, 12000, 16000] {
                var c = OfflineChain.Config()
                c.bands = bands; c.sampleRate = fs; c.referenceRate = 48000; c.limiter = false
                let x = Signals.sine(f, amplitude: 0.1, count: Int(fs), sampleRate: fs)
                let y = try XCTUnwrap(OfflineChain(c)).run(x, x).l
                let half = Int(fs / 2)
                let gain = Metrics.dB(Metrics.rms(y[half...].map(Double.init)) / Metrics.rms(x[half...].map(Double.init)))
                XCTAssertEqual(gain, FrequencyResponse.magnitudeDB(for: bands, atFrequency: f, design: design(fs)),
                               accuracy: 0.01)
                XCTAssertEqual(gain, FrequencyResponse.magnitudeDB(for: bands, atFrequency: f, design: design(48000)),
                               accuracy: 0.1, "same as at 48 kHz")
            }
        }
    }

    /// Switching modes while playing glides like any other edit.
    func testSwitchingLiveIsSmooth() throws {
        let bands = [Profiles.band(16000, 12, 1.41)], fs = 96000.0
        let x = Signals.sine(12000, amplitude: 0.1, count: 48000, sampleRate: fs)
        var config = OfflineChain.Config()
        config.bands = bands; config.sampleRate = fs; config.limiter = false
        let c = try XCTUnwrap(OfflineChain(config))
        let y = c.run(x, x, blocks: [512]) {
            if $0 == 512 * 40 { XCTAssertTrue(c.eq.update(bandsA: bands, bandsB: nil, referenceRate: 48000)) }
        }.l
        config.referenceRate = 48000
        let fresh = try XCTUnwrap(OfflineChain(config)).run(x, x).l
        XCTAssertLessThan(Metrics.residualDB(y, fresh.map(Double.init), range: 40000..<48000), -120)
        XCTAssertGreaterThan(Metrics.residualDB(y, fresh.map(Double.init), range: 10000..<20000), -60,
                             "the modes must differ for this to test anything")
        func bend(_ r: Range<Int>) -> Float { r.map { abs(y[$0 + 1] - 2 * y[$0] + y[$0 - 1]) }.max()! }
        XCTAssertLessThan(bend(20000..<40000), max(bend(10000..<20000), bend(40000..<47000)) * 1.02)
    }
}

/// Which rate a preset's numbers are meant for must survive storage, and
/// presets from before that existed must keep sounding as they did.
final class ReferenceRateStorageTests: XCTestCase {
    func testOldPresetsStayNative() throws {
        let bands = try JSONEncoder().encode([Profiles.band(100, 3, 1)])
        let json = Data(#"{"id":"x","name":"Old","bands":"#.utf8) + bands + Data("}".utf8)
        let old = try JSONDecoder().decode(EQPreset.self, from: json)
        XCTAssertNil(old.reference)
        XCTAssertNil(old.referenceRate)
    }

    func testBuiltInPresetsUseTheDefaultDesign() {
        XCTAssertTrue(FilterDesign.supportedReferenceRates.contains(FilterDesign.defaultReferenceRate))
        XCTAssertTrue(EQPreset.builtIn.allSatisfy { $0.referenceRate == FilterDesign.defaultReferenceRate })
    }

    func testPresetRoundTrip() throws {
        var preset = EQPreset(id: "x", name: "New", bands: Profiles.headphone)
        preset.reference = ReferenceRateInfo(sampleRate: 48000)
        let copy = try JSONDecoder().decode(EQPreset.self, from: JSONEncoder().encode(preset))
        XCTAssertEqual(copy, preset)
        XCTAssertEqual(copy.referenceRate, 48000)
    }

    /// Something this version cannot do: play it natively, but keep the
    /// information for one that can.
    func testUnknownReferencesFallBackToNative() throws {
        for info in [ReferenceRateInfo(version: 2, sampleRate: 48000), ReferenceRateInfo(sampleRate: 44100),
                     ReferenceRateInfo(sampleRate: 0), ReferenceRateInfo(sampleRate: .infinity)] {
            XCTAssertNil(info.usableRate)
        }
        var preset = EQPreset(id: "x", name: "Future", bands: Profiles.flat)
        preset.reference = ReferenceRateInfo(version: 2, sampleRate: 96000)
        XCTAssertEqual(try JSONDecoder().decode(EQPreset.self, from: JSONEncoder().encode(preset)).reference,
                       preset.reference)
    }

    @MainActor
    func testEngineTakesTheRateFromThePresetAndUndoRestoresIt() {
        // Saved as native. Switching here instead would merge with the next
        // edit into one undo step.
        UserDefaults.standard.set(0.0, forKey: "paraeq.referenceRate")
        defer { UserDefaults.standard.removeObject(forKey: "paraeq.referenceRate") }
        let engine = AudioEngine()
        XCTAssertNil(engine.referenceRate)
        var preset = EQPreset(id: "x", name: "New", bands: Profiles.headphone)
        preset.reference = ReferenceRateInfo(sampleRate: 48000)
        engine.applyPreset(preset)
        XCTAssertEqual(engine.referenceRate, 48000)
        XCTAssertEqual(engine.design.referenceRate, 48000)
        engine.undoEdit()
        XCTAssertNil(engine.referenceRate)
        engine.redoEdit()
        XCTAssertEqual(engine.referenceRate, 48000)
        engine.applyPreset(EQPreset(id: "y", name: "Old", bands: Profiles.flat))
        XCTAssertNil(engine.referenceRate, "a native preset must play natively")
    }

    @MainActor
    func testExportedTextKeepsTheRate() {
        let engine = AudioEngine()
        engine.applyPreset(EQPreset(id: "x", name: "N", bands: Profiles.headphone))
        XCTAssertNil(AutoEQParser.parse(engine.exportEqualizerAPOText()).referenceRate)
        engine.setReferenceRate(48000)
        let parsed = AutoEQParser.parse(engine.exportEqualizerAPOText())
        XCTAssertEqual(parsed.referenceRate, 48000)
        XCTAssertEqual(parsed.bands.count, Profiles.headphone.count)

        XCTAssertEqual(AutoEQParser.parse("Preamp: -3 dB\nFilter 1: ON PK Fc 100 Hz Gain 3 dB Q 1").referenceRate,
                       48000, "a file that doesn't say gets the default")
        XCTAssertNil(AutoEQParser.parse(AutoEQParser.referenceRatePrefix + " native").referenceRate)
        XCTAssertNil(AutoEQParser.parse(AutoEQParser.referenceRatePrefix + " 12345 Hz").referenceRate)
        XCTAssertNil(AutoEQParser.parse(AutoEQParser.referenceRatePrefix).referenceRate)
    }
}
