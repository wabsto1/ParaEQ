import AVFoundation
import Foundation

/// An impulse response as decoded from its file, at the file's own rate.
/// Kept unmodified so every engine rate converts from the original rather
/// than from an already-resampled copy.
struct ImpulseResponse {
    let channels: [[Float]]      // 1 (shared) or 2 (per-channel)
    let sampleRate: Double
}

/// Loads impulse-response audio files for the convolution stage and converts
/// them to the engine rate.
enum IRLoader {
    struct LoadError: LocalizedError {
        let errorDescription: String?
        init(_ msg: String) { errorDescription = msg }
    }

    static func load(url: URL) throws -> ImpulseResponse {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        // Only 1–2 channels are ever used; a hostile header claiming
        // hundreds of channels would multiply the read-buffer allocation.
        guard format.channelCount >= 1, format.channelCount <= 8 else {
            throw LoadError("Unsupported channel count (\(format.channelCount))")
        }
        let frames = AVAudioFrameCount(min(file.length, 2_000_000))
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw LoadError("Empty or unreadable audio file")
        }
        try file.read(into: buffer)
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else {
            throw LoadError("No audio data in IR file")
        }
        let n = Int(buffer.frameLength)
        let channels = (0..<min(Int(format.channelCount), 2)).map { ch in
            Array(UnsafeBufferPointer(start: data[ch], count: n))
        }
        return ImpulseResponse(channels: channels, sampleRate: format.sampleRate)
    }

    /// Convert to `targetSampleRate`, preserving the filter's gain.
    ///
    /// Resampling keeps the waveform's amplitude but changes how many taps
    /// get summed, so the convolution gain would scale with the rate ratio
    /// (+6.8 dB for a 44.1 kHz IR at 96 kHz) without the compensation here.
    static func taps(for ir: ImpulseResponse, targetSampleRate: Double,
                     maxTaps: Int = 131_072) throws -> [[Float]] {
        guard abs(ir.sampleRate - targetSampleRate) > 0.5 else {
            return ir.channels.map { Array($0.prefix(maxTaps)) }
        }
        let frames = ir.channels[0].count
        let channelCount = AVAudioChannelCount(ir.channels.count)
        guard let srcFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: ir.sampleRate,
                channels: channelCount, interleaved: false),
              let dstFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate,
                channels: channelCount, interleaved: false),
              let converter = AVAudioConverter(from: srcFormat, to: dstFormat),
              let src = AVAudioPCMBuffer(
                pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(frames)),
              let dst = AVAudioPCMBuffer(
                pcmFormat: dstFormat,
                frameCapacity: AVAudioFrameCount(
                    Double(frames) * targetSampleRate / ir.sampleRate) + 1024),
              let srcData = src.floatChannelData, let dstData = dst.floatChannelData
        else { throw LoadError("Could not resample IR to \(Int(targetSampleRate)) Hz") }

        src.frameLength = AVAudioFrameCount(frames)
        for (ch, samples) in ir.channels.enumerated() {
            for i in 0..<frames { srcData[ch][i] = samples[i] }
        }

        var fed = false
        var convErr: NSError?
        converter.convert(to: dst, error: &convErr) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return src
        }
        if let convErr { throw convErr }
        guard dst.frameLength > 0 else {
            throw LoadError("Could not resample IR to \(Int(targetSampleRate)) Hz")
        }

        let gain = Float(ir.sampleRate / targetSampleRate)
        let n = min(Int(dst.frameLength), maxTaps)
        return (0..<ir.channels.count).map { ch in
            (0..<n).map { dstData[ch][$0] * gain }
        }
    }
}
