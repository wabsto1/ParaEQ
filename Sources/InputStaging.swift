import CoreAudio

/// Multi-stream input staging for the aggregate IOProc.
///
/// The aggregate's input side starts with the output device's own inputs, if
/// it has any (a USB interface or headset). They are skipped: playing them
/// would put a live microphone on the speakers. Then come the taps: the global
/// one, then one stereo
/// pair per exception tap, in `kAudioAggregateDeviceTapListKey` order
/// (verified by Prototypes/MultiTapSpike). Channels are walked sequentially
/// across buffers, so interleaved (one buffer, 2 channels) and planar (two
/// buffers, 1 channel) layouts both work, matching the original staging loop.
///
/// This is where samples become Float64. Non-finite samples become silence:
/// one NaN would otherwise live on in the filters' memory and mute the output.
enum InputStaging {
    /// Stages the first stereo pair (global tap) into stageL/R, then adds
    /// each subsequent stereo pair (exception tap i) scaled by appGains[i].
    /// The caller advances the ramps afterwards. Only the last `tapChannels`
    /// channels belong to taps; nil = all.
    /// Realtime-safe: no allocation, no locks. Returns frames staged
    /// (from the global pair, starting at frame `offset`, clamped to maxFrames).
    static func stage(
        inABL: UnsafeMutableAudioBufferListPointer,
        stageL: UnsafeMutablePointer<Double>,
        stageR: UnsafeMutablePointer<Double>,
        appGains: UnsafePointer<GainRamp>,
        tapChannels: Int? = nil,
        from offset: Int = 0,
        maxFrames: Int
    ) -> Int {
        var frames = 0
        var channel = 0
        var skip = 0
        if let tapChannels {
            for b in 0..<inABL.count { skip += max(Int(inABL[b].mNumberChannels), 1) }
            skip = max(skip - tapChannels, 0)
        }
        // By index, as an iterator would allocate the first time.
        for b in 0..<inABL.count {
            let buf = inABL[b]
            let n = max(Int(buf.mNumberChannels), 1)
            let first = min(skip, n)
            skip -= first
            guard let data = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let bufFrames = min(max(Int(buf.mDataByteSize) / (n * 4) - offset, 0), maxFrames)
            for ch in first..<n {
                let pair = channel / 2
                let dst = channel % 2 == 0 ? stageL : stageR
                if pair == 0 {
                    for f in 0..<bufFrames { dst[f] = finite(data[(offset + f) * n + ch]) }
                    frames = max(frames, bufFrames)
                } else if pair - 1 < RenderChain.appSlots, !appGains[pair - 1].isSilent {
                    appGains[pair - 1].forEach(min(bufFrames, frames)) { f, gain in
                        dst[f] += gain * finite(data[(offset + f) * n + ch])
                    }
                }
                channel += 1
            }
        }
        // Mono input → duplicate to both stage channels (defensive; taps are
        // created stereo).
        if channel == 1 {
            for f in 0..<frames { stageR[f] = stageL[f] }
        }
        return frames
    }

    @inline(__always)
    private static func finite(_ x: Float) -> Double { x.isFinite ? Double(x) : 0 }
}
