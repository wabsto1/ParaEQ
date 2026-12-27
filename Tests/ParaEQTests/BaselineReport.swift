import XCTest
@testable import ParaEQ

/// Writes the measured baseline as Markdown. Skipped unless
/// PARAEQ_BASELINE_OUT is set; run it through `scripts/baseline.sh`, which
/// uses a release build (debug timings are meaningless).
final class BaselineReport: XCTestCase {
    private var out = ""

    func testWriteReport() throws {
        guard let path = ProcessInfo.processInfo.environment["PARAEQ_BASELINE_OUT"] else {
            throw XCTSkip("set PARAEQ_BASELINE_OUT to write the baseline report")
        }
        precision(); coefficientError(); otherStages(); latency(); liveEdits(); referenceRate(); headroom(); adaptive(); protection(); peaks(); recovery()
        performance(); impulseResponseCost()
        try out.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func section(_ title: String, _ note: String, _ header: [String], _ rows: [[String]]) {
        out += "\n## \(title)\n\n\(note)\n\n| " + header.joined(separator: " | ") + " |\n|"
            + String(repeating: "---|", count: header.count) + "\n"
            + rows.map { "| " + $0.joined(separator: " | ") + " |\n" }.joined()
    }
    private func f(_ x: Double, _ digits: Int = 1) -> String {
        x == -.infinity ? "exact" : String(format: "%.\(digits)f", x)
    }
    private func chain(_ edit: (inout OfflineChain.Config) -> Void) -> OfflineChain {
        var c = OfflineChain.Config(); edit(&c); return OfflineChain(c)!
    }

    private func precision() {
        var rows: [[String]] = []
        for (name, bands) in Profiles.all {
            for fs in Profiles.rates {
                let n = Int(fs * 2)
                let sweep = Signals.sweep(amplitude: 0.25, count: n, sampleRate: fs)
                let noise = Signals.noise(amplitude: 0.25, count: n)
                let sections = ReferenceDSP.sections(bands, sampleRate: fs)
                let ref = ReferenceDSP.biquads(sweep, sections: sections)
                let c = chain { $0.bands = bands; $0.limiter = false; $0.sampleRate = fs }
                let y = c.run(sweep, sweep).l
                let rounded = ReferenceDSP.biquads(sweep, sections: ReferenceDSP.singlePrecision(sections))
                let vd = ReferenceDSP.vDSPDouble(sweep, sections: sections)
                let yn = chain { $0.bands = bands; $0.limiter = false; $0.sampleRate = fs }.run(noise, noise).l
                rows.append([name, "\(Int(fs))", f(Metrics.residualDB(y, ref)),
                             f(Metrics.residualDB(yn, ReferenceDSP.biquads(noise, sections: sections))),
                             f(Metrics.residualDB(y, rounded)),
                             f(Metrics.dB(Metrics.rms(zip(vd, ref).map { $0 - $1 })))])
            }
        }
        section("Parametric EQ residual",
                "RMS difference from a double-precision reference, dBFS. Input peaks at −12 dBFS. "
                + "\"Arithmetic only\" compares against a reference using coefficients rounded to Float.",
                ["Profile", "Rate", "Sweep", "Noise", "Sweep, arithmetic only", "vDSP double vs reference"], rows)
    }

    private func coefficientError() {
        var rows: [[String]] = []
        let freqs = (0..<4000).map { 20 * pow(1000, Double($0) / 3999) }
        for (name, bands) in Profiles.all {
            for fs in Profiles.rates {
                let a = ReferenceDSP.sections(bands, sampleRate: fs), b = ReferenceDSP.singlePrecision(a)
                var worst = (0.0, 0.0)
                for q in freqs {
                    let d = zip(a, b).reduce(0.0) {
                        $0 + $1.1.magnitudeDB(atFrequency: q, sampleRate: fs) - $1.0.magnitudeDB(atFrequency: q, sampleRate: fs)
                    }
                    if abs(d) > abs(worst.0) { worst = (d, q) }
                }
                rows.append([name, "\(Int(fs))", worst.1 == 0 ? "none" : String(format: "%+.4f", worst.0),
                             worst.1 == 0 ? "–" : f(worst.1, 0)])
            }
        }
        section("Response error from rounding coefficients to Float",
                "Largest magnitude error between 20 Hz and 20 kHz, calculated from the coefficients.",
                ["Profile", "Rate", "Worst error (dB)", "At (Hz)"], rows)
    }

    private func otherStages() {
        let l = Signals.noise(amplitude: 0.25, count: 24000), r = Signals.noise(amplitude: 0.25, count: 24000, seed: 7)
        let ir = Signals.ir(amplitude: 0.05, count: 1300)
        let fir = FIRConvolver(impulseResponses: [ir])!
        let conv = OfflineChain.runStage(l, r, fir.process)
        var rows = [["FIR convolver, 1300 taps", f(Metrics.residualDB(conv.l, ReferenceDSP.convolve(l, ir, latency: fir.latency)))]]
        for (name, mode, cutoff) in [("Crossfeed, Chu Moy", CrossfeedMode.chuMoy, Float(700)), ("Crossfeed, Jan Meier", .janMeier, 650)] {
            let y = OfflineChain.runStage(l, r, Crossfeed(mode: mode, sampleRate: 48000).process)
            rows.append([name, f(Metrics.residualDB(y.l, ReferenceDSP.crossfeed(l, r, cutoff: cutoff, sampleRate: 48000).l))])
        }
        let loud = Signals.noise(amplitude: 2, count: 24000)
        rows.append(["Limiter, input peaking at +6 dBFS", f(Metrics.residualDB(OfflineChain.runStage(loud, r, Limiter(sampleRate: 48000).process).l,
                                                                               ReferenceDSP.limiter(loud, r, sampleRate: 48000).l))])
        section("Other stages, run alone", "RMS difference from double-precision references at 48 kHz, white noise peaking at −12 dBFS unless noted.",
                ["Stage", "Residual (dBFS)"], rows)
    }

    private func latency() {
        var rows: [[String]] = []
        func delay(_ edit: (inout OfflineChain.Config) -> Void) -> Int {
            let x = Signals.impulse(amplitude: 0.5, count: 8192)
            return chain(edit).run(x, x).l.enumerated().max { abs($0.element) < abs($1.element) }!.offset
        }
        for fs in Profiles.rates {
            func cell(_ n: Int) -> String { "\(n) (\(f(Double(n) / fs * 1000, 2)) ms)" }
            rows.append(["\(Int(fs))", cell(delay { $0.sampleRate = fs; $0.limiter = false }),
                         cell(delay { $0.sampleRate = fs; $0.bypassed = true }),
                         cell(delay { $0.sampleRate = fs }),
                         cell(delay { $0.sampleRate = fs; $0.impulseResponses = [[1]] })])
        }
        section("Added latency", "Samples from an input impulse to the output peak, excluding device and callback buffering.",
                ["Rate", "EQ only (no limiter)", "Bypass", "Default (EQ + limiter)", "With FIR stage"], rows)
    }

    private func liveEdits() {
        var rows: [[String]] = []
        func b(_ q: Float, _ g: Float, _ w: Float) -> [EQBand] { [Profiles.band(q, g, w)] }
        let cases: [(String, [EQBand], [EQBand])] = [
            ("1 kHz: 0 → +6 dB", b(1000, 0, 1.41), b(1000, 6, 1.41)),
            ("1 kHz: 0 → +0.5 dB", b(1000, 0, 1.41), b(1000, 0.5, 1.41)),
            ("1 kHz: −12 → +12 dB", b(1000, -12, 1.41), b(1000, 12, 1.41)),
            ("40 Hz: 0 → +6 dB", b(40, 0, 1), b(40, 6, 1)),
            ("40 → 60 Hz at +6 dB", b(40, 6, 1), b(60, 6, 1)),
            ("8 kHz: 0 → +12 dB", b(8000, 0, 1.41), b(8000, 12, 1.41)),
            ("2 → 4 kHz at +6 dB", b(2000, 6, 1.41), b(4000, 6, 1.41)),
        ]
        for fs in [48000.0, 192000] {
            for (name, old, new) in cases {
                let tone = Double(new[0].frequency), n = Int(fs) / 512 * 512 * 2, edit = Int(fs / 2) / 512 * 512
                let x = Signals.sine(tone, amplitude: 0.1, count: n, sampleRate: fs)
                let c = chain { $0.bands = old; $0.limiter = false; $0.sampleRate = fs }
                let y = c.run(x, x) { if $0 == edit { c.eq.update(bands: new) } }.l
                let fresh = chain { $0.bands = new; $0.limiter = false; $0.sampleRate = fs }.run(x, x).l
                let tail = (n - Int(fs / 4))..<n
                // Settled: last time the output strays more than 1% of its
                // final peak from what a chain built with the new bands gives.
                let final = Metrics.peak(Array(fresh[tail]))
                let last = (edit..<n).last { abs(Double(y[$0] - fresh[$0])) > 0.01 * final } ?? edit
                // Worst sample-to-sample acceleration around the edit,
                // relative to the larger steady state either side of it.
                func jerk(_ r: Range<Int>) -> Double {
                    r.map { abs(Double(y[$0 + 1]) - 2 * Double(y[$0]) + Double(y[$0 - 1])) }.max()!
                }
                let steady = max(jerk(edit - 4096..<edit - 1), jerk(n - 4096..<n - 1))
                let bend = jerk(edit - 1..<edit + Int(fs / 10))
                rows.append(["\(Int(fs))", name, f(Double(last - edit) / fs * 1000, 1),
                             f(Metrics.residualDB(y, fresh.map(Double.init), range: tail)),
                             "×" + f(bend / steady, 2), f(Metrics.dB(bend))])
            }
        }
        section("Live edits", "A sine at the band's new frequency, −20 dBFS, edited mid-stream. Peak bend is the "
                + "sharpest waveform bend (second difference) after the edit: ×1 of steady state means no discontinuity.",
                ["Rate", "Edit", "Settles within 1% (ms)", "Final residual vs fresh chain (dBFS)", "Peak bend", "Peak bend (dBFS)"], rows)
    }

    private func referenceRate() {
        var rows: [[String]] = []
        func b(_ q: Float, _ g: Float, _ w: Float, _ t: FilterType = .parametric) -> [EQBand] { [Profiles.band(q, g, w, t)] }
        let cases = Profiles.all + [
            ("+12 dB at 16 kHz, Q 1.41", b(16000, 12, 1.41)), ("−12 dB at 16 kHz, Q 1.41", b(16000, -12, 1.41)),
            ("+6 dB high shelf at 10 kHz", b(10000, 6, 0.7, .highShelf)), ("−9 dB high shelf at 16 kHz, Q 1.41", b(16000, -9, 1.41, .highShelf)),
            ("Low pass at 8 kHz", b(8000, 0, 0.707, .lowPass)), ("LR24 low pass at 2 kHz", b(2000, 0, 0.707, .lrLowPass24)),
            ("High pass at 8 kHz", b(8000, 0, 0.707, .highPass)), ("Band pass at 1 kHz", b(1000, 0, 1.41, .bandPass)),
            ("Notch at 8 kHz, Q 5", b(8000, 0, 5, .bandStop)), ("−12 dB at 20 kHz, Q 0.7", b(20000, -12, 0.7)),
        ]
        for (name, bands) in cases {
            rows.append([name] + Profiles.rates.filter { $0 != 48000 }.map { fs in
                func error(_ sections: [BiquadCoefficients]) -> (max: Double, rms: Double) {
                    let target = bands.flatMap { BiquadCoefficients.cascade(for: $0, sampleRate: 48000) }
                    let points = (0..<1000).map { i -> (Double, Double) in
                        let q = 20 * pow(900, Double(i) / 999), want = target.magnitudeDB(atFrequency: q, sampleRate: 48000)
                        return (want, sections.magnitudeDB(atFrequency: q, sampleRate: fs) - want)
                    }
                    let floor = points.map(\.0).max()! - 40
                    let e = points.filter { $0.0 >= floor }.map(\.1)
                    return (e.map(abs).max()!, Metrics.rms(e))
                }
                let design = FilterDesign(sampleRate: fs, referenceRate: 48000)
                let native = error(FilterDesign(sampleRate: fs).sections(for: bands)), fit = error(design.sections(for: bands))
                let fell = design.accuracy(for: bands)!.fallbacks > 0 ? " (fallback)" : ""
                return "\(f(native.max, 2)) → \(f(fit.max, 2)), rms \(f(fit.rms, 3))\(fell)"
            })
        }
        section("Reference-rate design", "Largest deviation from the 48 kHz response in dB, 20 Hz to 18 kHz, leaving out points over 40 dB below "
                + "its top: native design → fitted design, then the fitted design's RMS deviation.",
                ["Bands"] + Profiles.rates.filter { $0 != 48000 }.map { "\(Int($0))" }, rows)

        // A new gain each time, so nothing comes from the cache.
        let start = Date(), count = 50
        for i in 0..<count {
            _ = FilterDesign(sampleRate: 96000, referenceRate: 48000).sections(for: Profiles.headphone.map {
                var b = $0; b.gain += Float(i + 1) / 1000; return b
            })
        }
        out += "\nFitting the 10-band headphone profile takes \(f(Date().timeIntervalSince(start) / Double(count) * 1000, 2)) ms"
            + " on the main thread, once per change. The running filters cost the same as native ones.\n"
    }

    private func headroom() {
        var rows: [[String]] = []
        func row(_ name: String, _ bands: [EQBand], bandsB: [EQBand]? = nil, mode: ChannelMode = .linked,
                 crossfeed: CrossfeedMode = .off, fir: [[Double]]? = nil) {
            let magnitude = fir.map { FIRMagnitude(impulseResponses: $0, sampleRate: 48000) }
            let start = Date()
            let estimate = Headroom.peakGainDB(bands: bands, bandsB: bandsB ?? bands, channelMode: mode, crossfeed: crossfeed,
                                               fir: magnitude, design: .init())
            let ms = Date().timeIntervalSince(start) * 1000
            var c = OfflineChain.Config()
            c.bands = bands; c.bandsB = bandsB; c.midSide = mode == .midSide
            c.crossfeed = crossfeed; c.impulseResponses = fir
            let worst = OfflineChain.worstGainDB(c, logN: 17)!
            rows.append([name, f(-max(0, estimate), 2), f(worst, 2), f(ms, 2)])
        }
        let b = Profiles.headphone.map { var b = $0; b.gain = -b.gain; return b }
        row("Headphone 10-band", Profiles.headphone)
        row("15-band", Profiles.fifteenBand)
        row("+12 dB at 1015 Hz, Q 30", [Profiles.band(1015, 12, 30)])
        row("Left and right differ", Profiles.headphone, bandsB: b, mode: .stereo)
        row("Mid and side differ", Profiles.headphone, bandsB: b, mode: .midSide)
        row("Headphone + crossfeed", Profiles.headphone, crossfeed: .chuMoy)
        row("Flat EQ + +6 dB impulse response", Profiles.flat, fir: [[pow(10, 6.0 / 20)]])
        row("Headphone + echo (comb) response", Profiles.headphone, fir: [[0.8] + [Double](repeating: 0, count: 499) + [0.6]])
        section("Automatic preamp", "The preamp for each setup against the highest gain of the real chain at any frequency from 0 Hz to Nyquist, "
                + "from its impulse responses, with both channels at full scale in whatever phases add up worst (dB, 48 kHz).",
                ["Setup", "Automatic preamp", "Highest gain", "Time to calculate (ms)"], rows)
    }

    private func adaptive() {
        let boost = [Profiles.band(1000, 6, 1.41)]
        var rows: [[String]] = []
        for (name, amplitude) in [("−12 dBFS sine", 0.25), ("−3 dBFS sine", 0.7079), ("0 dBFS sine", 1.0)] {
            let x = Signals.sine(1000, amplitude: amplitude, count: 48000, sampleRate: 48000)
            let c = chain { $0.bands = boost; $0.adaptiveCeiling = Limiter.defaultCeiling }
            let y = c.run(x, x).l
            let y2 = c.run(x, x).l
            rows.append([name, f(Metrics.dB(Metrics.peak(y)), 2), f(Metrics.dB(Metrics.peak(y2)), 2), f(Metrics.dB(Double(c.levels.trim)), 1),
                         f(Metrics.dB(amplitude), 2)])
        }
        section("Adaptive headroom", "1 kHz sine through a +6 dB band at 1 kHz, limiter on. The automatic preamp would always subtract 6 dB.",
                ["Signal", "Output peak, first second", "Output peak, next second", "Trim held", "Output peak with automatic preamp"], rows)
    }

    private func protection() {
        var rows: [[String]] = []
        let noise = Signals.noise(amplitude: 0.9, count: 48000)
        for (name, limiter) in [("Limiter", true), ("Off", false)] {
            let c = chain { $0.limiter = limiter }
            let y = c.run(noise, noise).l, delay = limiter ? Int(48000 * 0.005) : 0
            let same = zip(y[delay...], noise).allSatisfy { $0 == $1 }
            _ = c.time(frames: 512, count: 100, input: noise)
            let t = c.time(frames: 512, count: 1500, input: noise).sorted()
            let over = chain { $0.limiter = limiter }
            let loud = Signals.sine(1000, amplitude: 2, count: 48000, sampleRate: 48000)
            _ = over.run(loud, loud)
            rows.append([name, same ? "yes" : "no", "\(delay)", f(t[t.count / 2] * 1e6, 1), "\(over.levels.clipped)",
                         f(Metrics.dB(Double(over.levels.limiterGain)), 2)])
        }
        section("Output protection", "Flat EQ at 48 kHz, noise peaking at −0.9 dBFS; the last two columns use a +6 dBFS sine for one second.",
                ["Protection", "Output identical to input", "Delay (samples)", "Median callback (µs)", "Samples cut off", "Limiter gain (dB)"], rows)
    }

    private func peaks() {
        var rows: [[String]] = []
        func row(_ name: String, _ x: [Float]) {
            let y = chain { _ in }.run(x, x).l, steady = Array(y[2400...])
            rows.append([name, f(Metrics.dB(Metrics.peak(x)), 2), f(Metrics.dB(Metrics.truePeak(x)), 2),
                         f(Metrics.dB(Metrics.peak(steady)), 2), f(Metrics.dB(Metrics.truePeak(steady)), 2)])
        }
        let fs = 48000.0, n = 24000
        row("1 kHz sine, +6 dBFS", Signals.sine(1000, amplitude: 2, count: n, sampleRate: fs))
        row("12 kHz sine at 45°, +2.3 dBFS", Signals.sine(12000, amplitude: 1.3, count: n, sampleRate: fs, phase: .pi / 4))
        row("11 kHz sine, 0 dBFS", Signals.sine(11000, amplitude: 1, count: n, sampleRate: fs, phase: 0.3))
        row("White noise, +6 dBFS", Signals.noise(amplitude: 2, count: n))
        row("1 kHz sine, −6 dBFS", Signals.sine(1000, amplitude: 0.5, count: n, sampleRate: fs))
        section("Output peaks", "Flat EQ through the limiter at 48 kHz. True peak is 16× interpolated (dBTP).",
                ["Signal", "Input sample peak", "Input true peak", "Output sample peak", "Output true peak"], rows)
    }

    private func recovery() {
        var rows: [[String]] = []
        for (name, bad) in [("NaN", Float.nan), ("+Infinity", .infinity)] {
            for (stage, setup) in [("EQ", { (_: inout OfflineChain.Config) in }),
                                   ("Bypass", { $0.bypassed = true }),
                                   ("EQ + FIR", { $0.impulseResponses = [[1]] })] as [(String, (inout OfflineChain.Config) -> Void)] {
                var x = Signals.sine(1000, amplitude: 0.25, count: 96000, sampleRate: 48000)
                x[24000] = bad
                let y = chain { $0.bands = Profiles.headphone; setup(&$0) }.run(x, x).l
                let ok = y.allSatisfy(\.isFinite), after = Metrics.peak(Array(y[72000...]))
                rows.append([name, stage, ok ? "yes" : "no", after > 0.01 ? "recovers" : "**still silent**"])
            }
        }
        section("One bad input sample", "A single non-finite sample at 0.5 s; the output is checked 1 s later.",
                ["Sample", "Path", "Output stays finite", "1 s later"], rows)
    }

    private func impulseResponseCost() {
        var rows: [[String]] = []
        let noise = Signals.noise(amplitude: 0.25, count: 48000)
        for fs in Profiles.rates {
            let budget = 512 / fs
            rows.append(["\(Int(fs))"] + [0.1, 0.5, 1.0, 3.0].map { seconds in
                let ir = Signals.ir(amplitude: 0.001, count: Int(fs * seconds))
                let c = chain { $0.sampleRate = fs; $0.impulseResponses = [ir] }
                _ = c.time(frames: 512, count: 20, input: noise)
                let t = c.time(frames: 512, count: 150, input: noise).sorted()
                let share = t[t.count / 2] / budget * 100
                return "\(f(share))% (worst \(f(t.last! / budget * 100))%)"
            })
        }
        section("Cost of an imported impulse response",
                "Median and worst share of the callback deadline for a flat EQ plus an IR of the given length, by engine rate.",
                ["Rate", "0.1 s", "0.5 s", "1 s", "3 s (longest)"], rows)
    }

    private func performance() {
        var rows: [[String]] = []
        let noise = Signals.noise(amplitude: 0.25, count: 48000)
        func ir(_ fs: Double, _ seconds: Double) -> [Double] {
            var h = Signals.ir(amplitude: 0.01, count: Int(fs * seconds)); h[0] = 0.8; return h
        }
        let modes: [(String, (inout OfflineChain.Config) -> Void)] = [
            ("Bypass", { $0.bypassed = true }),
            ("PEQ 15-band", { $0.bands = Profiles.fifteenBand }),
            ("PEQ 15-band + GraphicEQ", { $0.bands = Profiles.fifteenBand
                $0.impulseResponses = [MinPhaseFIR.design(nodes: [.init(frequency: 100, gainDB: 3), .init(frequency: 5000, gainDB: -3)],
                                                          sampleRate: $0.sampleRate)] }),
            ("Everything, 0.5 s stereo IR", { $0.bands = Profiles.fifteenBand; $0.bandsB = Profiles.headphone; $0.midSide = true
                $0.crossfeed = .chuMoy; $0.impulseResponses = [ir($0.sampleRate, 0.5), ir($0.sampleRate, 0.5)]; $0.volume = 0.5 }),
        ]
        for (name, edit) in modes {
            for fs in [48000.0, 96000, 192000] {
                let frames = 512, budget = Double(frames) / fs
                let c = chain { $0.sampleRate = fs; $0.spectrum = true; $0.preampDB = -6; edit(&$0) }
                _ = c.time(frames: frames, count: 100, input: noise)
                let t = c.time(frames: frames, count: 1500, input: noise).sorted()
                func cell(_ s: Double) -> String { "\(f(s * 1e6, 0)) µs (\(f(s / budget * 100, 1))%)" }
                rows.append([name, "\(Int(fs))", f(budget * 1e6, 0), cell(t[t.count / 2]), cell(t[t.count * 99 / 100]), cell(t.last!)])
            }
        }
        section("Processing time per 512-frame callback", "Release build, offline, back to back. Percentages are of the callback deadline.",
                ["Mode", "Rate", "Deadline (µs)", "Median", "p99", "Worst"], rows)
    }
}
