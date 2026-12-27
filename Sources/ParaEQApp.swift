import SwiftUI

@main
struct ParaEQApp: App {
    @State private var engine: AudioEngine
    @State private var appMixer: AppMixer
    @State private var presetManager: PresetManager

    init() {
        // Native tooltips default to a ~3 s hover delay; make them snappy.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 500])
        let engine = AudioEngine()
        let presetManager = PresetManager()
        // Before the engine auto-resumes, which may need a device's preset.
        engine.presetLookup = { id in presetManager.allPresets.first { $0.id == id } }
        engine.restoreSelectedPreset(from: presetManager.allPresets)
        _presetManager = State(initialValue: presetManager)
        _engine = State(initialValue: engine)
        _appMixer = State(initialValue: AppMixer(
            engine: engine, directory: AppAudioDirectory()))
    }

    var body: some Scene {
        MenuBarExtra("ParaEQ", systemImage: "slider.vertical.3") {
            EQView(engine: engine, appMixer: appMixer, presetManager: presetManager)
        }
        .menuBarExtraStyle(.window)

        // Pop-out: the same UI in a resizable window (spectrum watching,
        // side-by-side use). Shares the one engine with the panel.
        Window("ParaEQ", id: "popout") {
            EQView(engine: engine, appMixer: appMixer, inWindow: true, presetManager: presetManager)
        }
        .defaultSize(width: 520, height: 880)

        // Balance calibration lives in its own window (not a panel sheet):
        // MenuBarExtra panels dismiss on interaction, and the user's hands
        // are holding headphones during the measurement anyway.
        Window("Balance Calibration", id: "balance-calibration") {
            BalanceWizardView(engine: engine)
        }
        .windowResizability(.contentSize)

        // Its own window too: it has to stay open while the user listens.
        Window("Compare", id: "comparison") {
            ComparisonView(engine: engine)
        }
        .windowResizability(.contentSize)
    }
}
