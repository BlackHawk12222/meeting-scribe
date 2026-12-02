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
