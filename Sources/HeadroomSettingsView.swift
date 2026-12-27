import SwiftUI

/// Popover behind the button in the preamp row: the less common choices about
/// headroom, output protection and filter design, and what they result in.
struct HeadroomSettingsView: View {
    var engine: AudioEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Headroom").font(.headline)
            row("Margin") {
                Stepper(value: Binding(
                    get: { engine.headroomMargin },
                    set: { engine.setHeadroomMargin($0) }
                ), in: AudioEngine.marginRange, step: 0.5) {
                    Text(String(format: "%.1f dB", engine.headroomMargin)).monospacedDigit()
                }
                .disabled(engine.headroomMode == .manual)
            }
            note("Extra room below full scale, for Auto and Adaptive.")
            row("Chain peak") {
                Text(String(format: "%+.1f dB", engine.peakGainDB)).monospacedDigit()
            }
            note("Largest boost of the EQ, FIR and crossfeed together at any frequency. Music can peak a little higher.")
            if engine.isRunning {
                row("Peak level") { PeakMarginView(engine: engine).monospacedDigit() }
                note("Highest level before output protection in the last 10 seconds.")
            }
            if engine.headroomMode == .adaptive {
                Button("Reset Adaptive Trim") { engine.resetTrim() }
                    .disabled(!engine.isRunning)
            }

            Divider()
            Text("Output protection").font(.headline)
            Picker("", selection: Binding(
                get: { engine.outputProtection },
                set: { engine.setOutputProtection($0) }
            )) {
                ForEach(OutputProtection.allCases) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch engine.outputProtection {
            case .limiter:
                note("Turns peaks down smoothly. Adds 5 ms of latency, also during A/B bypass.")
            case .truePeak:
                row("Ceiling") {
                    Stepper(value: Binding(
                        get: { engine.truePeakCeilingDB },
                        set: { engine.setTruePeakCeiling($0) }
                    ), in: TruePeakLimiter.ceilingRange, step: 0.5) {
                        Text(String(format: "%.1f dBTP", engine.truePeakCeilingDB)).monospacedDigit()
                    }
                }
                if engine.isRunning { TruePeakView(engine: engine) }
                note("Also limits peaks between samples, which can overload a converter or a lossy encoder. An estimate, not a certified meter. Uses a little more CPU than Limiter.")
            case .none:
                Label("Nothing holds back peaks: any over full scale are cut off and distort. No added latency.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if engine.isRunning {
                row("Added latency") {
                    Text(String(format: "%.1f ms", engine.latencyMs)).monospacedDigit()
                }
            }

            Divider()
            Text("Filter design").font(.headline)
            Picker("", selection: Binding(
                get: { engine.referenceRate },
                set: { engine.setReferenceRate($0) }
            )) {
                Text("Native").tag(Double?.none)
                ForEach(FilterDesign.supportedReferenceRates, id: \.self) {
                    Text(String(format: "Like at %g kHz", $0 / 1000)).tag(Double?.some($0))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            designStatus
        }
        .padding()
        .frame(width: 300)
    }

    @ViewBuilder
    private var designStatus: some View {
        let rate = String(format: "%g kHz", engine.sampleRate / 1000)
        let fits = (engine.channelMode == .linked ? [engine.bands] : [engine.bands, engine.bandsB])
            .compactMap { engine.design.accuracy(for: $0) }
        if engine.referenceRate == nil {
            note("Treble bands change shape slightly with the device's sample rate (now \(rate)).")
        } else if let maxErrorDB = fits.map(\.maxErrorDB).max() {
            let fallbacks = fits.reduce(0) { $0 + $1.fallbacks }
            note(String(format: "Same curve at every sample rate. At %@ it is within %.2f dB up to 18 kHz.",
                        rate, maxErrorDB))
            if fallbacks > 0 {
                Label("\(fallbacks) band(s) could not be matched and use the native design.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        } else {
            note("Same curve at every sample rate. The device runs at \(rate), so it is exact.")
        }
    }

    private func row(_ title: String, @ViewBuilder _ value: () -> some View) -> some View {
        HStack {
            Text(title)
            Spacer()
            value()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
