import Foundation

struct AutoEQResult {
    var preamp: Float?
    var bands: [EQBand]
    var originalCount: Int
    /// The rate the curve is meant for; nil = native. Only ParaEQ's exports
    /// say; other files get the default, which is what most profiles assume.
    var referenceRate: Double?
}

enum AutoEQParser {
    /// A comment to other programs, followed by the rate in Hz or "native".
    static let referenceRatePrefix = "# ParaEQ reference sample rate:"

    /// Parse an EqualizerAPO `GraphicEQ: f1 g1; f2 g2; …` line (AutoEQ
    /// GraphicEQ profile format). Returns nil if no such line exists.
    static func parseGraphicEQ(_ text: String) -> [GraphicEQNode]? {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("graphiceq:") else { continue }
            let body = trimmed.dropFirst("graphiceq:".count)
            let nodes: [GraphicEQNode] = body.components(separatedBy: ";").compactMap { pair in
                let parts = pair.split(separator: " ").map(String.init)
                guard parts.count >= 2,
                      let f = Float(parts[0]), let g = Float(parts[1]),
                      f > 0 else { return nil }
                return GraphicEQNode(frequency: f, gainDB: g)
            }
            let clean = GraphicEQNode.sanitized(nodes)
            if !clean.isEmpty { return clean }
        }
        return nil
    }

    /// Parse EqualizerAPO ParametricEQ.txt format.
    static func parse(_ text: String) -> AutoEQResult {
        var preamp: Float?
        var bands: [EQBand] = []
        var referenceRate: Double? = FilterDesign.defaultReferenceRate

        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(referenceRatePrefix) {
                let value = trimmed.dropFirst(referenceRatePrefix.count).split(separator: " ").first
                referenceRate = value.flatMap { Double($0) }
                    .flatMap { ReferenceRateInfo(sampleRate: $0).usableRate }
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Preamp line: "Preamp: -6.2 dB"
            if trimmed.lowercased().hasPrefix("preamp:") {
                let parts = trimmed.components(separatedBy: .whitespaces)
                if parts.count >= 2, let val = Float(parts[1]) {
                    preamp = val
                }
                continue
            }

            // Filter line: "Filter N: ON PK Fc 21 Hz Gain 6.5 dB Q 0.51"
            // Also handles: "Filter N: ON PK Fc 21 Hz Gain 6.5 dB BW Oct 0.83"
            guard trimmed.lowercased().hasPrefix("filter") else { continue }
            guard let band = parseFilterLine(trimmed) else { continue }
            bands.append(band)
        }

        // Untrusted input: clamp parameters, drop non-finite values, cap the
        // band count (a hostile file must not size the biquad cascade).
        if let p = preamp, !p.isFinite { preamp = nil }
        if let p = preamp { preamp = min(max(p, -24), 24) }
        let originalCount = bands.count
        return AutoEQResult(preamp: preamp, bands: EQBand.sanitized(bands),
                            originalCount: originalCount, referenceRate: referenceRate)
    }

    private static func parseFilterLine(_ line: String) -> EQBand? {
        // Tokenize
        let tokens = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }

        // Find ON/OFF
        guard let onIdx = tokens.firstIndex(where: { $0.uppercased() == "ON" || $0.uppercased() == "OFF" }) else {
            return nil
        }
        let enabled = tokens[onIdx].uppercased() == "ON"

        // Filter type is next token after ON/OFF
        guard onIdx + 1 < tokens.count else { return nil }
        let typeStr = tokens[onIdx + 1].uppercased()
        let filterType = mapFilterType(typeStr)

        // Extract Fc, Gain, Q/BW
        var frequency: Float = 1000
        var gain: Float = 0
        var q: Float?

        for i in tokens.indices {
            let upper = tokens[i].uppercased()
            if upper == "FC", i + 1 < tokens.count, let f = Float(tokens[i + 1]) {
                frequency = f
            }
            if upper == "GAIN", i + 1 < tokens.count, let g = Float(tokens[i + 1]) {
                gain = g
            }
            if upper == "Q", i + 1 < tokens.count, let qVal = Float(tokens[i + 1]) {
                q = qVal
            }
            // BW Oct → convert bandwidth in octaves to Q
            if upper == "BW", i + 1 < tokens.count, tokens[i + 1].uppercased() == "OCT",
               i + 2 < tokens.count, let bw = Float(tokens[i + 2]) {
                // Q = sqrt(2^N) / (2^N - 1) where N = bandwidth in octaves
                let pow2n = powf(2.0, bw)
                q = sqrtf(pow2n) / (pow2n - 1.0)
            }
        }

        return EQBand(frequency: frequency, gain: gain, q: q ?? defaultQ(filterType, gain: gain), filterType: filterType, enabled: enabled)
    }

    /// What Equalizer APO uses for a filter without Q or bandwidth.
    private static func defaultQ(_ type: FilterType, gain: Float) -> Float {
        switch type {
        case .lowPass, .highPass, .bandPass: return 0.7071
        case .bandStop: return 30
        case .lowShelf, .highShelf:     // slope 0.9
            let a = powf(10, gain / 40)
            return 1 / sqrtf((a + 1 / a) * (1 / 0.9 - 1) + 2)
        default: return 1.41
        }
    }

    private static func mapFilterType(_ code: String) -> FilterType {
        switch code {
        case "PK", "PEQ": return .parametric
        case "LSC", "LS", "LSQ": return .lowShelf
        case "HSC", "HS", "HSQ": return .highShelf
        case "LP", "LPQ": return .lowPass
        case "HP", "HPQ": return .highPass
        case "BP": return .bandPass
        case "NO": return .bandStop
        default: return .parametric
        }
    }
}
