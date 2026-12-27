import Foundation

// MARK: - Frequency Response
//
// Evaluates the coefficients the audio engine runs (`FilterDesign.sections`),
// so the graph matches the actual processing exactly.

enum FrequencyResponse {

    /// Log-spaced frequencies from 20 Hz to 20 kHz.
    static func logFrequencies(count: Int) -> [Double] {
        let logMin = log10(20.0)
        let logMax = log10(20000.0)
        return (0..<count).map { i in
            let t = Double(i) / Double(count - 1)
            return pow(10.0, logMin + t * (logMax - logMin))
        }
    }

    /// Combined magnitude in dB at a given frequency.
    static func magnitudeDB(for bands: [EQBand], atFrequency freq: Double, design: FilterDesign) -> Double {
        design.sections(for: bands).magnitudeDB(atFrequency: freq, sampleRate: design.sampleRate)
    }

    /// Combined response curve across all bands (dB values at each log-spaced frequency).
    static func responseCurve(for bands: [EQBand], pointCount: Int, design: FilterDesign) -> [Double] {
        let sections = design.sections(for: bands.filter(\.enabled))
        return logFrequencies(count: pointCount).map {
            sections.magnitudeDB(atFrequency: $0, sampleRate: design.sampleRate)
        }
    }

    /// Largest |dB| of the combined curve (used for graph auto-scaling).
    static func peakAbsGainDB(for bands: [EQBand], design: FilterDesign) -> Double {
        responseCurve(for: bands, pointCount: 200, design: design).map(abs).max() ?? 0
    }
}
