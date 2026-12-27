import Foundation

// MARK: - Stereo lookahead limiter
//
// Replaces the old hard clipper: a sliding-window-minimum gain computer with
// instant attack (the gain is already down when the peak arrives, thanks to
// the lookahead delay) and smooth exponential release. Channels are linked
// (single gain for both) to preserve stereo image. Adds `lookahead` samples
// of latency. No allocation in process() — realtime-safe.

final class Limiter {
    /// Samples from input to output.
    var latency: Int { lookahead }
    /// Highest sample it lets through.
    static let defaultCeiling = 0.985
    /// Lowest gain applied during the last `process` call; 1 = untouched.
    private(set) var lowestGain = 1.0

    private let lookahead: Int
    private let ceiling: Double
    private let releaseCoef: Double

    private let delayL: UnsafeMutablePointer<Double>
    private let delayR: UnsafeMutablePointer<Double>
    private var delayIdx = 0

    private var needed: SlidingMinimum
    private var envelope: Double = 1.0

    init(sampleRate: Double, lookaheadMs: Double = 5, releaseMs: Double = 60,
         ceiling: Double = Limiter.defaultCeiling) {
        lookahead = max(1, Int(sampleRate * lookaheadMs / 1000))
        self.ceiling = ceiling
        releaseCoef = 1.0 - exp(-1.0 / (releaseMs / 1000 * sampleRate))
        delayL = .allocate(capacity: lookahead)
        delayL.initialize(repeating: 0, count: lookahead)
        delayR = .allocate(capacity: lookahead)
        delayR.initialize(repeating: 0, count: lookahead)
        // One more than the delay: a sample still counts when it comes out.
        needed = SlidingMinimum(window: lookahead + 1)
    }

    deinit {
        delayL.deallocate()
        delayR.deallocate()
        needed.deallocate()
    }

    /// Process planar stereo in place.
    func process(l: UnsafeMutablePointer<Double>, r: UnsafeMutablePointer<Double>,
                 frames: Int) {
        lowestGain = 1
        for i in 0..<frames {
            let inL = l[i]
            let inR = r[i]

            // Target gain for this incoming sample
            let peak = max(abs(inL), abs(inR))
            let target: Double = peak > ceiling ? ceiling / peak : 1.0

            let windowMin = needed.push(target)

            // Instant attack, exponential release
            if windowMin < envelope {
                envelope = windowMin
            } else {
                envelope += releaseCoef * (windowMin - envelope)
            }

            lowestGain = min(lowestGain, envelope)

            // Delayed audio × gain (+ hard safety clamp; NaN fails both
            // comparisons, so it needs its own branch or it reaches the DAC)
            var outL = delayL[delayIdx] * envelope
            var outR = delayR[delayIdx] * envelope
            if outL > 1.0 { outL = 1.0 } else if outL < -1.0 { outL = -1.0 } else if outL.isNaN { outL = 0 }
            if outR > 1.0 { outR = 1.0 } else if outR < -1.0 { outR = -1.0 } else if outR.isNaN { outR = 0 }
            delayL[delayIdx] = inL
            delayR[delayIdx] = inR
            delayIdx = (delayIdx + 1) % lookahead
            l[i] = outL
            r[i] = outR
        }
    }
}

/// The lowest of the last `window` values, in constant time per value on
/// average. Realtime-safe. The owner must call `deallocate`.
struct SlidingMinimum {
    // Monotonic deque: indices ascending, values increasing from the head.
    private let indices: UnsafeMutablePointer<Int>
    private let values: UnsafeMutablePointer<Double>
    private let window: Int
    private var head = 0, count = 0, position = 0

    init(window: Int) {
        self.window = window
        indices = .allocate(capacity: window)
        indices.initialize(repeating: 0, count: window)
        values = .allocate(capacity: window)
        values.initialize(repeating: 0, count: window)
    }

    func deallocate() {
        indices.deallocate()
        values.deallocate()
    }

    mutating func push(_ value: Double) -> Double {
        if count > 0, indices[head] <= position - window {
            head = wrap(head + 1)
            count -= 1
        }
        while count > 0, values[wrap(head + count - 1)] >= value { count -= 1 }
        let tail = wrap(head + count)
        indices[tail] = position
        values[tail] = value
        count += 1
        position += 1
        return values[head]
    }

    private func wrap(_ i: Int) -> Int { i >= window ? i - window : i }
}
