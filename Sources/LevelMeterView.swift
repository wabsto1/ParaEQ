import SwiftUI

/// Reads the engine's peak levels in its own body so the 30 fps meter ticks
/// invalidate only this small view, never the whole panel.
struct LevelMeterView: View {
    var engine: AudioEngine

    var body: some View {
        HStack(spacing: 6) {
            VStack(spacing: 2) {
                meterBar(level: CGFloat(engine.peakL))
                meterBar(level: CGFloat(engine.peakR))
            }
            GainStatusView(engine: engine)
        }
    }

    private func meterBar(level: CGFloat) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // Track
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.primary.opacity(0.08))

                // Fill
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(meterGradient)
                    .frame(width: max(0, geo.size.width * min(level, 1.0)))
            }
        }
        .frame(height: 4)
    }

    private var meterGradient: LinearGradient {
        LinearGradient(
            colors: [.green, .green, .yellow, .red],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

/// Beside the meter: whether output protection is changing the sound.
private struct GainStatusView: View {
    var engine: AudioEngine

    var body: some View {
        let reading = engine.gainReading
        Group {
            if reading.isClipping {
                Text("CLIP").foregroundStyle(.red)
            } else if reading.limitingDB < 0 {
                Text(String(format: "LIM %.1f", reading.limitingDB)).foregroundStyle(.orange)
            } else {
                Text("OK").foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 9, weight: .medium))
        .monospacedDigit()
        .frame(width: 48, height: 10, alignment: .trailing)
        .helpHint("LIM: the limiter is turning peaks down by this many dB. CLIP: peaks were cut off, lower the preamp or volume")
    }
}

/// The adaptive trim in the preamp row.
struct AdaptiveTrimView: View {
    var engine: AudioEngine

    var body: some View {
        Text(String(format: "%+.1f dB", engine.gainReading.trimDB))
    }
}

/// Level before output protection, in the headroom settings.
struct PeakMarginView: View {
    var engine: AudioEngine

    var body: some View {
        let peak = engine.gainReading.demandDB
        if peak <= GainMeter.silenceDB {
            Text("no signal")
        } else {
            Text(String(format: "%+.1f dBFS", peak))
                .foregroundStyle(peak > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
        }
    }
}

/// What the true-peak limiter does, in the headroom settings.
struct TruePeakView: View {
    var engine: AudioEngine

    var body: some View {
        let reading = engine.gainReading
        VStack(spacing: 4) {
            row("True peak before", level(reading.truePeakInDB))
            row("True peak after", level(reading.truePeakOutDB))
            row("Gain reduction", String(format: "%.1f dB", reading.limitingDB))
        }
    }

    private func level(_ dB: Double) -> String {
        dB <= GainMeter.silenceDB ? "no signal" : String(format: "%+.1f dBTP", dB)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).monospacedDigit()
        }
    }
}
