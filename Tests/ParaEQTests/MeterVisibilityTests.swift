import XCTest
@testable import ParaEQ

// Meters and spectrum must cost nothing while no window shows them, without
// blinding the status log.

final class VisibleHostsTests: XCTestCase {
    private let panel = NSObject(), popout = NSObject()

    func testPanelAndPopoutAreCountedSeparately() {
        var hosts = VisibleHosts()
        XCTAssertTrue(hosts.isEmpty)
        XCTAssertEqual(hosts.set(ObjectIdentifier(panel), visible: true), .firstShown)
        XCTAssertNil(hosts.set(ObjectIdentifier(popout), visible: true))
        XCTAssertNil(hosts.set(ObjectIdentifier(panel), visible: false))
        XCTAssertFalse(hosts.isEmpty, "the pop-out is still visible")
        XCTAssertEqual(hosts.set(ObjectIdentifier(popout), visible: false), .lastHidden)
        XCTAssertTrue(hosts.isEmpty)
    }

    /// Occlusion notifications can repeat a state; a counter would drift.
    func testRepeatedReportsDoNotAccumulate() {
        var hosts = VisibleHosts()
        XCTAssertNil(hosts.set(ObjectIdentifier(panel), visible: false))
        XCTAssertEqual(hosts.set(ObjectIdentifier(panel), visible: true), .firstShown)
        XCTAssertNil(hosts.set(ObjectIdentifier(panel), visible: true))
        XCTAssertEqual(hosts.set(ObjectIdentifier(panel), visible: false), .lastHidden)
        XCTAssertNil(hosts.set(ObjectIdentifier(panel), visible: false))
    }
}

final class PeakMeterTests: XCTestCase {
    func testHoldsPeaksAndDecays() {
        var meter = PeakMeter()
        meter.update(rawL: 0.8, rawR: 0.2)
        meter.update(rawL: 0, rawR: 0.5)
        XCTAssertEqual(meter.left, 0.8 * 0.85, accuracy: 1e-6)
        XCTAssertEqual(meter.right, 0.5, accuracy: 1e-6)
    }
}

final class MeterDisplayTests: XCTestCase {
    /// Reopening must not show the spectrum from before the window closed.
    func testSpectrumResetForgetsThePast() throws {
        let tap = try XCTUnwrap(SpectrumTap(sampleRate: 48000))
        let freqs = FrequencyResponse.logFrequencies(count: 120)
        let tone = (0..<tap.n).map { sin(2 * .pi * 1000 * Double($0) / 48000) }
        let silence = [Double](repeating: 0, count: tap.n)
        tap.writePost(l: tone, r: tone, frames: tap.n)
        XCTAssertGreaterThan(tap.analyze(frequencies: freqs).post.max()!, -3)
        tap.writePost(l: silence, r: silence, frames: tap.n)
        XCTAssertGreaterThan(tap.analyze(frequencies: freqs).post.max()!, -10, "still releasing")
        tap.resetSmoothing()
        XCTAssertEqual(tap.analyze(frequencies: freqs).post.max(), SpectrumTap.floorDB)
    }

    /// Any write to an observed property makes SwiftUI redraw, even in a
    /// hidden window, so a tick with no visible host must write nothing.
    @MainActor
    func testTicksTouchTheDisplayOnlyWhileVisible() {
        let engine = AudioEngine()
        let host = NSObject()
        final class Flag: @unchecked Sendable { var isSet = false }
        func tickNotifies() -> Bool {
            let changed = Flag()
            withObservationTracking {
                _ = (engine.peakL, engine.peakR, engine.spectrumPre, engine.spectrumPost)
            } onChange: { changed.isSet = true }
            engine.updateMeters(.init(peakL: 0.5, peakR: 0.25))
            return changed.isSet
        }

        XCTAssertFalse(tickNotifies(), "no window opened yet")

        engine.setHost(ObjectIdentifier(host), visible: true)
        XCTAssertEqual(engine.peakL, 0.5, "levels appear at once, not on the next tick")
        XCTAssertEqual(engine.peakR, 0.25)
        engine.updateMeters(.init(peakL: 0.75, peakR: 0.25))
        XCTAssertEqual(engine.peakL, 0.75)
        XCTAssertTrue(tickNotifies(), "visible: every tick updates the display")

        engine.setHost(ObjectIdentifier(host), visible: false)
        XCTAssertEqual(engine.peakL, 0)
        XCTAssertFalse(tickNotifies(), "window closed again")
    }
}
