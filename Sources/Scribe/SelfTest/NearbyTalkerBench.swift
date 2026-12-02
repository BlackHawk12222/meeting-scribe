import Foundation

enum NearbyTalkerBench {
    static func mix(primary: [Float], background: [Float], backgroundStart: Int) -> [Float] {
        mix(primary: primary, background: background, backgroundStart: backgroundStart, relativeDB: -8)
    }

    /// `relativeDB`: the background's clip RMS relative to the primary's (0.9: also -4 and 0 dB).
    static func mix(primary: [Float], background: [Float], backgroundStart: Int, relativeDB: Float) -> [Float] {
        func rms(_ audio: [Float]) -> Float {
            sqrt(audio.reduce(0) { $0 + $1 * $1 } / Float(max(audio.count, 1)))
        }
        let lead = 8_000
        let backgroundRMS = rms(background)
        let gain = backgroundRMS > 0 ? rms(primary) * pow(10.0, relativeDB / 20.0) / backgroundRMS : 0
        var mixed = [Float](repeating: 0, count: lead + max(primary.count, backgroundStart + background.count) + 16_000)
        for (i, sample) in primary.enumerated() { mixed[lead + i] += sample }
        for (i, sample) in background.enumerated() { mixed[lead + backgroundStart + i] += sample * gain }
        let peak = mixed.reduce(Float(0)) { max($0, abs($1)) }
        return peak > 0.99 ? mixed.map { $0 * (0.99 / peak) } : mixed
    }

    static func score(primary: String, background: String, hypothesis: String) -> [String: Any] {
        let own = VoiceScoring.tokens(primary).map(\.norm)
        let ownVocabulary = Set(own)
        let other = VoiceScoring.tokens(background).map(\.norm).filter { !ownVocabulary.contains($0) }
        let heard = VoiceScoring.tokens(hypothesis).map(\.norm)
        let hits = Set(VoiceScoring.align(other, heard).matches.map { $0.1 })
        let ownHeard = heard.enumerated().filter { !hits.contains($0.offset) }.map(\.element)
        let edits = VoiceScoring.align(own, ownHeard).edits
        return [
            "background_words": hits.count, "eligible_background_words": other.count,
            "primary_words": own.count, "primary_edits": edits,
            "primary_wer": Double(edits) / Double(own.count),
        ]
    }

    static func run(libriDir: String) async throws -> [String: Any] {
        let dir = URL(fileURLWithPath: libriDir, isDirectory: true)
        let refs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("refs.json")))
        func load(_ name: String) throws -> [Float] {
            try SpeechEngine.loadSamples(dir.appendingPathComponent(name))
        }
        let primaryName = "ls_1580-141083-0004.wav"
        let backgroundName = "ls_1188-133604-0042.wav"
        guard let primaryRef = refs[primaryName], let backgroundRef = refs[backgroundName] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let primary = try load(primaryName)
        let background = try load(backgroundName)
        let enrollment = try load("ls_1580-141083-0003.wav")
        let voice = try await SpeechEngine.shared.embedSpans(
            samples: enrollment, spans: [0..<(Double(enrollment.count) / 16_000)])
        guard voice.count == 1, let vector = voice.first, vector.contains(where: { $0.isFinite && $0 != 0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try await SpeechEngine.shared.prepareDictation(model: .english, prewarm: false) { _, _ in }
        var rows: [String: Any] = ["background_relative_db": -8]
        for (condition, start) in [("separate_turn", primary.count + 24_000),
                                   ("partial_overlap", max(0, primary.count - 16_000))] {
            let audio = mix(primary: primary, background: background, backgroundStart: start)
            let off = try await SpeechEngine.shared.dictate(samples: audio)
            let on = try await SpeechEngine.shared.dictate(samples: audio, enrolledVoice: voice)
            rows[condition] = [
                "off": score(primary: primaryRef, background: backgroundRef, hypothesis: off.text),
                "on": score(primary: primaryRef, background: backgroundRef, hypothesis: on.text),
            ]
        }
        return rows
    }
}
