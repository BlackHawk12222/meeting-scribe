import CoreAudio
import Foundation
import FluidAudio
import SwiftUI

enum SelfTest080 {
    static func run() async -> ([String: Any], [String]) {
        var (report, failures) = realNoiseChecks()
        SelfTest.mark("v080: real-noise checks done")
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
        SelfTest.mark("v080: nearby-talker done")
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
        let rc = roomCallRules()
        report["room_call_rules"] = rc
        failures += rc.filter { !$0.value }.keys.sorted().map { "Room vs call: \($0)" }
        let nm = noiseMeterChecks()
        report["noise_meter"] = nm
        failures += nm.filter { !$0.value }.keys.sorted().map { "Too loud warning: \($0)" }
        let uw = unsureWordChecks()
        report["unsure_words"] = uw
        failures += uw.filter { !$0.value }.keys.sorted().map { "Unsure words: \($0)" }
        if let meeting = SelfTest.argValue("--meeting-wav"), let libri = SelfTest.argValue("--libri-dir") {
            let (r, f) = await roomCallAcoustic(meetingWav: meeting, libriDir: libri)
            report["room_call_acoustic"] = r
            failures += f
        } else {
            report["room_call_acoustic"] = "skipped (needs --meeting-wav and --libri-dir)"
        }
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
            "tight_needs_two_words": WordsFirst.extraTurns(words: words, segments: segs, audioSeconds: 10, options: .tight).isEmpty,
            "tight_keeps_two_word_run": WordsFirst.extraTurns(words: long, segments: segs, audioSeconds: 10, options: .tight)
                .contains { $0.label == "S1" && $0.start >= 2.2 - 1e-9 },
            "off_by_default": !WordsFirst.enabledByDefault,
        ]
    }

    /// 0.8 step 5: pure merge rules.
    static func roomCallRules() -> [String: Bool] {
        let room: [CallSplit.Seg] = [(0, 4, "S1"), (5, 9, "S2"), (10, 10.5, "S1")]
        let call: [CallSplit.Seg] = [(3, 6, "S1"), (10, 11, "S2")]
        let merged = CallSplit.merge(room: room, call: call)
        let mix: [Float] = [0.5, 0.25, -0.5, 0.1]
        let callAudio: [Float] = [0.25, 0.25, -0.25]
        let back = CallSplit.roomAudio(mix: mix, call: callAudio)
        let loud = (0..<48_000).map { Float(sin(Double($0) * 0.05)) * 0.1 }
        let ding = [Float](repeating: 0.1, count: 8_000) + [Float](repeating: 0, count: 40_000)
        var c = SpeakerCluster(key: "S1", talkSeconds: 1, centroid: [], spanEmbeddings: [])
        c = CallSplit.markCall([c])[0]
        let old = #"{"key":"S1","talkSeconds":1,"centroid":[],"spanEmbeddings":[],"confirmed":false}"#
        let decoded = try? JSONDecoder().decode(SpeakerCluster.self, from: Data(old.utf8))
        return [
            "call_keys_prefixed": merged.filter { CallSplit.isCallKey($0.label) }.map { $0.label }.sorted() == ["call:S1", "call:S2"],
            "room_and_call_keys_differ": !merged.contains { $0.label == "S1" && CallSplit.isCallKey($0.label) },
            "call_wins_overlap": !merged.contains { !CallSplit.isCallKey($0.label) && $0.start < 6 && $0.end > 3 },
            "room_trimmed_not_dropped": merged.contains { $0.label == "S1" && $0.start == 0 && $0.end == 3 }
                && merged.contains { $0.label == "S2" && $0.start == 6 && $0.end == 9 },
            "tiny_room_piece_dropped": !merged.contains { $0.label == "S1" && $0.start >= 10 },
            "sorted": zip(merged, merged.dropFirst()).allSatisfy { $0.start <= $1.start },
            "room_is_mix_minus_call": back == [0.25, 0, -0.25, 0.1],
            "call_speech_detected": CallSplit.hasSpeech(loud),
            "short_ding_ignored": !CallSplit.hasSpeech(ding),
            "silence_ignored": !CallSplit.hasSpeech([Float](repeating: 0, count: 64_000)),
            "cluster_marked": c.isCall == true && c.key == "call:S1" && CallSplit.markCall([c])[0].key == "call:S1",
            "old_meetings_load_as_room": decoded != nil && decoded?.isCall == nil,
            "sidecar_name": CallSplit.sidecarURL(for: URL(fileURLWithPath: "/tmp/m.wav")).lastPathComponent == "m.call.wav",
        ]
    }

    /// 0.8 step 5, real models: AMI room speech (Tests/ES2004a, 90 s) + LibriSpeech voices on a
    /// "call" track, summed like Recorder's mix. Room and call are diarized separately; the call
    /// speakers must come out marked and covering the call speech. Software-mixed, not a real call.
    static func roomCallAcoustic(meetingWav: String, libriDir: String) async -> ([String: Any], [String]) {
        do {
            let sr = 16_000
            let room = Array(try SpeechEngine.loadSamples(URL(fileURLWithPath: meetingWav)).prefix(90 * sr))
            guard room.count == 90 * sr else { return (["skipped": "meeting clip shorter than 90 s"], []) }
            let dir = URL(fileURLWithPath: libriDir, isDirectory: true)
            let clips = [("ls_1580-141083-0004.wav", 8.0), ("ls_1188-133604-0042.wav", 32.0),
                         ("ls_1580-141083-0003.wav", 55.0), ("ls_1188-133604-0007.wav", 72.0)]
            func rms(_ a: ArraySlice<Float>) -> Float { (a.reduce(0) { $0 + $1 * $1 } / Float(max(a.count, 1))).squareRoot() }
            let roomRMS = rms(room[...])
            var call = [Float](repeating: 0, count: room.count)
            var callSpans: [(Double, Double)] = []
            for (name, at) in clips {
                let c = try SpeechEngine.loadSamples(dir.appendingPathComponent(name))
                let g = rms(c[...]) > 0 ? roomRMS / rms(c[...]) : 0
                let a = Int(at * Double(sr)), n = min(c.count, call.count - a)
                guard n > 0 else { continue }
                for i in 0..<n { call[a + i] += c[i] * g }
                callSpans.append((at, at + Double(n) / Double(sr)))
            }
            var mix = room
            for i in 0..<mix.count { mix[i] += call[i] }
            let peak = mix.reduce(Float(0)) { max($0, abs($1)) }
            if peak > 0.95 { let k = 0.95 / peak; for i in 0..<mix.count { mix[i] *= k; call[i] *= k } }
            let t0 = Date()
            let split = try await SpeechEngine.shared.diarizeRoomAndCall(samples: mix, call: call, setting: .auto)
            let seconds = Date().timeIntervalSince(t0)
            let single = try await SpeechEngine.shared.diarize(samples: mix)
            func frames(_ spans: [(Double, Double)]) -> Set<Int> {
                var s = Set<Int>()
                for (a, b) in spans { for f in Int(a * 100)..<max(Int(a * 100), Int(b * 100)) { s.insert(f) } }
                return s
            }
            let callFrames = frames(callSpans)
            let labeledCall = frames(split.segments.filter { CallSplit.isCallKey($0.speakerId) }
                .map { (Double($0.startTimeSeconds), Double($0.endTimeSeconds)) })
            let coverage = Double(callFrames.intersection(labeledCall).count) / Double(max(callFrames.count, 1))
            let outside = Double(labeledCall.subtracting(callFrames).count) / Double(max(labeledCall.count, 1))
            // Single pass over the mix: voices whose turns are partly call AND partly room = merged.
            var merged = 0
            for key in Set(single.segments.map(\.speakerId)) {
                let f = frames(single.segments.filter { $0.speakerId == key }.map { (Double($0.startTimeSeconds), Double($0.endTimeSeconds)) })
                let inCall = Double(f.intersection(callFrames).count) / Double(max(f.count, 1))
                if inCall > 0.2 && inCall < 0.8 { merged += 1 }
            }
            let callClusters = split.clusters.filter { $0.isCall == true }
            let r: [String: Any] = [
                "data": "software mix: AMI ES2004a 0-90 s (room) + 4 LibriSpeech clips, 2 voices (call), equal RMS",
                "call_voices": callClusters.count, "room_voices": split.clusters.count - callClusters.count,
                "call_speech_covered_by_call_labels": coverage, "call_labels_outside_call_speech": outside,
                "split_seconds": seconds,
                "single_pass_voices": single.clusters.count, "single_pass_voices_mixing_room_and_call": merged,
            ]
            var f: [String] = []
            if callClusters.isEmpty { f.append("Room vs call: no call voice found") }
            if !callClusters.allSatisfy({ CallSplit.isCallKey($0.key) }) { f.append("Room vs call: a call voice without the call key") }
            if split.clusters.contains(where: { $0.isCall != true && CallSplit.isCallKey($0.key) }) { f.append("Room vs call: a room voice with a call key") }
            if coverage < 0.5 { f.append("Room vs call: call labels cover only \(Int(coverage * 100))% of call speech") }
            return (r, f)
        } catch {
            return (["error": "\(error)"], ["Room vs call: \(error.localizedDescription)"])
        }
    }

    /// 0.8 step 6: the "too loud" rule.
    static func noiseMeterChecks() -> [String: Bool] {
        func run(_ levels: (Int) -> Float, seconds: Double = 5) -> NoiseMeter {
            var m = NoiseMeter()
            var t = 0.0, i = 0
            while t < seconds { m.feed(level: levels(i), at: t); t += 0.085; i += 1 }
            return m
        }
        let db = { (x: Float) -> Float in (x + 60) / 60 }
        // Quiet room, normal voice: floor -58, voice -20.
        let quiet = run { $0 % 3 == 0 ? db(-20) : db(-58) }
        // Loud crowd, voice barely above it: floor -30, voice -24.
        let crowd = run { $0 % 3 == 0 ? db(-24) : db(-30) }
        // Loud room but a close mic: floor -38, voice -10.
        let close = run { $0 % 3 == 0 ? db(-10) : db(-38) }
        var recover = crowd
        var t = 5.0
        for i in 0..<120 { recover.feed(level: i % 3 == 0 ? db(-20) : db(-58), at: t); t += 0.085 }
        let early = run({ _ in db(-30) }, seconds: 1)
        return [
            "quiet_room_no_warning": !quiet.tooLoud,
            "crowd_warns": crowd.tooLoud,
            "close_mic_no_warning": !close.tooLoud,
            "warning_clears": !recover.tooLoud,
            "needs_history_first": !early.tooLoud,
            "bad_level_ignored": { () -> Bool in var m = NoiseMeter(); return !m.feed(level: .nan, at: 0) }(),
        ]
    }

    /// 0.8 step 6: unsure words in transcripts, and old files still load.
    static func unsureWordChecks() -> [String: Bool] {
        let words = [Word(start: 0, end: 0.4, text: "Robin", confidence: 0.95),
                     Word(start: 0.5, end: 0.9, text: "Vale", confidence: 0.3),
                     Word(start: 1.0, end: 1.3, text: "said", confidence: 0.9)]
        let marks = UnsureWords.marks(text: "Robin Vale said", start: 0, end: 1.3, words: words)
        let edited = UnsureWords.marks(text: "Robin Vail said", start: 0, end: 1.3, words: words)
        let sure = UnsureWords.marks(text: "Robin said", start: 0, end: 1.3,
                                     words: [words[0], words[2]])
        let legacy = try? JSONDecoder().decode(Word.self, from: Data(#"{"start":0,"end":1,"text":"hi"}"#.utf8))
        let styled = UnsureWords.styled("Robin Vale said", marks: [false, true, false], normal: .black, unsure: .gray)
        let tokens = [TokenTiming(token: " Ada", tokenId: 1, startTime: 0, endTime: 0.2, confidence: 0.9),
                      TokenTiming(token: "fen", tokenId: 2, startTime: 0.2, endTime: 0.3, confidence: 0.4),
                      TokenTiming(token: " wick", tokenId: 3, startTime: 0.4, endTime: 0.6, confidence: 0.8)]
        let w = SpeechEngine.words(from: tokens)
        return [
            "unsure_word_marked": marks == [false, true, false],
            "edited_line_plain": edited == nil,
            "all_sure_plain": sure == nil,
            "old_word_loads": legacy != nil && legacy?.confidence == nil,
            "no_confidence_plain": UnsureWords.marks(text: "hi", start: 0, end: 1, words: [legacy].compactMap { $0 }) == nil,
            "styled_keeps_text": String(styled.characters) == "Robin Vale said",
            "word_confidence_is_lowest_piece": w.count == 2 && w[0].confidence == 0.4 && w[1].confidence == 0.8,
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
