import Accelerate
import Foundation

// MARK: - GraphicEQ node

struct GraphicEQNode: Codable, Equatable {
    var frequency: Float
    var gainDB: Float

    /// Node lists come from untrusted text (imports, downloads, persisted
    /// JSON): drop non-finite values, clamp ranges, cap the count — the FIR
    /// design cost and `exp()` in the cepstral step must stay bounded.
    static func sanitized(_ nodes: [GraphicEQNode]) -> [GraphicEQNode] {
        nodes.prefix(512).compactMap { n in
            guard n.frequency.isFinite, n.gainDB.isFinite, n.frequency > 0
            else { return nil }
            return GraphicEQNode(frequency: min(n.frequency, 24000),
                                 gainDB: min(max(n.gainDB, -48), 48))
        }
    }
}

// MARK: - Minimum-phase FIR design (cepstral method)
//
// Same approach as Equalizer APO's GraphicEQ: build the target magnitude on
// an FFT grid (log-frequency interpolation between nodes, flat outside),
// convert to minimum phase via the real cepstrum, take the first `taps`
// samples with a half-Hann tail window. Minimum phase keeps latency near
// zero (a linear-phase FIR of this length would add ~170 ms).

enum MinPhaseFIR {

    /// dB gain at `freq` from log-frequency linear interpolation of nodes.
    static func targetGainDB(nodes: [GraphicEQNode], atFrequency freq: Double) -> Double {
        targetGainDB(sortedNodes: nodes.sorted { $0.frequency < $1.frequency },
                     atFrequency: freq)
    }

    /// Same, for callers that evaluate many frequencies: sort once, not per call.
    static func targetGainDB(sortedNodes sorted: [GraphicEQNode],
                             atFrequency freq: Double) -> Double {
        guard let first = sorted.first, let last = sorted.last else { return 0 }
        if freq <= Double(first.frequency) { return Double(first.gainDB) }
        if freq >= Double(last.frequency) { return Double(last.gainDB) }
        for i in 1..<sorted.count {
            let f0 = Double(sorted[i - 1].frequency)
            let f1 = Double(sorted[i].frequency)
            if freq <= f1 {
                let t = (log(freq) - log(f0)) / (log(f1) - log(f0))
                return Double(sorted[i - 1].gainDB)
                    + t * (Double(sorted[i].gainDB) - Double(sorted[i - 1].gainDB))
            }
        }
        return Double(last.gainDB)
    }

    /// Design a minimum-phase FIR realizing the node curve.
    static func design(nodes: [GraphicEQNode], sampleRate: Double,
                       taps: Int = 16384) -> [Float] {
        let n = taps                    // FFT size (power of two)
        let logN = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetupD(logN, FFTRadix(kFFTRadix2)) else {
            return [1] + [Float](repeating: 0, count: taps - 1)
        }
        defer { vDSP_destroy_fftsetupD(setup) }

        // 1. Target log-magnitude on the FFT grid (Hermitian-symmetric).
        let sorted = nodes.sorted { $0.frequency < $1.frequency }
        var logMag = [Double](repeating: 0, count: n)
        for k in 0...(n / 2) {
            let freq = Double(k) * sampleRate / Double(n)
            let dB = targetGainDB(sortedNodes: sorted, atFrequency: max(freq, 1.0))
            let lm = dB * log(10.0) / 20.0      // ln of linear magnitude
            logMag[k] = lm
            if k > 0 && k < n / 2 { logMag[n - k] = lm }
        }

        // Complex FFT helpers (imag = 0 layout; design-time only, cost is fine)
        var real = [Double](repeating: 0, count: n)
        var imag = [Double](repeating: 0, count: n)

        func fft(_ dir: FFTDirection) {
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPDoubleSplitComplex(realp: rp.baseAddress!,
                                                      imagp: ip.baseAddress!)
                    vDSP_fft_zipD(setup, &split, 1, logN, dir)
                }
            }
        }

        // 2. Real cepstrum = IFFT(log |H|)
        real = logMag
        imag = [Double](repeating: 0, count: n)
        fft(FFTDirection(FFT_INVERSE))
        var scale = 1.0 / Double(n)
        vDSP_vsmulD(real, 1, &scale, &real, 1, vDSP_Length(n))
        vDSP_vsmulD(imag, 1, &scale, &imag, 1, vDSP_Length(n))

        // 3. Fold: keep c[0] and c[n/2], double 1..n/2-1, zero the rest
        for k in 1..<(n / 2) { real[k] *= 2 }
        for k in (n / 2 + 1)..<n { real[k] = 0 }
        imag = [Double](repeating: 0, count: n)

        // 4. Back to frequency domain: complex log-spectrum → exp → spectrum
        fft(FFTDirection(FFT_FORWARD))
        for k in 0..<n {
            let m = exp(real[k])
            real[k] = m * cos(imag[k])
            imag[k] = m * sin(imag[k])
        }

        // 5. Impulse response = IFFT(spectrum), first `taps` samples
        fft(FFTDirection(FFT_INVERSE))
        vDSP_vsmulD(real, 1, &scale, &real, 1, vDSP_Length(n))

        var h = (0..<taps).map { Float(real[$0]) }
        // Half-Hann window over the final quarter to kill truncation ripple
        let fadeStart = taps * 3 / 4
        for i in fadeStart..<taps {
            let t = Double(i - fadeStart) / Double(taps - fadeStart)
            h[i] *= Float(0.5 * (1.0 + cos(.pi * t)))
        }
        return h
    }
}

// MARK: - Streaming partitioned FFT convolver
//
// Uniform-partition overlap-save with a fixed internal block of 512 samples;
// any callback size works, at the cost of one block (~10.7 ms at 48 kHz) of
// latency. Stereo, shared or per-channel impulse response. Realtime-safe
// process(): no allocation, no locks.
//
// The per-partition multiply-add dominates for long IRs (a 0.5 s IR at
// 192 kHz has 188 partitions per channel per block), so spectra are packed
// real FFTs in flat buffers that vDSP can stream through.

final class FIRConvolver {
    static let blockSize = 512
    static let maxTaps = 131_072
    private let block = FIRConvolver.blockSize
    private let logN: vDSP_Length
    private let setup: FFTSetup
    private let partitions: Int

    /// Everything one channel needs. Spectra are `partitions` consecutive
    /// packed spectra of `block` bins: bin 0 holds DC in the real part and
    /// Nyquist in the imaginary part (vDSP's real-FFT layout).
    private struct Channel {
        let irReal, irImag: UnsafeMutablePointer<Float>
        let histReal, histImag: UnsafeMutablePointer<Float>
        /// Previous block, then the block being filled.
        let input: UnsafeMutablePointer<Float>
        /// Finished block being played out.
        let output: UnsafeMutablePointer<Float>
    }
    private let channels: [Channel]
    private let accReal, accImag, time: UnsafeMutablePointer<Float>
    private var histIdx = 0     // partition slot of the newest input spectrum
    private var position = 0    // samples into the current block

    var latency: Int { block }

    /// `irs`: one (mono, shared) or two (per-channel) impulse responses.
    init?(impulseResponses irs: [[Float]]) {
        guard let firstIR = irs.first, !firstIR.isEmpty else { return nil }
        logN = vDSP_Length(log2(Double(Self.blockSize * 2)))
        guard let s = vDSP_create_fftsetup(logN, FFTRadix(kFFTRadix2)) else { return nil }
        setup = s
        partitions = (min(irs.map(\.count).max()!, Self.maxTaps) + Self.blockSize - 1) / Self.blockSize

        func zeros(_ count: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
            p.initialize(repeating: 0, count: count)
            return p
        }
        let block = Self.blockSize, spectra = partitions * block
        channels = (0..<2).map { _ in
            Channel(irReal: zeros(spectra), irImag: zeros(spectra),
                    histReal: zeros(spectra), histImag: zeros(spectra),
                    input: zeros(block * 2), output: zeros(block))
        }
        accReal = zeros(block)
        accImag = zeros(block)
        time = zeros(block * 2)

        // vDSP's forward real FFT scales by 2 (applied to both the IR and the
        // input) and its inverse by the FFT size; undo all of it here.
        var scale = 1 / Float(4 * block * 2)
        for (ch, c) in channels.enumerated() {
            let ir = irs[min(ch, irs.count - 1)]
            for p in 0..<partitions {
                let start = p * block
                for i in 0..<(block * 2) {
                    time[i] = i < block && start + i < ir.count ? ir[start + i] : 0
                }
                forward(time, c.irReal + start, c.irImag + start)
            }
            vDSP_vsmul(c.irReal, 1, &scale, c.irReal, 1, vDSP_Length(spectra))
            vDSP_vsmul(c.irImag, 1, &scale, c.irImag, 1, vDSP_Length(spectra))
        }
    }

    deinit {
        for c in channels {
            for p in [c.irReal, c.irImag, c.histReal, c.histImag, c.input, c.output] { p.deallocate() }
        }
        for p in [accReal, accImag, time] { p.deallocate() }
        vDSP_destroy_fftsetup(setup)
    }

    /// Process planar stereo in place.
    func process(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>,
                 frames: Int) {
        var done = 0
        while done < frames {
            let n = min(frames - done, block - position)
            exchange(channels[0], l + done, n)
            exchange(channels[1], r + done, n)
            position += n
            done += n
            if position == block {
                position = 0
                histIdx = (histIdx + 1) % partitions
                convolveBlock(channels[0])
                convolveBlock(channels[1])
            }
        }
    }

    /// Queue `n` input samples and replace them with finished output.
    private func exchange(_ c: Channel, _ io: UnsafeMutablePointer<Float>, _ n: Int) {
        (c.input + block + position).update(from: io, count: n)
        io.update(from: c.output + position, count: n)
    }

    private func convolveBlock(_ c: Channel) {
        // Overlap-save frame: [previous block | current block]
        forward(c.input, c.histReal + histIdx * block, c.histImag + histIdx * block)
        c.input.update(from: c.input + block, count: block)

        // Accumulate partitions × history. The packed bin 0 is two real
        // products rather than one complex one, so it is summed separately.
        let n = vDSP_Length(block)
        vDSP_vclr(accReal, 1, n)
        vDSP_vclr(accImag, 1, n)
        var acc = DSPSplitComplex(realp: accReal, imagp: accImag)
        var dc: Float = 0, nyquist: Float = 0
        for p in 0..<partitions {
            let h = (histIdx >= p ? histIdx - p : histIdx - p + partitions) * block
            let f = p * block
            var hist = DSPSplitComplex(realp: c.histReal + h, imagp: c.histImag + h)
            var ir = DSPSplitComplex(realp: c.irReal + f, imagp: c.irImag + f)
            vDSP_zvma(&hist, 1, &ir, 1, &acc, 1, &acc, 1, n)
            dc += c.histReal[h] * c.irReal[f]
            nyquist += c.histImag[h] * c.irImag[f]
        }
        accReal[0] = dc
        accImag[0] = nyquist

        // Overlap-save: the second half is valid output
        vDSP_fft_zrip(setup, &acc, 1, logN, FFTDirection(FFT_INVERSE))
        time.withMemoryRebound(to: DSPComplex.self, capacity: block) {
            vDSP_ztoc(&acc, 1, $0, 2, n)
        }
        c.output.update(from: time + block, count: block)
    }

    /// Packed real FFT of `block * 2` samples.
    private func forward(_ x: UnsafePointer<Float>, _ re: UnsafeMutablePointer<Float>,
                         _ im: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        x.withMemoryRebound(to: DSPComplex.self, capacity: block) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(block))
        }
        vDSP_fft_zrip(setup, &split, 1, logN, FFTDirection(FFT_FORWARD))
    }
}
