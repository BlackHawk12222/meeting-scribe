import Foundation

/// Opt-in, on-device dictation stage. No OS Mic Mode changes, saved audio, or network I/O.
enum CrowdFocus {
    static let key = "crowdFocusDictationPreview"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }
    static let sampleRate = 16_000
    private static let frame = 320 // 20 ms

    struct Output {
        let samples: [Float]
        let changed: Bool
    }

    static func reduceSteadyNoise(_ samples: [Float]) -> Output {
        let original = Output(samples: samples, changed: false)
        guard samples.count >= sampleRate * 2, samples.allSatisfy({ $0.isFinite }) else { return original }
        let frames = samples.count / frame
        var levels: [Float] = []
        levels.reserveCapacity(frames)
        for f in 0..<frames {
            let a = f * frame
            var energy: Float = 0
            for i in a..<(a + frame) { energy += samples[i] * samples[i] }
            levels.append(sqrt(energy / Float(frame)))
        }

        let sorted = levels.sorted()
        let p10 = sorted[frames / 10], p25 = sorted[frames / 4], p90 = sorted[9 * frames / 10]
        // Require measurable, stable between-phrase energy plus distinct speech peaks.
        // Quiet, clipped, or almost constant-level audio is left alone, not guessed at.
        guard p10 >= 0.003, p25 <= p10 * 2.0, p90 >= p25 * 3.2,
              !samples.contains(where: { abs($0) >= 0.995 }) else { return original }
        let floor = p25
        var result = samples
        var dc: Float = samples[0], gain: Float = 1
        let gainFloor: Float = 0.42
        // Protect quiet consonants next to speech using look-ahead in the recorded buffer.
        var gains = levels
        for n in levels.indices {
            let envelope = levels[max(0, n - 3)...min(frames - 1, n + 2)].max() ?? levels[n]
            let relative = min(1, max(0, (envelope / floor - 1.25) / 1.75))
            gains[n] = gainFloor + (1 - gainFloor) * relative
        }
        for i in samples.indices {
            let desired = gains[min(frames - 1, i / frame)]
            let coefficient: Float = desired > gain ? 0.020 : 0.001
            gain += coefficient * (desired - gain)
            // Gentle rumble/DC removal, only in the activated path.
            dc += 0.025 * (samples[i] - dc)
            result[i] = (samples[i] - dc) * gain
        }
        return Output(samples: result, changed: true)
    }

    /// Fixed, substantially different windows. Keep short/ambiguous chunks rather than
    /// treating a single weak embedding as proof the user's voice isn't there.
    static func probeSpans(start: Int, count: Int) -> [Range<Double>] {
        let span = 1.5
        let duration = Double(count) / Double(sampleRate)
        guard duration >= 3 else { return [] }
        let offset = Double(start) / Double(sampleRate)
        return [offset..<(offset + span), (offset + duration - span)..<(offset + duration)]
    }

    static func rejectEvidence(_ scores: [Float?]) -> Bool {
        scores.count >= 2 && scores.allSatisfy { score in
            guard let score, score.isFinite else { return false }
            return score < 0.20
        }
    }
}
