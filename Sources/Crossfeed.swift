import Foundation

// MARK: - Channel processing modes

enum ChannelMode: String, Codable, CaseIterable, Identifiable {
    case linked      // one band set, both channels
    case stereo      // independent Left / Right band sets
    case midSide     // band sets applied to Mid / Side

    var id: String { rawValue }
    var name: String {
        switch self {
        case .linked: "Stereo"
        case .stereo: "L / R"
        case .midSide: "Mid / Side"
        }
    }
    var channelNames: (String, String) {
        switch self {
        case .linked: ("", "")
        case .stereo: ("Left", "Right")
        case .midSide: ("Mid", "Side")
        }
    }
}

enum CrossfeedMode: String, Codable, CaseIterable, Identifiable {
    case off
    case chuMoy
    case janMeier

    var id: String { rawValue }
    var name: String {
        switch self {
        case .off: "Off"
        case .chuMoy: "Chu Moy"
        case .janMeier: "Jan Meier"
        }
    }
}

// MARK: - Single biquad with state (for the crossfeed low-pass legs)

struct StatefulBiquad {
    var c: BiquadCoefficients = .unity
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    mutating func process(_ x: Double) -> Double {
        let y = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
        x2 = x1; x1 = x
        y2 = y1; y1 = y
        return y
    }
}

// MARK: - Headphone crossfeed
//
// Classic analog-crossfeed emulation (after the Chu Moy / Jan Meier designs
// as popularized by Equalizer APO / Peace recipes): each ear receives the
// opposite channel low-passed (head shadow) and attenuated, with the direct
// level trimmed to keep overall loudness. Realtime-safe, in-place.

final class Crossfeed {
    private var lpLtoR = StatefulBiquad()
    private var lpRtoL = StatefulBiquad()
    private let crossGain: Double
    private let directGain: Double

    /// The design, shared with the headroom estimate:
    /// out = in × directGain + lowPass(other channel) × crossGain.
    static func parameters(mode: CrossfeedMode, sampleRate: Double)
        -> (lowPass: BiquadCoefficients, crossGain: Double, directGain: Double) {
        // (cutoff Hz, crossfeed level dB) per design
        let (fc, crossDB): (Float, Double) = switch mode {
        case .chuMoy:   (700, -9.5)
        case .janMeier: (650, -9.5)
        case .off:      (700, -9.5) // unused
        }
        let lp = BiquadCoefficients.compute(
            for: EQBand(frequency: fc, gain: 0, q: 0.7071,
                        filterType: .lowPass, enabled: true),
            sampleRate: sampleRate)
        let crossGain = pow(10, crossDB / 20)
        // Keep summed energy roughly constant
        return (lp, crossGain, 1.0 / (1.0 + crossGain * 0.5))
    }

    init(mode: CrossfeedMode, sampleRate: Double) {
        let p = Self.parameters(mode: mode, sampleRate: sampleRate)
        lpLtoR.c = p.lowPass
        lpRtoL.c = p.lowPass
        crossGain = p.crossGain
        directGain = p.directGain
    }

    /// Process planar stereo in place.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>,
                 frames: Int) {
        for i in 0..<frames {
            let inL = l[i]
            let inR = r[i]
            let bleedL = lpRtoL.process(inR) * crossGain
            let bleedR = lpLtoR.process(inL) * crossGain
            l[i] = inL * directGain + bleedL
            r[i] = inR * directGain + bleedR
        }
    }
}
