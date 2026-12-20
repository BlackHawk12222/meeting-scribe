// Scoreboard.swift
// `Scribe --selftest --suite scoreboard --libri-dir Tests/librispeech --noise-wav Tests/noise/crowd_noise_16k.wav
//         [--asr-dir <folder of compiled Parakeet .mlmodelc files> --asr-version v2|v3]`
//
// One table of numbers per release, so a model change can show it helps (docs: "Measure first").
// Every number goes through the real dictation path (Dictation.run: speech model, learned
// fix-ups, clean-up, Vocabulary), and every number says where it was measured:
//   clean    LibriSpeech test-clean clips in Tests/librispeech (real read speech, CC-BY 4.0)
//   noisy    the same clips with the bundled crowd noise at 10 dB and 5 dB (synthetic mix)
//   names    sentences with names and app words, spoken by a macOS `say` voice (synthetic),
//            once without and once with the names from People in the word list
//   speed    time from "release" to final text per clip, median and 95th percentile
// Not measured here yet (shown as such in the table): accents (no accented clips in the repo
// yet) and who-spoke-when in meetings (the full suite measures speakers).
// `--asr-dir` adds a second column for a candidate model (e.g. a fine-tuned Scribe model),
// loaded with FluidAudio's AsrModels.loadLocal, without changing what the app ships.
// GitHub runner = virtual Mac, no Neural Engine: speed numbers are a floor, not a real Mac.
// Report only: the scoreboard never fails a build.

import Foundation
import FluidAudio

enum Scoreboard {
    static func log(_ s: String) { SelfTest.log(s) }

    /// The names test: what is said, and the words that must come out spelled exactly like this.
    static let namesClips: [(say: String, want: [String])] = [
        ("Can you open the design in Figma and share it with Priya", ["Figma", "Priya"]),
        ("I pushed the fix to GitHub this morning", ["GitHub"]),
        ("Mateo said the Xcode build is broken again", ["Mateo", "Xcode"]),
        ("Let's rebuild the settings screen in SwiftUI", ["SwiftUI"]),
        ("Siobhan will send the Onshape drawing by Friday", ["Siobhan", "Onshape"]),
        ("Kenji and Priya are presenting after lunch", ["Kenji", "Priya"]),
    ]
    static let namesPeople = ["Priya Shah", "Mateo Ruiz", "Siobhan Kelly", "Kenji Sato"]

    struct Column {
        var name: String
        var manager: AsrManager?
        var cells: [String: String] = [:]
        var data: [String: Any] = [:]
    }

    static func run() async -> [String: Any] {
        var out: [String: Any] = ["measured_on": "GitHub Actions macOS runner (virtual Mac, no Neural Engine) unless a row says otherwise"]
        guard let libri = SelfTest.argValue("--libri-dir") else { return ["skipped": "needs --libri-dir"] }
        do {
            try await SpeechEngine.shared.prepareDictation(model: .english, prewarm: false) { _, _ in }
        } catch {
            return ["error": "dictation models: \(error.localizedDescription)"]
        }

        var columns = [Column(name: "Parakeet v2 (shipping)", manager: nil)]
        if let dir = SelfTest.argValue("--asr-dir") {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            let version: AsrModelVersion = SelfTest.argValue("--asr-version") == "v2" ? .v2 : .v3
            do {
                let models = try AsrModels.loadLocal(from: url, version: version)
                let m = AsrManager(config: .default)
                try await m.loadModels(models)
                columns.append(Column(name: "Candidate: \(url.lastPathComponent)", manager: m))
            } catch {
                out["candidate_error"] = "couldn't load \(url.lastPathComponent): \(error.localizedDescription)"
                log("scoreboard: candidate model not loaded: \(error)")
            }
        }

        let refs: [String: String]
        do {
            refs = try JSONDecoder().decode([String: String].self,
                                            from: Data(contentsOf: URL(fileURLWithPath: libri).appendingPathComponent("refs.json")))
        } catch {
            return ["error": "refs.json: \(error.localizedDescription)"]
        }
        let files = refs.keys.sorted()
        var clips: [(String, [Float])] = []
        for f in files {
            if let s = try? SpeechEngine.loadSamples(URL(fileURLWithPath: libri).appendingPathComponent(f)) { clips.append((f, s)) }
        }
        var noise: [Float] = []
        if let n = SelfTest.argValue("--noise-wav") { noise = (try? SpeechEngine.loadSamples(URL(fileURLWithPath: n))) ?? [] }
        let voice = VoiceBench.voices(max: 1).first

        for i in columns.indices {
            let m = columns[i].manager
            log("scoreboard: \(columns[i].name)")
            // Warm-up, not counted.
            if let first = clips.first { _ = try? await Dictation.run(samples: first.1, useAI: false, removeFillers: true, asrOverride: m) }

            // Clean speech + speed.
            var eRaw = 0, eFinal = 0, words = 0
            var e20 = 0, w20 = 0        // the 20 clips the noisy rows use, so clean and noisy compare
            var times: [Double] = []
            for (ci, (f, s)) in clips.enumerated() {
                let t0 = Date()
                guard let r = try? await Dictation.run(samples: s, useAI: false, removeFillers: true, asrOverride: m) else { continue }
                times.append(Date().timeIntervalSince(t0) * 1000)
                let ref = refs[f] ?? ""
                let (er, n) = SelfTest.editCount(ref: ref, hyp: r.transcript.text)
                let (ef, _) = SelfTest.editCount(ref: ref, hyp: r.text)
                eRaw += er; eFinal += ef; words += n
                if ci < 20 { e20 += ef; w20 += n }
            }
            columns[i].cells["clean_20"] = pct(Double(e20) / Double(max(w20, 1)))
            let wRaw = Double(eRaw) / Double(max(words, 1)), wFinal = Double(eFinal) / Double(max(words, 1))
            columns[i].cells["clean_raw"] = pct(wRaw)
            columns[i].cells["clean_final"] = pct(wFinal)
            columns[i].data["clean"] = ["clips": clips.count, "words": words, "wer_model_output": wRaw, "wer_final": wFinal] as [String: Any]
            let sorted = times.sorted()
            if !sorted.isEmpty {
                let med = sorted[sorted.count / 2], p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
                columns[i].cells["speed_median"] = "\(Int(med.rounded())) ms"
                columns[i].cells["speed_p95"] = "\(Int(p95.rounded())) ms"
                columns[i].data["speed_ms"] = ["median": med, "p95": p95, "clips": sorted.count] as [String: Any]
            }

            // Noisy rooms (synthetic mix).
            if !noise.isEmpty {
                for snr in [10.0, 5.0] {
                    let w = await noisyWER(clips: Array(clips.prefix(20)), refs: refs, noise: noise, snr: snr, manager: m)
                    columns[i].cells["noisy_\(Int(snr))"] = pct(w)
                    columns[i].data["noisy_snr\(Int(snr))_wer_final"] = w
                }
            }

            // Names and app words (synthetic voice), without and with the names from People.
            if let voice {
                let off = await namesScore(voice: voice, peopleNames: false, manager: m)
                let on = await namesScore(voice: voice, peopleNames: true, manager: m)
                columns[i].cells["names_off"] = off.map { "\($0.found) of \($0.total)" } ?? "no voice"
                columns[i].cells["names_on"] = on.map { "\($0.found) of \($0.total)" } ?? "no voice"
                columns[i].data["names"] = ["say_voice": voice, "without_people_names": off?.found ?? -1,
                                            "with_people_names": on?.found ?? -1, "total": on?.total ?? 0,
                                            "missed_with_names": on?.missed ?? []] as [String: Any]
            }
        }

        let table = markdown(columns, clips: clips.count, voice: voice, hasNoise: !noise.isEmpty)
        print("SCOREBOARD_MD_BEGIN")
        print(table)
        print("SCOREBOARD_MD_END")
        for c in columns { out[c.name] = c.data }
        out["markdown"] = table
        return out
    }

    static func pct(_ w: Double) -> String { String(format: "%.2f %%", w * 100) }

    static func noisyWER(clips: [(String, [Float])], refs: [String: String], noise: [Float], snr: Double,
                         manager: AsrManager?) async -> Double {
        let pad = 24_000
        var edits = 0, words = 0
        for (fi, (f, s)) in clips.enumerated() {
            let x = [Float](repeating: 0, count: pad) + s + [Float](repeating: 0, count: pad)
            var speech = [Bool](repeating: false, count: Int(Double(x.count) / 16_000 / NoisyBench.hop))
            let a = Int(Double(pad) / 16_000 / NoisyBench.hop)
            let b = min(speech.count, a + Int(Double(s.count) / 16_000 / NoisyBench.hop))
            if b > a { for k in a..<b { speech[k] = true } }
            let y = NoisyBench.mix(x, noise: noise, offset: fi * 7 * 16_000, snr: snr, speech: speech)
            guard let r = try? await Dictation.run(samples: y, useAI: false, removeFillers: true, asrOverride: manager) else { continue }
            let (e, n) = SelfTest.editCount(ref: refs[f] ?? "", hyp: r.text)
            edits += e; words += n
        }
        return Double(edits) / Double(max(words, 1))
    }

    static func namesScore(voice: String, peopleNames: Bool, manager: AsrManager?) async -> (found: Int, total: Int, missed: [String])? {
        let defaults = UserDefaults.standard
        let savedSwitch = defaults.object(forKey: Vocabulary.peopleNamesKey)
        let savedNames = Vocabulary.personalNames
        defaults.set(peopleNames, forKey: Vocabulary.peopleNamesKey)
        Vocabulary.setPersonalNames(fromPeople: namesPeople)
        defer {
            if let s = savedSwitch { defaults.set(s, forKey: Vocabulary.peopleNamesKey) } else { defaults.removeObject(forKey: Vocabulary.peopleNamesKey) }
            Vocabulary.setPersonalNames(fromPeople: savedNames)
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scoreboard-names", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var found = 0, total = 0
        var missed: [String] = []
        for (i, clip) in namesClips.enumerated() {
            let url = tmp.appendingPathComponent("names_\(i).wav")
            if !FileManager.default.fileExists(atPath: url.path) {
                guard VoiceBench.synth(clip.say, voice: voice, to: url) else { return nil }
            }
            guard let s = try? SpeechEngine.loadSamples(url) else { return nil }
            let padded = [Float](repeating: 0, count: VoiceBench.roomPad) + s + [Float](repeating: 0, count: VoiceBench.roomPad)
            guard let r = try? await Dictation.run(samples: padded, useAI: false, removeFillers: true, asrOverride: manager) else { continue }
            let heard = Set(r.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init))
            for w in clip.want {
                total += 1
                if heard.contains(w) { found += 1 } else { missed.append("\(w) (heard: \(r.text))") }
            }
        }
        return (found, total, missed)
    }

    static func markdown(_ cols: [Column], clips: Int, voice: String?, hasNoise: Bool) -> String {
        let head = "| Group | Measure | " + cols.map(\.name).joined(separator: " | ") + " | Measured on |"
        let rule = "| --- | --- | " + cols.map { _ in "---" }.joined(separator: " | ") + " | --- |"
        func row(_ g: String, _ m: String, _ key: String, _ src: String) -> String {
            "| \(g) | \(m) | " + cols.map { $0.cells[key] ?? "not measured" }.joined(separator: " | ") + " | \(src) |"
        }
        let blank = cols.map { _ in "not measured yet" }.joined(separator: " | ")
        var lines = [head, rule,
            row("Clean speech", "Word error, model output", "clean_raw", "runner; \(clips) LibriSpeech test-clean clips"),
            row("Clean speech", "Word error, final text", "clean_final", "runner; same clips, after fix-ups and clean-up"),
        ]
        if hasNoise {
            lines.append(row("Noisy room", "Word error, no noise (same 20 clips)", "clean_20", "runner; the 20 clips the noisy rows use"))
            lines.append(row("Noisy room", "Word error at 10 dB", "noisy_10", "runner; synthetic mix, 20 clips + crowd noise"))
            lines.append(row("Noisy room", "Word error at 5 dB", "noisy_5", "runner; synthetic mix, 20 clips + crowd noise"))
        }
        let v = voice.map { "say voice \($0)" } ?? "no say voice"
        lines.append(row("Names and app words", "Spelled right, word list only", "names_off", "runner; synthetic, \(v)"))
        lines.append(row("Names and app words", "Spelled right, with names from People", "names_on", "runner; synthetic, \(v)"))
        lines.append(row("Speed", "Release to text, median", "speed_median", "runner (no Neural Engine): a floor, not a real Mac"))
        lines.append(row("Speed", "Release to text, 95th percentile", "speed_p95", "runner (no Neural Engine): a floor, not a real Mac"))
        lines.append("| Accents | Word error | \(blank) | needs accented clips in Tests/ |")
        lines.append("| Meetings | Who spoke when | \(blank) | full suite measures speakers |")
        return lines.joined(separator: "\n")
    }
}
