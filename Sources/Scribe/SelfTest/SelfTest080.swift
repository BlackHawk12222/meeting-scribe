import CoreAudio
import Foundation

enum SelfTest080 {
    static func run() async -> ([String: Any], [String]) {
        var (report, failures) = realNoiseChecks()
        let enrolled: [[Float]] = [[1, 0]]
        let own = DictationVoiceFilter.Chunk(start: 0, audio: [Float](repeating: 1, count: 24_000))
        let other = DictationVoiceFilter.Chunk(start: 32_000, audio: [Float](repeating: 1, count: 24_000))
        let short = DictationVoiceFilter.Chunk(start: 60_000, audio: [1])
        let chunks = [own, other, short]
        let kept = await DictationVoiceFilter.filter(chunks, samples: [], enrolled: enrolled) { _, _ in [[1, 0], [0, 1]] }
        let fallback = await DictationVoiceFilter.filter(chunks, samples: [], enrolled: enrolled) { _, _ in [] }
        let sample = VoiceSample(vector: [1, 0], meetingID: nil, clusterKey: "enroll:test", addedAt: Date())
        let person = Person(name: "Robin Vale", samples: [sample])
        let passed = [
            "keeps_own_and_short": kept.map(\.start) == [own.start, short.start],
            "missing_embeddings_keep_audio": fallback.count == chunks.count,
            "missing_voice_disables_gate": DictationVoiceFilter.enrollment(enabled: true, person: nil) == nil,
            "opt_in_required": DictationVoiceFilter.enrollment(enabled: false, person: person) == nil,
            "enrolled_voice_selected": DictationVoiceFilter.enrollment(enabled: true, person: person) == enrolled,
            "invalid_embedding_kept": !DictationVoiceFilter.rejects([0, 0], enrolled: enrolled),
            "ambiguous_embedding_kept": !DictationVoiceFilter.rejects([0.3, 0.954], enrolled: enrolled),
            "mix_places_quieter_voice": {
                let mixed = NearbyTalkerBench.mix(primary: [0.5], background: [0.5], backgroundStart: 1)
                return mixed[8_000] == 0.5 && abs(mixed[8_001] - 0.19905) < 0.0001
            }(),
        ]
        report["dictation_voice_filter"] = passed
        failures += passed.filter { !$0.value }.keys.sorted().map { "Only my voice: \($0)" }
        if let dir = SelfTest.argValue("--libri-dir") {
            do { report["nearby_talker"] = try await NearbyTalkerBench.run(libriDir: dir) }
            catch { failures.append("Nearby-talker benchmark failed: \(error.localizedDescription)") }
        }
        let builtIn = MicDevice(id: 1, uid: "builtin", name: "Built-in", transport: kAudioDeviceTransportTypeBuiltIn)
        let usb = MicDevice(id: 2, uid: "usb", name: "USB", transport: kAudioDeviceTransportTypeUSB)
        let bluetooth = MicDevice(id: 3, uid: "bt", name: "Bluetooth", transport: kAudioDeviceTransportTypeBluetooth)
        let micRules = [
            "built_in_default": CrowdMicBench.eligible(builtIn, defaultDevice: builtIn),
            "usb_rejected": !CrowdMicBench.eligible(usb, defaultDevice: usb),
            "bluetooth_rejected": !CrowdMicBench.eligible(bluetooth, defaultDevice: bluetooth),
            "external_default_rejected": !CrowdMicBench.eligible(builtIn, defaultDevice: usb),
            "missing_default_rejected": !CrowdMicBench.eligible(builtIn, defaultDevice: nil),
        ]
        let wf = wordsFirstChecks()
        report["words_first"] = wf
        failures += wf.filter { !$0.value }.keys.sorted().map { "Words first: \($0)" }
        report["crowd_mic_rules"] = micRules
        failures += micRules.filter { !$0.value }.keys.sorted().map { "Crowd microphone: \($0)" }
        if let path = SelfTest.argValue("--crowd-mic-reference"),
           let seconds = SelfTest.argValue("--crowd-mic-seconds").flatMap(Double.init) {
            do {
                report["crowd_mic_acoustic"] = try await CrowdMicBench.run(
                    referenceURL: URL(fileURLWithPath: path), seconds: seconds)
            } catch {
                failures.append("Crowd microphone: \(error.localizedDescription)")
            }
        } else {
            report["crowd_mic_acoustic"] = "skipped: requires paired external playback into a physical built-in microphone"
        }
        return (report, failures)
    }

    /// 0.8 step 4: words outside every diarizer turn become turns of the nearest / matching voice.
    static func wordsFirstChecks() -> [String: Bool] {
        let segs: [(start: Double, end: Double, label: String)] = [(0, 2, "S1"), (5, 7, "S2")]
        let words = [Word(start: 0.5, end: 1.0, text: "covered", confidence: 0.9),
                     Word(start: 2.5, end: 3.0, text: "missed", confidence: 0.9),
                     Word(start: 4.6, end: 4.9, text: "late", confidence: 0.9)]
        let extra = WordsFirst.extraTurns(words: words, segments: segs, audioSeconds: 10)
        let unsure = [Word(start: 2.5, end: 3.0, text: "hmm", confidence: 0.2)]
        var strict = WordsFirst.Options.standard
        strict.minConfidence = 0.5
        let long = [Word(start: 2.2, end: 2.6, text: "a", confidence: 0.9), Word(start: 2.8, end: 3.4, text: "b", confidence: 0.9)]
        let byVoice = WordsFirst.extraTurns(words: long, segments: segs, audioSeconds: 10,
                                            centroids: ["S1": [1, 0], "S2": [0, 1]], runEmbeddings: [0: [0, 1]])
        let cut = WordsFirst.subtract((1, 6), [(0, 2), (5, 7)])
        return [
            "covered_word_adds_nothing": !extra.contains { $0.start < 2 },
            "gap_word_goes_to_nearest": extra.contains { $0.label == "S1" && $0.start >= 2 && $0.end <= 3.2 },
            "late_word_goes_to_next": extra.contains { $0.label == "S2" && $0.end <= 5 },
            "never_overlaps_turns": extra.allSatisfy { e in segs.allSatisfy { e.end <= $0.start || e.start >= $0.end } },
            "unsure_run_skipped_when_strict": WordsFirst.extraTurns(words: unsure, segments: segs, audioSeconds: 10, options: strict).isEmpty,
            "unsure_run_kept_by_default": !WordsFirst.extraTurns(words: unsure, segments: segs, audioSeconds: 10).isEmpty,
            "voice_overrides_time": byVoice.first?.label == "S2",
            "subtract_middle": cut.count == 1 && abs(cut[0].0 - 2) < 1e-9 && abs(cut[0].1 - 5) < 1e-9,
            "no_turns_no_guess": WordsFirst.extraTurns(words: words, segments: [], audioSeconds: 10).isEmpty,
        ]
    }

    private static func realNoiseChecks() -> ([String: Any], [String]) {
        guard let directory = RealNoiseBench.fixtureDirectory() else {
            return (["real_noise_fixtures": "skipped (pass --real-noise-dir)"], [])
        }
        var checks: [String: Bool] = [:]
        var failures: [String] = []
        let expectedSpeakers = ["MTG_30884": 6, "MTG_30921": 5]
        for meeting in RealNoiseBench.meetings {
            do {
                let clip = try RealNoiseBench.load(meeting, from: directory)
                let speakers = Set(clip.reference.map(\.speaker))
                let valid = clip.samples.count == 60 * NoisyBench.sr
                    && speakers.count == expectedSpeakers[meeting]
                    && speakers.allSatisfy { $0.range(of: "^speaker[0-9]{2}$", options: .regularExpression) != nil }
                checks[meeting] = valid
                if !valid { failures.append("Unexpected audio length or reference labels for \(meeting)") }
            } catch {
                checks[meeting] = false
                failures.append("Cannot load real-noise fixture \(meeting): \(error.localizedDescription)")
            }
        }
        return (["real_noise_fixtures": checks], failures)
    }
}
