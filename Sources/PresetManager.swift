import Foundation
import Observation

@Observable
final class PresetManager {
    private(set) var customPresets: [EQPreset] = []

    var allPresets: [EQPreset] {
        EQPreset.builtIn + customPresets
    }

    init() {
        loadPresets()
    }

    /// The custom preset that saving under this name updates. Of several with
    /// the same name, the selected one.
    func customPreset(named name: String, selectedID: String) -> EQPreset? {
        let matches = customPresets.filter { $0.name == name }
        return matches.first { $0.id == selectedID } ?? matches.first
    }

    /// Updates the custom preset of that name, or adds a new one. An updated
    /// preset keeps its ID, and with it its place and pinned devices.
    func save(name: String, bands: [EQBand], preamp: Float?, referenceRate: Double?,
              selectedID: String) -> EQPreset {
        let existing = customPreset(named: name, selectedID: selectedID)
        let preset = EQPreset(
            id: existing?.id ?? UUID().uuidString,
            name: name,
            bands: bands,
            preamp: preamp,
            reference: referenceRate.map { ReferenceRateInfo(sampleRate: $0) }
        )
        if let i = customPresets.firstIndex(where: { $0.id == preset.id }) {
            customPresets[i] = preset
        } else {
            customPresets.append(preset)
        }
        persistPresets()
        return preset
    }

    func delete(_ preset: EQPreset) {
        guard !preset.isBuiltIn else { return }
        customPresets.removeAll { $0.id == preset.id }
        persistPresets()
    }

    func addImported(_ preset: EQPreset) {
        customPresets.append(preset)
        persistPresets()
    }

    // MARK: - Persistence

    private func persistPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            UserDefaults.standard.set(data, forKey: "paraeq.customPresets")
        }
    }

    private func loadPresets() {
        guard let data = UserDefaults.standard.data(forKey: "paraeq.customPresets"),
              let saved = try? JSONDecoder().decode([EQPreset].self, from: data)
        else { return }
        customPresets = saved
    }
}
