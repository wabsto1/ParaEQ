import AVFoundation
import XCTest
@testable import ParaEQ

/// The engine must design for the rate its IOProc actually runs at. These
/// lock in the choice of rate, and that everything designed for it lands at
/// the intended frequency and level.
final class SampleRateTests: XCTestCase {
    private let rates: [Double] = [44100, 48000, 88200, 96000, 176400, 192000]

    // MARK: Rate selection

    /// Observed on hardware: tap format 48 kHz while the device ran at 96 kHz.
    func testAggregateRateWinsOverTapFormat() {
        for rate in rates {
            XCTAssertEqual(AudioDeviceManager.processingSampleRate(aggregate: rate, tap: 48000), rate)
        }
    }

    func testFallsBackWhenAggregateRateIsUnusable() {
        for bad in [nil, 0, -1, Double.nan, .infinity] as [Double?] {
            XCTAssertEqual(AudioDeviceManager.processingSampleRate(aggregate: bad, tap: 44100), 44100)
        }
        XCTAssertEqual(AudioDeviceManager.processingSampleRate(aggregate: nil, tap: 0), 48000)
    }

    // MARK: Parametric EQ

    /// A 3 kHz bell must boost 3 kHz, not 6 kHz, at every device rate.
    func testBandLandsAtItsFrequencyAtEveryRate() throws {
        let bell = EQBand(frequency: 3000, gain: 6, q: 1.41,
                          filterType: .parametric, enabled: true)
        for fs in rates {
            let at3k = try biquadGainDB(bell, tone: 3000, sampleRate: fs)
            let at6k = try biquadGainDB(bell, tone: 6000, sampleRate: fs)
            XCTAssertEqual(at3k, 6, accuracy: 0.05, "3 kHz at \(fs)")
            XCTAssertLessThan(at6k, 2, "6 kHz at \(fs)")
        }
    }

    private func biquadGainDB(_ band: EQBand, tone: Double, sampleRate fs: Double) throws -> Double {
        let eq = try XCTUnwrap(BiquadEQ(bands: [band], sampleRate: fs))
        let n = Int(fs / 2)
        let input = (0..<n).map { Float(0.25 * sin(2 * .pi * tone * Double($0) / fs)) }
        var l = [Float](repeating: 0, count: n)
        var r = [Float](repeating: 0, count: n)
        eq.process(inL: input, inR: input, outL: &l, outR: &r, frames: n)
        func rms(_ x: ArraySlice<Float>) -> Double {
            sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count))
        }
        return 20 * log10(rms(l[(n / 2)...]) / rms(input[(n / 2)...]))
    }

    // MARK: Impulse responses

    /// Low-pass-like pulse (unity gain at DC) peaking 10 ms in.
    private func pulseIR(sampleRate fs: Double, channels: Int = 1) -> ImpulseResponse {
        let sigma = 0.000136 * fs
        var h = (0..<Int(fs * 0.05)).map { i -> Double in
            let x = (Double(i) - 0.010 * fs) / sigma
            return exp(-0.5 * x * x)
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        // A second channel at half level catches swapped/duplicated channels.
        return ImpulseResponse(
            channels: (0..<channels).map { ch in h.map { Float($0 / Double(ch + 1)) } },
            sampleRate: fs)
    }

    private func responseDB(_ h: [Float], at freq: Double, sampleRate fs: Double) -> Double {
        var re = 0.0, im = 0.0
        for (i, x) in h.enumerated() {
            let w = 2 * .pi * freq * Double(i) / fs
            re += Double(x) * cos(w)
            im -= Double(x) * sin(w)
        }
        return 10 * log10(re * re + im * im)
    }

    func testIRKeepsGainFrequencyAndDelayAcrossRates() throws {
        for source in [44100.0, 96000] {
            let ir = pulseIR(sampleRate: source)
            for fs in rates {
                let h = try IRLoader.taps(for: ir, targetSampleRate: fs)[0]
                for freq in [0.0, 100, 500, 1000] {
                    XCTAssertEqual(responseDB(h, at: freq, sampleRate: fs),
                                   responseDB(ir.channels[0], at: freq, sampleRate: source),
                                   accuracy: 0.05, "\(source) → \(fs) at \(freq) Hz")
                }
                let peak = try XCTUnwrap(h.firstIndex(of: h.max()!))
                XCTAssertEqual(Double(peak) / fs, 0.010, accuracy: 1.5 / min(fs, source),
                               "\(source) → \(fs) delay")
            }
        }
    }

    func testIRAtEngineRateIsUntouched() throws {
        let ir = pulseIR(sampleRate: 48000, channels: 2)
        XCTAssertEqual(try IRLoader.taps(for: ir, targetSampleRate: 48000), ir.channels)
    }

    func testStereoIRKeepsChannelsSeparate() throws {
        let h = try IRLoader.taps(for: pulseIR(sampleRate: 44100, channels: 2),
                                  targetSampleRate: 96000)
        XCTAssertEqual(h.count, 2)
        XCTAssertEqual(responseDB(h[0], at: 0, sampleRate: 96000)
                       - responseDB(h[1], at: 0, sampleRate: 96000), 6.02, accuracy: 0.01)
    }

    /// Decoding keeps the file's own rate, so later rate changes convert from
    /// the original.
    func testLoadPreservesSourceRate() throws {
        let ir = pulseIR(sampleRate: 44100)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paraeq-ir-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let count = ir.channels[0].count
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
                                                        frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            for i in 0..<count { buffer.floatChannelData![0][i] = ir.channels[0][i] }
            try file.write(from: buffer)
        }
        let loaded = try IRLoader.load(url: url)
        XCTAssertEqual(loaded.sampleRate, 44100)
        XCTAssertEqual(loaded.channels, ir.channels)
    }
}
