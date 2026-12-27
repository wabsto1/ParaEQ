import CoreAudio
import XCTest
@testable import ParaEQ

// Allocation counting for testRenderingNeverAllocates. libmalloc calls the
// logger from whichever thread allocates, so it only counts the test's own.
private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
nonisolated(unsafe) private var allocationCount = 0
nonisolated(unsafe) private var countedThread: pthread_t?

private func countAllocations(_ body: () -> Void) throws -> Int {
    let symbol = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger"))
    let logger = symbol.assumingMemoryBound(to: MallocLogger?.self)
    allocationCount = 0
    countedThread = pthread_self()
    logger.pointee = { _, _, _, _, _, _ in
        if let t = countedThread, pthread_equal(t, pthread_self()) != 0 { allocationCount += 1 }
    }
    body()
    logger.pointee = nil
    return allocationCount
}

final class RenderChainTests: XCTestCase {
    private func chain(_ edit: (inout OfflineChain.Config) -> Void = { _ in }) throws -> OfflineChain {
        var c = OfflineChain.Config()
        edit(&c)
        return try XCTUnwrap(OfflineChain(c))
    }

    /// Largest step between neighbouring samples.
    private func largestStep(_ x: some Collection<Float>) -> Float {
        zip(x, x.dropFirst()).map { abs($1 - $0) }.max() ?? 0
    }

    // MARK: Gains

    func testGainsMatchTheirDefinitions() throws {
        let l = Signals.noise(amplitude: 0.25, count: 4800), r = Signals.noise(amplitude: 0.25, count: 4800, seed: 7)
        for (preampDB, volume, balance) in [(-6.0, 1.0, 0.0), (6, 0.5, 0), (-3.3, 0.7, 0.25), (0, 1, -1), (0, 0, 0)] {
            let y = try chain {
                $0.preampDB = preampDB; $0.volume = volume; $0.balance = balance; $0.limiter = false
            }.run(l, r)
            let gain = pow(10, preampDB / 20) * volume
            let gL = gain * (balance > 0 ? 1 - balance : 1), gR = gain * (balance < 0 ? 1 + balance : 1)
            XCTAssertLessThan(Metrics.residualDB(y.l, l.map { Double($0) * gL }), -140)
            XCTAssertLessThan(Metrics.residualDB(y.r, r.map { Double($0) * gR }), -140)
            if gL == 0 { XCTAssertTrue(y.l.allSatisfy { $0 == 0 }) }
        }
    }

    /// Gains far outside Float32's comfortable range cancel out exactly.
    func testExtremeAttenuationIsRecoverable() throws {
        let x = Signals.noise(amplitude: 0.25, count: 4800)
        let y = try chain { $0.preampDB = -1000; $0.volume = 1e50; $0.limiter = false }.run(x, x).l
        XCTAssertLessThan(Metrics.residualDB(y, x.map(Double.init)), -140)
    }

    func testVolumeChangesAndMutesDoNotClick() throws {
        let x = Signals.sine(100, amplitude: 0.5, count: 48000, sampleRate: 48000, phase: .pi / 2)
        let c = try chain { $0.limiter = false }
        let y = c.run(x, x) {
            switch $0 {
            case 9728: c.controls.volume = 0
            case 19456: c.controls.volume = 1
            case 29184: c.controls.balance = 1
            default: break
            }
        }
        XCTAssertLessThan(largestStep(y.l), 1.1 * largestStep(x))
        XCTAssertTrue(y.l[9728 + 960..<19456].allSatisfy { $0 == 0 }, "muted within 20 ms")
        let reference = x.map(Double.init)
        XCTAssertLessThan(Metrics.residualDB(y.l, reference, range: 19456 + 960..<29184), -200, "back to unity")
        XCTAssertTrue(y.l[29184 + 960..<48000].allSatisfy { $0 == 0 })
        XCTAssertLessThan(Metrics.residualDB(y.r, reference, range: 29184 + 960..<48000), -200)
    }

    /// Leaving bypass must not let the EQ's boost out before its preamp.
    func testBypassSwitchesEQAndPreampTogether() throws {
        let boost = [EQBand(frequency: 1000, gain: 12, q: 1, filterType: .parametric, enabled: true)]
        let x = Signals.sine(1000, amplitude: 0.5, count: 24576, sampleRate: 48000)
        let c = try chain { $0.bands = boost; $0.preampDB = -12; $0.limiter = false }
        let y = c.run(x, x) { c.controls.bypassed = ($0 / 4096) % 2 == 1 }.l
        XCTAssertLessThan(Metrics.peak(y), 0.505)
        XCTAssertTrue(y[4096..<8192].elementsEqual(x[4096..<8192]))
    }

    /// The stages' memory must follow the music during bypass, not keep what
    /// played before it.
    func testLeavingBypassDoesNotReplayOldAudio() throws {
        let c = try chain {
            $0.limiter = false; $0.crossfeed = .chuMoy
            $0.impulseResponses = [Signals.ir(amplitude: 0.1, count: 30000)]
        }
        let loud = Signals.noise(amplitude: 0.5, count: 48000), silence = [Float](repeating: 0, count: 48000)
        let y = c.run(loud + silence, loud + silence) { c.controls.bypassed = (40960..<90112).contains($0) }.l
        XCTAssertGreaterThan(Metrics.peak(Array(y[..<40960])), 0.1)
        XCTAssertLessThan(Metrics.peak(Array(y[90112...])), 1e-6)
    }

    func testGainRamp() {
        var g = GainRamp(1, sampleRate: 1000)      // 20-frame ramp
        func values(_ n: Int) -> [Double] {
            var v = [Double](); g.forEach(n) { v.append($1) }; g.advance(n); return v
        }
        XCTAssertEqual(values(3), [1, 1, 1])
        g.setTarget(0)
        XCTAssertFalse(g.isSilent)
        let ramp = values(7) + values(18)          // across a callback boundary
        for (i, v) in ramp.enumerated() { XCTAssertEqual(v, max(0, 1 - Double(i + 1) / 20), accuracy: 1e-12) }
        XCTAssertTrue(g.isSilent)
        for bad in [Double.nan, .infinity, -1] { g.setTarget(bad) }
        XCTAssertTrue(g.isSilent, "invalid gains are ignored")
        // A new target mid-ramp continues from wherever the gain was.
        g.setTarget(1); _ = values(10); g.setTarget(0)
        XCTAssertEqual(values(1)[0], 0.5 - 0.5 / 20, accuracy: 1e-12)
    }

    // MARK: Device buffers

    /// 10,000 frames is more than the chain holds at once; the output has six
    /// interleaved channels and runs past the end of the input.
    func testLongCallbacksAndOtherOutputLayouts() throws {
        let eq = try XCTUnwrap(BiquadEQ(bands: makeDefaultBands(), sampleRate: 48000))
        let chain = RenderChain(tonal: TonalStages(eq: eq, convolver: nil, crossfeed: nil, midSide: false, settings: .init()),
                                protection: .none, spectrum: nil, sampleRate: 48000, controls: .init())
        let frames = 10000, l = Signals.noise(amplitude: 0.25, count: frames), r = Signals.noise(amplitude: 0.5, count: frames, seed: 7)
        var planar = l + r
        var out = [Float](repeating: 9, count: (frames + 10) * 6)
        let input = AudioBufferList.allocate(maximumBuffers: 2), output = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
        planar.withUnsafeMutableBufferPointer { p in out.withUnsafeMutableBufferPointer { o in
            for ch in 0..<2 {
                input[ch] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: p.baseAddress! + ch * frames)
            }
            output[0] = AudioBuffer(mNumberChannels: 6, mDataByteSize: UInt32(o.count * 4), mData: o.baseAddress)
            let peaks = chain.render(input: input, output: output)
            XCTAssertEqual(Double(peaks.peakL), Metrics.peak(l), accuracy: 1e-6)
            XCTAssertEqual(Double(peaks.peakR), Metrics.peak(r), accuracy: 1e-6)
        } }
        for ch in 0..<6 {
            let y = (0..<frames + 10).map { out[$0 * 6 + ch] }
            XCTAssertLessThan(Metrics.residualDB(y, (ch % 2 == 0 ? l : r).map(Double.init)), -200, "channel \(ch)")
            XCTAssertTrue(y[frames...].allSatisfy { $0 == 0 }, "silence past the input")
        }
    }

    func testOnlyNativeFloat32IsSupported() {
        func format(_ bits: UInt32, _ flags: AudioFormatFlags) -> AudioStreamBasicDescription {
            .init(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags, mBytesPerPacket: bits / 4,
                  mFramesPerPacket: 1, mBytesPerFrame: bits / 4, mChannelsPerFrame: 2, mBitsPerChannel: bits, mReserved: 0)
        }
        let float = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        XCTAssertTrue(AudioDeviceManager.isFloat32(format(32, float)))
        XCTAssertTrue(AudioDeviceManager.isFloat32(format(32, float | kAudioFormatFlagIsNonInterleaved)))
        XCTAssertFalse(AudioDeviceManager.isFloat32(format(32, kAudioFormatFlagIsSignedInteger)))
        XCTAssertFalse(AudioDeviceManager.isFloat32(format(64, float)))
        XCTAssertFalse(AudioDeviceManager.isFloat32(format(32, float | kAudioFormatFlagIsBigEndian)))
    }

    // MARK: Threads

    func testMailboxDeliversWholeValuesInOrder() {
        let box = Mailbox<SIMD16<Double>> { .zero }
        XCTAssertNil(box.take())
        let last = 200_000.0
        let writer = Thread {
            for i in 1...Int(last) { box.post { $0 = SIMD16(repeating: Double(i)) } }
        }
        writer.start()
        var seen = 0.0, torn = 0, backwards = 0
        let deadline = Date().addingTimeInterval(20)
        while seen < last, Date() < deadline {
            guard let v = box.take() else { continue }
            if v != SIMD16(repeating: v[0]) { torn += 1 }
            if v[0] <= seen { backwards += 1 }
            seen = v[0]
        }
        XCTAssertEqual(seen, last)
        XCTAssertEqual(torn, 0)
        XCTAssertEqual(backwards, 0)
        XCTAssertNil(box.take())
    }

    /// Release builds only (scripts/baseline.sh runs it): unoptimized Swift
    /// allocates even for a plain loop.
    func testRenderingNeverAllocates() throws {
        #if DEBUG
        throw XCTSkip("needs a release build")
        #else
        XCTAssertGreaterThan(try countAllocations { _ = [Int](repeating: allocationCount, count: 1000).shuffled() }, 0,
                             "the counter must work")
        var config = OfflineChain.Config()
        config.bands = Profiles.headphone; config.bandsB = Profiles.headphone; config.midSide = true
        config.crossfeed = .chuMoy; config.impulseResponses = [Signals.ir(amplitude: 0.01, count: 30000)]
        config.spectrum = true; config.adaptiveCeiling = 0.5
        let x = Signals.noise(amplitude: 0.9, count: 512)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512), r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { l.deallocate(); r.deallocate() }
        for truePeak in [nil, -1.0] {
            config.truePeakCeilingDB = truePeak
            let c = try XCTUnwrap(OfflineChain(config))
            var total = 0
            for i in 0..<80 {
                if i % 10 == 5 {        // edits arrive from the main thread, uncounted
                    c.eq.update(bandsA: Profiles.headphone.reversed(), bandsB: Profiles.headphone, referenceRate: 96000)
                    c.controls.volume = Double(i) / 80
                    c.controls.appGains[0] = 0.5
                    c.controls.measure = i > 50 ? 1 : 0
                    c.controls.trimResets += 1
                    c.controls.truePeakCeiling = 0.8
                }
                // A comparison starts, is replaced and ends.
                if i == 10 || i == 40 {
                    c.chain.compare(Comparison(a: .live, b: .stages(OfflineChain.stages(config)), liveLatency: 512,
                                               sampleRate: 48000, controls: .init(showingB: i == 40)))
                }
                if i == 60 { c.chain.compare(nil) }
                total += try countAllocations {
                    c.render(inL: x, inR: x, toL: l, toR: r, frames: 512)
                }
            }
            XCTAssertEqual(total, 0)
        }
        #endif
    }
}
