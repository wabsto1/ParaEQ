import CoreAudio
import Foundation
@testable import ParaEQ

/// Runs the engine's DSP stages offline: no audio device, tap or permission.
///
/// The stages are the production classes. Only the glue between them (preamp,
/// Mid/Side, bypass, balance/volume) is mirrored here, because it lives inside
/// AudioEngine's IOProc closure. Keep `render` in step with
/// `AudioEngine.startIO()` until that code can be shared.
final class OfflineChain {
    struct Config {
        var bands: [EQBand] = makeDefaultBands()
        var bandsB: [EQBand]?
        var midSide = false
        var preampDB: Float = 0
        var volume: Float = 1
        var balance: Float = 0
        var crossfeed: CrossfeedMode = .off
        var impulseResponses: [[Float]]?
        var bypassed = false
        /// The engine always limits; off isolates the stages before it.
        var limiter = true
        /// The engine always feeds the spectrum rings.
        var spectrum = false
        var sampleRate: Double = 48000
    }

    let config: Config
    let eq: BiquadEQ
    private let limiter: Limiter?
    private let crossfeed: Crossfeed?
    private let convolver: FIRConvolver?
    private let spectrum: SpectrumTap?
    let maxFrames = 4096
    private let stageL, stageR, outL, outR, interleaved: UnsafeMutablePointer<Float>
    private let appGains: UnsafeMutablePointer<Float>
    private let input: UnsafeMutableAudioBufferListPointer

    init?(_ config: Config) {
        guard let eq = BiquadEQ(bandsA: config.bands, bandsB: config.bandsB,
                                sampleRate: config.sampleRate) else { return nil }
        self.config = config
        self.eq = eq
        limiter = config.limiter ? Limiter(sampleRate: config.sampleRate) : nil
        crossfeed = config.crossfeed == .off
            ? nil : Crossfeed(mode: config.crossfeed, sampleRate: config.sampleRate)
        convolver = config.impulseResponses.flatMap { FIRConvolver(impulseResponses: $0) }
        spectrum = config.spectrum ? SpectrumTap(sampleRate: config.sampleRate) : nil
        func buffer(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        stageL = buffer(maxFrames); stageR = buffer(maxFrames)
        outL = buffer(maxFrames); outR = buffer(maxFrames)
        interleaved = buffer(maxFrames * 2)
        appGains = buffer(16)
        input = AudioBufferList.allocate(maximumBuffers: 1)
    }

    deinit {
        for p in [stageL, stageR, outL, outR, interleaved, appGains] { p.deallocate() }
        free(input.unsafeMutablePointer)
    }

    /// One callback's worth of audio.
    func render(inL: UnsafePointer<Float>, inR: UnsafePointer<Float>,
                toL: UnsafeMutablePointer<Float>, toR: UnsafeMutablePointer<Float>,
                frames requested: Int) {
        for f in 0..<requested {
            interleaved[2 * f] = inL[f]
            interleaved[2 * f + 1] = inR[f]
        }
        input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(requested * 8),
                               mData: interleaved)
        process()
        for f in 0..<requested { toL[f] = outL[f]; toR[f] = outR[f] }
    }

    /// The timed part of a callback: everything after input delivery.
    private func process() {
        let preamp = config.bypassed ? 1 : powf(10, config.preampDB / 20)
        let frames = InputStaging.stage(inABL: input, stageL: stageL, stageR: stageR,
                                        appGains: appGains, maxFrames: maxFrames)
        spectrum?.writePre(l: stageL, r: stageR, frames: frames)
        if preamp != 1 {
            for f in 0..<frames { stageL[f] *= preamp; stageR[f] *= preamp }
        }
        if config.bypassed {
            for f in 0..<frames { outL[f] = stageL[f]; outR[f] = stageR[f] }
        } else {
            if config.midSide {
                for f in 0..<frames {
                    let m = (stageL[f] + stageR[f]) * 0.5
                    let s = (stageL[f] - stageR[f]) * 0.5
                    stageL[f] = m; stageR[f] = s
                }
            }
            eq.process(inL: stageL, inR: stageR, outL: outL, outR: outR, frames: frames)
            if config.midSide {
                for f in 0..<frames {
                    let m = outL[f], s = outR[f]
                    outL[f] = m + s; outR[f] = m - s
                }
            }
            convolver?.process(l: outL, r: outR, frames: frames)
            crossfeed?.process(l: outL, r: outR, frames: frames)
        }
        let gL = config.volume * (config.balance > 0 ? 1 - config.balance : 1)
        let gR = config.volume * (config.balance < 0 ? 1 + config.balance : 1)
        if gL != 1 || gR != 1 {
            for f in 0..<frames { outL[f] *= gL; outR[f] *= gR }
        }
        limiter?.process(l: outL, r: outR, frames: frames)
        spectrum?.writePost(l: outL, r: outR, frames: frames)
    }

    /// Render a whole signal, cycling through `blocks` as callback sizes.
    func run(_ l: [Float], _ r: [Float], blocks: [Int] = [512],
             onBlock: ((Int) -> Void)? = nil) -> (l: [Float], r: [Float]) {
        precondition(l.count == r.count && blocks.allSatisfy { $0 > 0 && $0 <= maxFrames })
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

    /// Run one in-place stage by itself over a whole signal.
    static func runStage(_ l: [Float], _ r: [Float], block: Int = 512,
                         _ process: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int) -> Void)
        -> (l: [Float], r: [Float]) {
        var l = l, r = r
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
