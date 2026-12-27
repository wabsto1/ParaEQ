import Accelerate
import CoreAudio
import Foundation
@testable import ParaEQ

/// Runs the engine's render chain offline: no audio device, tap or permission.
/// `RenderChain` is the code the IOProc runs; this only feeds it buffers.
final class OfflineChain {
    struct Config {
        var bands: [EQBand] = makeDefaultBands()
        var bandsB: [EQBand]?
        var midSide = false
        var preampDB = 0.0
        var volume = 1.0
        var balance = 0.0
        var crossfeed: CrossfeedMode = .off
        var impulseResponses: [[Double]]?
        var bypassed = false
        /// The engine always limits; off isolates the stages before it.
        var limiter = true
        /// Limit true peaks instead, to the ceiling in dBTP.
        var truePeakCeilingDB: Double?
        /// The engine always feeds the spectrum rings.
        var spectrum = false
        var sampleRate: Double = 48000
        var referenceRate: Double?
        /// 0 = adaptive headroom off.
        var adaptiveCeiling = 0.0
    }

    let eq: BiquadEQ
    /// Change between blocks to act as the UI.
    var controls: RenderChain.Controls { didSet { chain.post(controls) } }
    /// Everything rendered so far.
    private(set) var levels = RenderChain.Levels()
    let chain: RenderChain
    private let interleaved: UnsafeMutablePointer<Float>
    private let input, output: UnsafeMutableAudioBufferListPointer
    /// Larger than the chain's own slices, to test long callbacks.
    static let maxFrames = 3 * RenderChain.maxFrames

    init?(_ config: Config) {
        guard let eq = BiquadEQ(bandsA: config.bands, bandsB: config.bandsB,
                                design: .init(sampleRate: config.sampleRate,
                                              referenceRate: config.referenceRate)) else { return nil }
        self.eq = eq
        var controls = RenderChain.Controls(preamp: pow(10, config.preampDB / 20), volume: config.volume,
                         balance: config.balance, bypassed: config.bypassed,
                         adaptiveCeiling: config.adaptiveCeiling)
        if let dB = config.truePeakCeilingDB { controls.truePeakCeiling = pow(10, dB / 20) }
        self.controls = controls
        let protection: RenderChain.Protection = if !config.limiter { .none } else if config.truePeakCeilingDB != nil {
            .truePeak(TruePeakLimiter(sampleRate: config.sampleRate, ceiling: controls.truePeakCeiling))
        } else { .limiter(Limiter(sampleRate: config.sampleRate)) }
        chain = RenderChain(
            tonal: Self.stages(config, eq: eq), protection: protection,
            spectrum: config.spectrum ? SpectrumTap(sampleRate: config.sampleRate) : nil,
            sampleRate: config.sampleRate, controls: controls)
        interleaved = .allocate(capacity: Self.maxFrames * 2)
        interleaved.initialize(repeating: 0, count: Self.maxFrames * 2)
        input = AudioBufferList.allocate(maximumBuffers: 1)
        output = AudioBufferList.allocate(maximumBuffers: 2)
    }

    /// The tonal part of a configuration, as a comparison needs it.
    static func stages(_ config: Config, eq: BiquadEQ? = nil) -> TonalStages {
        TonalStages(
            eq: eq ?? BiquadEQ(bandsA: config.bands, bandsB: config.bandsB,
                               design: .init(sampleRate: config.sampleRate, referenceRate: config.referenceRate))!,
            convolver: config.impulseResponses.flatMap { FIRConvolver(impulseResponses: $0) },
            crossfeed: config.crossfeed == .off
                ? nil : Crossfeed(mode: config.crossfeed, sampleRate: config.sampleRate),
            midSide: config.midSide, settings: settings(config))
    }

    static func settings(_ config: Config) -> TonalStages.Settings {
        .init(preamp: pow(10, config.preampDB / 20), adaptiveCeiling: config.adaptiveCeiling)
    }

    deinit {
        interleaved.deallocate()
        free(input.unsafeMutablePointer)
        free(output.unsafeMutablePointer)
    }

    /// One callback's worth of audio.
    func render(inL: UnsafePointer<Float>, inR: UnsafePointer<Float>,
                toL: UnsafeMutablePointer<Float>, toR: UnsafeMutablePointer<Float>,
                frames: Int) {
        for f in 0..<frames {
            interleaved[2 * f] = inL[f]
            interleaved[2 * f + 1] = inR[f]
        }
        input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8),
                               mData: interleaved)
        output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: toL)
        output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: toR)
        process()
    }

    /// The timed part of a callback: everything after input delivery.
    private func process() {
        levels.merge(chain.render(input: input, output: output))
    }

    /// Render a whole signal, cycling through `blocks` as callback sizes.
    func run(_ l: [Float], _ r: [Float], blocks: [Int] = [512],
             onBlock: ((Int) -> Void)? = nil) -> (l: [Float], r: [Float]) {
        precondition(l.count == r.count && blocks.allSatisfy { $0 > 0 && $0 <= Self.maxFrames })
        var oL = [Float](repeating: 0, count: l.count)
        var oR = oL
        l.withUnsafeBufferPointer { l in r.withUnsafeBufferPointer { r in
            oL.withUnsafeMutableBufferPointer { oL in oR.withUnsafeMutableBufferPointer { oR in
                var pos = 0, k = 0
                while pos < l.count {
                    let n = min(blocks[k % blocks.count], l.count - pos)
                    onBlock?(pos)
                    render(inL: l.baseAddress! + pos, inR: r.baseAddress! + pos,
                           toL: oL.baseAddress! + pos, toR: oR.baseAddress! + pos, frames: n)
                    pos += n; k += 1
                }
            } }
        } }
        return (oL, oR)
    }

    /// Highest gain of the chain at any frequency, from its impulse responses:
    /// both inputs at full scale, in whatever phases add up worst.
    static func worstGainDB(_ config: Config, logN: Int = 16) -> Double? {
        var config = config
        config.limiter = false
        let n = 1 << logN, amplitude = 0.01
        let hit = Signals.impulse(amplitude: Float(amplitude), count: n), silence = [Float](repeating: 0, count: n)
        guard let setup = vDSP_DFT_zop_CreateSetupD(nil, vDSP_Length(n), .FORWARD),
              let fromL = OfflineChain(config)?.run(hit, silence),
              let fromR = OfflineChain(config)?.run(silence, hit) else { return nil }
        defer { vDSP_DFT_DestroySetupD(setup) }
        func spectrum(_ x: [Float]) -> [Double] {
            let re = x.map(Double.init), im = [Double](repeating: 0, count: n)
            var oRe = im, oIm = im
            vDSP_DFT_ExecuteD(setup, re, im, &oRe, &oIm)
            return (0...n / 2).map { hypot(oRe[$0], oIm[$0]) / amplitude }
        }
        let left = zip(spectrum(fromL.l), spectrum(fromR.l)).map(+)
        let right = zip(spectrum(fromL.r), spectrum(fromR.r)).map(+)
        return Metrics.dB(max(left.max()!, right.max()!))
    }

    /// Run one in-place stage by itself over a whole signal.
    static func runStage(_ l: [Float], _ r: [Float], block: Int = 512,
                         _ process: (UnsafeMutablePointer<Double>, UnsafeMutablePointer<Double>, Int) -> Void)
        -> (l: [Double], r: [Double]) {
        var l = l.map(Double.init), r = r.map(Double.init)
        l.withUnsafeMutableBufferPointer { l in r.withUnsafeMutableBufferPointer { r in
            for pos in stride(from: 0, to: l.count, by: block) {
                process(l.baseAddress! + pos, r.baseAddress! + pos, min(block, l.count - pos))
            }
        } }
        return (l, r)
    }

    /// Wall-clock seconds per callback for `count` callbacks of `frames`.
    func time(frames: Int, count: Int, input signal: [Float]) -> [Double] {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let tick = Double(info.numer) / Double(info.denom) / 1e9
        let sink = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { sink.deallocate() }
        for ch in 0..<2 {
            output[ch] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: sink + ch * frames)
        }
        input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8),
                               mData: interleaved)
        return (0..<count).map { k in
            for f in 0..<frames {
                interleaved[2 * f] = signal[(k * frames + f) % signal.count]
                interleaved[2 * f + 1] = interleaved[2 * f]
            }
            let start = mach_absolute_time()
            process()
            return Double(mach_absolute_time() - start) * tick
        }
    }
}

extension BiquadEQ {
    /// Float buffers in and out, as most tests use.
    func process(inL: UnsafePointer<Float>, inR: UnsafePointer<Float>,
                 outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frames: Int) {
        var l = (0..<frames).map { Double(inL[$0]) }, r = (0..<frames).map { Double(inR[$0]) }
        process(l: &l, r: &r, frames: frames)
        for f in 0..<frames { outL[f] = Float(l[f]); outR[f] = Float(r[f]) }
    }
}

extension SpectrumTap {
    func writePre(l: UnsafePointer<Float>, r: UnsafePointer<Float>, frames: Int) {
        let l = (0..<frames).map { Double(l[$0]) }, r = (0..<frames).map { Double(r[$0]) }
        writePre(l: l, r: r, frames: frames)
    }
}
