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
                       taps: Int = 16384) -> [Double] {
        let n = taps                    // FFT size (power of two)
        let logN = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetupD(logN, FFTRadix(kFFTRadix2)) else {
            return [1] + [Double](repeating: 0, count: taps - 1)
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

        var h = real
        // Half-Hann window over the final quarter to kill truncation ripple
        let fadeStart = taps * 3 / 4
        for i in fadeStart..<taps {
            let t = Double(i - fadeStart) / Double(taps - fadeStart)
            h[i] *= 0.5 * (1.0 + cos(.pi * t))
        }
        return h
    }
}

// MARK: - Streaming partitioned FFT convolver
//
// Overlap-save in Float64 with an internal block of 512 samples; any callback
// size works, at the cost of one block (~10.7 ms at 48 kHz) of latency.
// Stereo, shared or per-channel impulse response. Realtime-safe process():
// no allocation, no locks.
//
// Cost grows with the number of partitions, so only the first 16,384 taps use
// 512-sample blocks. The rest use 8192-sample blocks, which need 16 times
// fewer multiplications. Those blocks have 8192 samples of slack before their
// output is due, so the work is spread evenly over the small blocks between.

final class FIRConvolver {
    static let blockSize = 512
    private static let tailBlock = 8192
    /// The tail's first output is due two of its blocks after its input.
    private static let headTaps = 2 * tailBlock
    private static let ticksPerTail = tailBlock / blockSize

    private let setup: FFTSetupD
    private let heads: [PartitionBank]
    private let tails: [PartitionBank]
    private var position = 0    // samples into the current small block
    private var tick = 0        // small blocks into the current tail block

    var latency: Int { Self.blockSize }

    /// `irs`: one (mono, shared) or two (per-channel) impulse responses.
    init?(impulseResponses irs: [[Double]]) {
        guard let firstIR = irs.first, !firstIR.isEmpty,
              let setup = vDSP_create_fftsetupD(vDSP_Length(log2(Double(Self.tailBlock * 2))),
                                                FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = setup
        let length = irs.map(\.count).max()!
        func banks(_ range: Range<Int>, block: Int) -> [PartitionBank] {
            range.isEmpty ? [] : (0..<2).map {
                PartitionBank(taps: irs[min($0, irs.count - 1)], range: range, block: block, setup: setup)
            }
        }
        heads = banks(0..<min(length, Self.headTaps), block: Self.blockSize)
        tails = banks(min(length, Self.headTaps)..<length, block: Self.tailBlock)
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    /// Process planar stereo in place.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>,
                 frames: Int) {
        var done = 0
        while done < frames {
            let n = min(frames - done, Self.blockSize - position)
            exchange(heads[0], l + done, n)
            exchange(heads[1], r + done, n)
            position += n
            done += n
            if position == Self.blockSize {
                position = 0
                for ch in 0..<2 { finishBlock(ch) }
                tick = (tick + 1) % Self.ticksPerTail
            }
        }
    }

    /// Queue `n` input samples and replace them with finished output.
    private func exchange(_ head: PartitionBank, _ io: UnsafeMutablePointer<Double>, _ n: Int) {
        (head.incoming + position).update(from: io, count: n)
        io.update(from: head.output + position, count: n)
    }

    private func finishBlock(_ ch: Int) {
        let head = heads[ch]
        if !tails.isEmpty {
            (tails[ch].incoming + tick * Self.blockSize).update(from: head.incoming, count: Self.blockSize)
        }
        head.pushInput()
        head.accumulate(0..<head.partitions)
        head.finishOutput()
        guard !tails.isEmpty else { return }

        let tail = tails[ch], ready = tail.output + tick * Self.blockSize
        vDSP_vaddD(head.output, 1, ready, 1, head.output, 1, vDSP_Length(Self.blockSize))
        // An even share of the previous tail block's work, then swap blocks.
        tail.accumulate(tail.partitions * tick / Self.ticksPerTail
                        ..< tail.partitions * (tick + 1) / Self.ticksPerTail)
        if tick == Self.ticksPerTail - 1 {
            tail.finishOutput()
            tail.pushInput()
        }
    }
}

/// One channel of uniformly partitioned convolution at one block size. Spectra
/// are `partitions` consecutive packed real FFTs of `block` bins, in flat
/// buffers that vDSP can stream through: bin 0 holds DC in the real part and
/// Nyquist in the imaginary part (vDSP's real-FFT layout).
private final class PartitionBank {
    let partitions: Int
    private let block: Int
    private let logN: vDSP_Length
    private let setup: FFTSetupD
    private let irReal, irImag, histReal, histImag: UnsafeMutablePointer<Double>
    private let accReal, accImag, time: UnsafeMutablePointer<Double>
    /// Previous block, then the block being filled.
    private let input: UnsafeMutablePointer<Double>
    private var newest = 0      // partition slot of the newest input spectrum
    private var dc = 0.0, nyquist = 0.0

    /// Where the caller writes the next `block` samples.
    var incoming: UnsafeMutablePointer<Double> { input + block }
    /// The last finished block.
    let output: UnsafeMutablePointer<Double>

    init(taps: [Double], range: Range<Int>, block: Int, setup: FFTSetupD) {
        self.block = block
        self.setup = setup
        logN = vDSP_Length(log2(Double(block * 2)))
        partitions = (range.count + block - 1) / block
        func zeros(_ count: Int) -> UnsafeMutablePointer<Double> {
            let p = UnsafeMutablePointer<Double>.allocate(capacity: count)
            p.initialize(repeating: 0, count: count)
            return p
        }
        let spectra = partitions * block
        irReal = zeros(spectra); irImag = zeros(spectra)
        histReal = zeros(spectra); histImag = zeros(spectra)
        accReal = zeros(block); accImag = zeros(block)
        time = zeros(block * 2)
        input = zeros(block * 2)
        output = zeros(block)

        for p in 0..<partitions {
            let start = range.lowerBound + p * block
            for i in 0..<block {
                time[i] = start + i < min(range.upperBound, taps.count) ? taps[start + i] : 0
            }
            forward(time, irReal + p * block, irImag + p * block)
        }
        // vDSP's forward real FFT scales by 2 (applied to both the IR and the
        // input) and its inverse by the FFT size; undo all of it here.
        var scale = 1 / Double(4 * block * 2)
        vDSP_vsmulD(irReal, 1, &scale, irReal, 1, vDSP_Length(spectra))
        vDSP_vsmulD(irImag, 1, &scale, irImag, 1, vDSP_Length(spectra))
    }

    deinit {
        for p in [irReal, irImag, histReal, histImag, accReal, accImag, time, input, output] {
            p.deallocate()
        }
    }

    /// Take the filled `incoming` block into the history.
    func pushInput() {
        newest = (newest + 1) % partitions
        forward(input, histReal + newest * block, histImag + newest * block)
        input.update(from: incoming, count: block)
    }

    /// Add some partitions' share of the output. The packed bin 0 is two real
    /// products rather than one complex one, so it is summed separately.
    func accumulate(_ range: Range<Int>) {
        var acc = DSPDoubleSplitComplex(realp: accReal, imagp: accImag)
        for p in range {
            let h = (newest >= p ? newest - p : newest - p + partitions) * block
            let f = p * block
            var hist = DSPDoubleSplitComplex(realp: histReal + h, imagp: histImag + h)
            var ir = DSPDoubleSplitComplex(realp: irReal + f, imagp: irImag + f)
            vDSP_zvmaD(&hist, 1, &ir, 1, &acc, 1, &acc, 1, vDSP_Length(block))
            dc += histReal[h] * irReal[f]
            nyquist += histImag[h] * irImag[f]
        }
    }

    /// Turn the accumulated spectrum into `output` and start a new one.
    func finishOutput() {
        accReal[0] = dc
        accImag[0] = nyquist
        var acc = DSPDoubleSplitComplex(realp: accReal, imagp: accImag)
        vDSP_fft_zripD(setup, &acc, 1, logN, FFTDirection(FFT_INVERSE))
        time.withMemoryRebound(to: DSPDoubleComplex.self, capacity: block) {
            vDSP_ztocD(&acc, 1, $0, 2, vDSP_Length(block))
        }
        output.update(from: time + block, count: block)   // the valid half
        vDSP_vclrD(accReal, 1, vDSP_Length(block))
        vDSP_vclrD(accImag, 1, vDSP_Length(block))
        dc = 0
        nyquist = 0
    }

    /// Packed real FFT of `block * 2` samples.
    private func forward(_ x: UnsafePointer<Double>, _ re: UnsafeMutablePointer<Double>,
                         _ im: UnsafeMutablePointer<Double>) {
        var split = DSPDoubleSplitComplex(realp: re, imagp: im)
        x.withMemoryRebound(to: DSPDoubleComplex.self, capacity: block) {
            vDSP_ctozD($0, 2, &split, 1, vDSP_Length(block))
        }
        vDSP_fft_zripD(setup, &split, 1, logN, FFTDirection(FFT_FORWARD))
    }
}
