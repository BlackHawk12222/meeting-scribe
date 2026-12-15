import Foundation

enum SelfTestCrowdFocus {
    static func run() async -> ([String: Bool], [String]) {
        let rate = Double(CrowdFocus.sampleRate)
        let clip = (0..<64_000).map { n -> Float in
            let t = Double(n) / rate
            let floor = Float(0.015 * sin(2 * .pi * 180 * t) + 0.010 * cos(2 * .pi * 360 * t))
            let voice = (t >= 1 && t <= 2.8) ? Float(0.18 * sin(2 * .pi * 240 * t)) : 0
            return floor + voice
        }
        func rms(_ audio: [Float], _ span: Range<Int>) -> Double {
            sqrt(span.reduce(0.0) { $0 + Double(audio[$1] * audio[$1]) } / Double(span.count))
        }
        let clean = clip.map { $0 * 0.05 }
        let cleanResult = CrowdFocus.reduceSteadyNoise(clean)
        let output = CrowdFocus.reduceSteadyNoise(clip)
        let voiceRetention = rms(output.samples, 20_000..<40_000) / rms(clip, 20_000..<40_000)
        let roomRetention = rms(output.samples, 8_000..<12_000) / rms(clip, 8_000..<12_000)

        let foreign = Array(repeating: Float(0.2), count: 64_000)
        let maybeMine = Array(repeating: Float(0.4), count: 64_000)
        let parts: [DictationVoiceFilter.Chunk] = [(0, foreign), (64_000, maybeMine)]
        let both = foreign + maybeMine
        let enrolled: [[Float]] = [[1, 0]]
        let evidence: [[Float]] = [[0, 1], [0, 1], [1, 0], [0, 1]]
        let kept = await DictationVoiceFilter.filter(parts, samples: both, enrolled: enrolled, crowdFocus: true) { _, spans in
            spans.count == 4 ? evidence : []
        }
        let fallback = await DictationVoiceFilter.filter(parts, samples: both, enrolled: enrolled, crowdFocus: true) { _, _ in [] }
        // No real ASR quality claim: these clips and voice embeddings are synthetic fixtures.
        let checks = [
            "quiet_unchanged": !cleanResult.changed && cleanResult.samples == clean,
            "loud_room_background_reduced_preserving_speech_level": output.changed && roomRetention < 0.60 && voiceRetention > 0.90,
            "no_samples_added_or_lost": output.samples.count == clip.count && output.samples.allSatisfy { $0.isFinite },
            "short_voice_kept": CrowdFocus.probeSpans(start: 0, count: 24_000).isEmpty,
            "obvious_wrong_voice_removed_mixed_evidence_kept": kept.map { $0.start } == [64_000],
            "missing_embedding_uses_original": fallback.map { $0.start } == [0, 64_000],
            "ambiguous_or_invalid_evidence_never_rejects": !CrowdFocus.rejectEvidence([0.1, 0.21]) &&
                !CrowdFocus.rejectEvidence([0.1, nil]) && !CrowdFocus.rejectEvidence([0.1, .nan])
        ]
        for key in checks.keys.sorted() { print("crowd_focus \(key): \(checks[key] == true ? "PASS" : "FAIL")") }
        let failure = checks.keys.sorted().filter { checks[$0] != true }.map { "crowd_focus \($0)" }
        return (checks, failure)
    }
}
