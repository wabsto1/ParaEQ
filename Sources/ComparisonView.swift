import SwiftUI

/// Window for listening to two versions of the sound in turn. Closing it ends
/// the comparison.
struct ComparisonView: View {
    var engine: AudioEngine

    private enum Choice: Hashable {
        case current, reference, preset(String)
    }
    @State private var a = Choice.current
    @State private var b = Choice.reference
    @State private var presets: [EQPreset] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            picker("A", $a)
            picker("B", $b)
            note("Presets play with the FIR, crossfeed and channel mode in use now. “No EQ” skips those too.")
            Divider()
            if let setup = engine.comparison {
                Picker("", selection: Binding(
                    get: { setup.showingB },
                    set: { engine.setComparison(showingB: $0) }
                )) {
                    Text("Listen to A").tag(false)
                    Text("Listen to B").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Toggle("Match loudness", isOn: Binding(
                    get: { setup.matching },
                    set: { engine.setComparison(matching: $0) }
                ))
                ComparisonStatusView(engine: engine, matching: setup.matching)
                HStack {
                    Text("Extra level for B")
                    Spacer()
                    Stepper(value: Binding(
                        get: { setup.offsetDB },
                        set: { engine.setComparison(offsetDB: $0) }
                    ), in: AudioEngine.comparisonOffsetRange, step: 0.5) {
                        Text(String(format: "%+.1f dB", setup.offsetDB)).monospacedDigit()
                    }
                }
                note("Levels are only ever turned down. Volume and output protection apply to both sides.")
                HStack {
                    Button("Switch (⌘B)") { engine.toggleAB() }
                        .keyboardShortcut("b")
                    Spacer()
                    Button(setup.showingB ? "Keep B" : "Keep A") { engine.keepComparisonChoice() }
                        .disabled(setup.heard == .reference)
                        .help("End the comparison and continue with this side as the current EQ. Can be undone")
                    Button("Done") { engine.endComparison() }
                }
            } else {
                HStack {
                    if !engine.isRunning { note("Start ParaEQ to compare.") }
                    Spacer()
                    Button("Start Comparing", action: compare)
                        .buttonStyle(.borderedProminent)
                        .disabled(!engine.isRunning || a == b)
                }
            }
        }
        .padding()
        .frame(width: 360)
        .onAppear(perform: loadPresets)
        // Presets may have been saved or deleted in the main window meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in loadPresets() }
        .onDisappear { engine.endComparison() }
        .onChange(of: a) { _, _ in if engine.comparison != nil { compare() } }
        .onChange(of: b) { _, _ in if engine.comparison != nil { compare() } }
    }

    private func picker(_ title: String, _ choice: Binding<Choice>) -> some View {
        Picker(title, selection: choice) {
            Text("Current EQ").tag(Choice.current)
            Text("No EQ").tag(Choice.reference)
            Divider()
            ForEach(presets) { Text($0.name).tag(Choice.preset($0.id)) }
        }
    }

    private func compare() {
        guard let a = source(a), let b = source(b) else { return }
        engine.compare(a, b)
    }

    private func source(_ choice: Choice) -> AudioEngine.ComparisonSource? {
        switch choice {
        case .current: .current
        case .reference: .reference
        case .preset(let id): presets.first { $0.id == id }.map { .preset($0) }
        }
    }

    private func loadPresets() {
        presets = PresetManager().allPresets
        if source(a) == nil { a = .current }
        if source(b) == nil { b = .reference }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Reads the measurement in its own body, as it changes while music plays.
private struct ComparisonStatusView: View {
    var engine: AudioEngine
    var matching: Bool

    var body: some View {
        let reading = engine.comparisonReading
        HStack {
            switch reading.phase {
            case .warming:
                Text("Warming up…")
            case .measuring:
                Text(reading.hasSignal ? "Measuring loudness…" : "Play music to measure loudness")
            case .matched:
                Text(matching ? "Loudness matched" : "Loudness measured, not matched")
            }
            Spacer()
            if matching, reading.phase != .warming {
                Text(change(reading.matchDB)).monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func change(_ dB: Double) -> String {
        abs(dB) < 0.05 ? "no change" : String(format: "%@ %.1f dB", dB < 0 ? "B" : "A", -abs(dB))
    }
}
