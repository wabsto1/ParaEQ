import Accelerate
import AVFoundation
import Foundation

/// An impulse response as decoded from its file, at the file's own rate.
/// Kept unmodified so every engine rate converts from the original rather
/// than from an already-resampled copy.
struct ImpulseResponse {
    let channels: [[Double]]     // 1 (shared) or 2 (per-channel), equally long
    let sampleRate: Double
}

/// Loads impulse-response audio files for the convolution stage and converts
/// them to the engine rate.
enum IRLoader {
    /// Longest response used, the same at every rate. Longer ones are cut.
    static let maxSeconds = 3.0

    struct LoadError: LocalizedError {
        let errorDescription: String?
        init(_ msg: String) { errorDescription = msg }
    }

    static func load(url: URL) throws -> ImpulseResponse {
        // Exact for float files. Apple's reader rounds 32-bit integer ones to
        // Float32 on the way, an error of about -157 dB.
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat64, interleaved: false)
        let format = file.processingFormat
        // Only 1–2 channels are ever used; a hostile header claiming
        // hundreds of channels would multiply the read-buffer allocation.
        guard format.channelCount >= 1, format.channelCount <= 8 else {
            throw LoadError("Unsupported channel count (\(format.channelCount))")
        }
        guard (8000...768_000).contains(format.sampleRate) else {
            throw LoadError("Unsupported sample rate (\(format.sampleRate) Hz)")
        }
        let frames = AVAudioFrameCount(min(file.length, 2_400_000))   // 3 s at 768 kHz
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw LoadError("Empty or unreadable audio file")
        }
        try file.read(into: buffer)
        let n = Int(buffer.frameLength)
        let channels = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            .prefix(2).compactMap { buf in
                buf.mData.map { Array(UnsafeBufferPointer(start: $0.assumingMemoryBound(to: Double.self), count: n)) }
            }
        guard n > 0, !channels.isEmpty else { throw LoadError("No audio data in IR file") }
        guard channels.allSatisfy({ $0.allSatisfy(\.isFinite) }) else {
            throw LoadError("The IR file contains invalid samples")
        }
        return ImpulseResponse(channels: channels, sampleRate: format.sampleRate)
    }

    /// Convert to `targetSampleRate`, preserving the filter's gain. `wasCut`
    /// means the response was longer than `maxSeconds`; an ending too quiet
    /// to matter does not count.
    static func taps(for ir: ImpulseResponse, targetSampleRate: Double) -> (taps: [[Double]], wasCut: Bool) {
        let used = significantLength(ir.channels), limit = Int(ir.sampleRate * maxSeconds)
        let source = ir.channels.map { Array($0.prefix(min(used, limit))) }
        return (resample(source, from: ir.sampleRate, to: targetSampleRate), used > limit)
    }

    /// Samples up to the point where all that follows is 140 dB below the whole.
    private static func significantLength(_ channels: [[Double]]) -> Int {
        channels.map { x in
            let floor = vDSP.sumOfSquares(x) * 1e-14
            var tail = 0.0
            return 1 + (x.indices.last { tail += x[$0] * x[$0]; return tail > floor } ?? 0)
        }.max() ?? 0
    }

    /// Kaiser-windowed sinc interpolation, flat to 20 kHz (within −125 dB)
    /// from 44.1 kHz up.
    ///
    /// AVAudioConverter is not suited to filters: it drops the ripple that
    /// belongs before the first sample, which costs up to 4 dB of level when
    /// an IR starts abruptly. Here such an IR is delayed by the length of
    /// that ripple instead, at most 64 source samples (1.5 ms at 44.1 kHz).
    ///
    /// Output sample n sits at source position n·M/L, so only L different
    /// sets of weights are needed. Unusual rates would need very many; the
    /// nearest ratio with fewer is off by about one part per million at most.
    static func resample(_ channels: [[Double]], from source: Double, to target: Double) -> [[Double]] {
        let a = Int(source.rounded()), b = Int(target.rounded())
        guard a != b, a > 0, b > 0, let count = channels.first?.count, count > 0 else { return channels }
        func gcd(_ x: Int, _ y: Int) -> Int { y == 0 ? x : gcd(y, x % y) }
        var L = b / gcd(a, b), M = a / gcd(a, b)
        let cutoff = min(1, Double(b) / Double(a))      // of the source Nyquist
        let half = Int((64 / cutoff).rounded(.up)), width = 2 * half
        let maxL = 1_500_000 / width
        if L > maxL {
            func ratio(_ l: Int) -> (M: Int, error: Double) {
                let exact = Double(a) * Double(l) / Double(b), m = max(1, exact.rounded())
                return (Int(m), abs(exact - m) / Double(l))
            }
            L = (1...maxL).min { ratio($0).error < ratio($1).error }!
            M = ratio(L).M
        }
        let beta = 12.0, i0 = bessel0(beta)
        // Fewer taps per second would lower the filter's gain; b/a undoes it.
        let gain = cutoff * Double(a) / Double(b)
        var weights = [Double](repeating: 0, count: L * width)
        for phase in 0..<L {
            for k in 0..<width {
                let t = Double(k - half + 1) - Double(phase) / Double(L)
                let u = t / Double(half), x = .pi * t * cutoff
                guard abs(u) < 1 else { continue }
                weights[phase * width + k] = gain * (x == 0 ? 1 : sin(x) / x)
                    * bessel0(beta * (1 - u * u).squareRoot()) / i0
            }
        }

        let lead = half * L / M                         // outputs before time 0
        let total = lead + (count * L + M - 1) / M + lead
        let out = channels.map { x -> [Double] in
            let pad = [Double](repeating: 0, count: width * 2)
            let padded = pad + x + pad
            return padded.withUnsafeBufferPointer { p in weights.withUnsafeBufferPointer { w in
                (0..<total).map { n in
                    let position = (n - lead) * M
                    let whole = Int((Double(position) / Double(L)).rounded(.down))
                    var y = 0.0
                    vDSP_dotprD(p.baseAddress! + pad.count + whole - half + 1, 1,
                                w.baseAddress! + (position - whole * L) * width, 1, &y, vDSP_Length(width))
                    return y
                }
            } }
        }
        // Keep only as much of the lead-in as this response needs.
        let floor = 1e-7 * (out.flatMap { $0 }.map(abs).max() ?? 0)
        let skip = (0..<lead).first { n in out.contains { abs($0[n]) > floor } } ?? lead
        return out.map { Array($0[skip...]) }
    }

    /// Modified Bessel function of the first kind, order 0.
    private static func bessel0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > sum * 1e-17 {
            term *= (x / 2 / k) * (x / 2 / k)
            sum += term
            k += 1
        }
        return sum
    }
}
