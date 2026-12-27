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
            channels: (0..<channels).map { ch in h.map { $0 / Double(ch + 1) } },
            sampleRate: fs)
    }

    private func responseDB(_ h: [Double], at freq: Double, sampleRate fs: Double) -> Double {
        var re = 0.0, im = 0.0
        for (i, x) in h.enumerated() {
            let w = 2 * .pi * freq * Double(i) / fs
            re += x * cos(w)
            im -= x * sin(w)
        }
        return 10 * log10(re * re + im * im)
    }

    func testIRKeepsGainFrequencyAndDelayAcrossRates() throws {
        for source in [44100.0, 96000] {
            let ir = pulseIR(sampleRate: source)
            for fs in rates {
                let h = IRLoader.taps(for: ir, targetSampleRate: fs).taps[0]
                for freq in [0.0, 100, 500, 1000] {
                    XCTAssertEqual(responseDB(h, at: freq, sampleRate: fs),
                                   responseDB(ir.channels[0], at: freq, sampleRate: source),
                                   accuracy: 0.0001, "\(source) → \(fs) at \(freq) Hz")
                }
                let peak = try XCTUnwrap(h.firstIndex(of: h.max()!))
                XCTAssertEqual(Double(peak) / fs, 0.010, accuracy: 1.5 / min(fs, source),
                               "\(source) → \(fs) delay")
            }
        }
    }

    /// Conversion must keep the level and the whole treble, including for
    /// responses that start at full strength on their first sample.
    func testIRConversionIsFlatTo20kHz() {
        for source in [44100.0, 48000, 96000] {
            for fs in rates {
                for delay in [0, Int(source / 100)] {
                    var h = [Double](repeating: 0, count: 4000)
                    h[delay] = 1
                    let out = IRLoader.taps(for: .init(channels: [h], sampleRate: source), targetSampleRate: fs).taps[0]
                    for freq in [20.0, 1000, 15000, 20000] {
                        XCTAssertEqual(responseDB(out, at: freq, sampleRate: fs), 0, accuracy: 0.0001,
                                       "\(source) → \(fs) at \(freq) Hz, delay \(delay)")
                    }
                    let peak = Double(out.indices.max { abs(out[$0]) < abs(out[$1]) }!) / fs
                    let extra = peak - Double(delay) / source
                    XCTAssertLessThan(abs(extra), delay == 0 ? 0.0016 : 1 / fs, "added delay")
                }
            }
        }
    }

    /// Rates without a common factor use a nearby ratio instead of a table
    /// with millions of weights.
    func testUnusualIRRatesStayAccurate() {
        for (source, fs) in [(44101.0, 192000.0), (768001, 44100), (8001, 768000)] {
            let length = Int(source), peakAt = length * 9 / 10
            var h = [Double](repeating: 0, count: length)
            h[peakAt] = 1
            let out = IRLoader.taps(for: .init(channels: [h], sampleRate: source), targetSampleRate: fs).taps[0]
            // Only the part around the pulse: the rest is silence.
            let peak = out.indices.max { abs(out[$0]) < abs(out[$1]) }!
            XCTAssertEqual(Double(peak) / fs, 0.9 * Double(length) / source, accuracy: 3 / min(source, fs), "\(source) → \(fs)")
            let part = Array(out[max(0, peak - 8000)..<min(out.count, peak + 8000)])
            for freq in [20.0, 1000, 0.4 * min(source, fs)] {
                XCTAssertEqual(responseDB(part, at: freq, sampleRate: fs), 0, accuracy: 0.001, "\(source) → \(fs) at \(freq) Hz")
            }
        }
    }

    func testIRAtEngineRateIsUntouched() {
        let ir = ImpulseResponse(channels: [Signals.ir(amplitude: 0.1, count: 999), Signals.ir(amplitude: 0.1, count: 999, seed: 5)],
                                 sampleRate: 48000)
        XCTAssertEqual(IRLoader.taps(for: ir, targetSampleRate: 48000).taps, ir.channels)
    }

    /// The same part of a response is used at every rate, and only a loss
    /// that matters is reported.
    func testIRLengthLimitIsTheSameInSecondsAtEveryRate() {
        func seconds(_ length: Double, tail: Double, at fs: Double) -> (length: Double, wasCut: Bool) {
            var h = [Double](repeating: 0, count: Int(length * 8000))
            h[0] = 1
            h[h.count - 1] = tail
            let (taps, wasCut) = IRLoader.taps(for: .init(channels: [h], sampleRate: 8000), targetSampleRate: fs)
            return (Double(taps[0].count) / fs, wasCut)
        }
        for fs in rates + [384000] {
            let (long, longCut) = seconds(4, tail: 0.01, at: fs)
            XCTAssertEqual(long, IRLoader.maxSeconds, accuracy: 0.02)
            XCTAssertTrue(longCut)
            let (fits, fitsCut) = seconds(2.9, tail: 0.01, at: fs)
            XCTAssertEqual(fits, 2.9, accuracy: 0.02)
            XCTAssertFalse(fitsCut)
            let (quiet, quietCut) = seconds(4, tail: 1e-9, at: fs)
            XCTAssertLessThan(quiet, 0.02, "an inaudible ending is dropped to save work")
            XCTAssertFalse(quietCut)
        }
    }

    func testStereoIRKeepsChannelsSeparate() throws {
        let h = IRLoader.taps(for: pulseIR(sampleRate: 44100, channels: 2),
                              targetSampleRate: 96000).taps
        XCTAssertEqual(h.count, 2)
        XCTAssertEqual(responseDB(h[0], at: 0, sampleRate: 96000)
                       - responseDB(h[1], at: 0, sampleRate: 96000), 6.02, accuracy: 0.01)
    }

    /// Decoding keeps the file's own rate, so later rate changes convert from
    /// the original, and all the precision the file has.
    func testLoadPreservesSourceRateAndPrecision() throws {
        let ir = pulseIR(sampleRate: 44100)
        let loaded = try load(ir.channels[0], sampleRate: 44100)
        XCTAssertEqual(loaded.sampleRate, 44100)
        XCTAssertEqual(loaded.channels, ir.channels)
    }

    func testLoadRejectsInvalidSamples() {
        XCTAssertThrowsError(try load([1, .nan, 0], sampleRate: 44100))
    }

    /// Round trip through a 64-bit float file, written byte for byte because
    /// AVAudioFile rounds to Float32 when writing.
    private func load(_ samples: [Double], sampleRate: Double) throws -> ImpulseResponse {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paraeq-ir-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 1, mBitsPerChannel: 64, mReserved: 0)
        var file: AudioFileID?
        XCTAssertEqual(AudioFileCreateWithURL(url as CFURL, kAudioFileWAVEType, &format, .eraseFile, &file), noErr)
        var bytes = UInt32(samples.count * 8)
        XCTAssertEqual(AudioFileWriteBytes(try XCTUnwrap(file), false, 0, &bytes, samples), noErr)
        AudioFileClose(try XCTUnwrap(file))
        return try IRLoader.load(url: url)
    }
}
