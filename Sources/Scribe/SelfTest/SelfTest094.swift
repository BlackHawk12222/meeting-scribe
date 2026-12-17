// SelfTest094.swift
// `Scribe --selftest --suite targeted`: the 0.9.4 "Skip other voices" checks (word-level voice check,
// Engine/WordVoiceCheck.swift). Synthetic audio only, no user recordings:
//   voice B  = a macOS `say` voice counting "one" … "twenty-two", one number every ~1.3 s (~29 s)
//   voice A  = a LibriSpeech test-clean speaker, enrolled from a DIFFERENT clip of their own,
//              then reading 3 sentences right after the counting
//   room     = the bundled crowd noise at a steady level, 15 dB under the speech, over the whole take
//   both voices at the same speech level
// Checks (FAIL = the build fails):
//   counting_removed     ≥ 90 % of the counting words heard with the check off are gone with it on
//   my_words_kept        A's WER with the check on is ≤ 2 points above the check off
//   overlap_minus4db / overlap_0db   B counting OVER A's sentences (report only)
//   human_second_voice   B = another LibriSpeech speaker instead of `say` (report only)
//   clean_room_unchanged A alone (no second voice, no noise): exactly the same text on and off
//   latency              P95 of the time the check adds after the speech model; FAIL above 200 ms
//   unit                 text rebuild, time map, Auto/Off/Always, no voiceprint → no check
// Audio is fed through the live path in 0.1 s slices like the app; before release the test waits
// until the voice grid has caught up except for the last second (a person talking in real time).
// GitHub runner = virtual Mac, no Neural Engine: timings are a floor, not a real Mac.

import Foundation

enum SelfTest094 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        var fail: [String] = []
        let u = unitChecks(); out["unit"] = u.0; fail += u.1
        guard let dir = SelfTest.argValue("--libri-dir") else {
            out["skipped"] = "needs --libri-dir"
            return (out, fail)
        }
        do {
            let b = try await bench(libriDir: dir)
            out["bench"] = b.0; fail += b.1
        } catch {
            fail.append("0.9.4 word voice check bench: \(error.localizedDescription)")
        }
        for f in fail { log("0.9.4 FAIL: \(f)") }
        return (out, fail)
    }

    // MARK: Unit

    static func unitChecks() -> ([String: Any], [String]) {
        var f: [String] = []
        var r: [String: Any] = [:]
        let words = ["One,", "two,", "three.", "I", "want", "to", "go", "home."]
        let keep = [false, false, false, true, true, true, true, true]
        let t = WordVoiceCheck.rebuild(words, keep: keep, original: "One, two, three. I want to go home.")
        r["rebuild_counting_first"] = t
        if t != "I want to go home." { f.append("rebuild: \(t)") }
        let t2 = WordVoiceCheck.rebuild(["so", "I", "said", "four,", "five,", "six,"], keep: [true, true, true, false, false, false], original: "so I said four, five, six.")
        r["rebuild_counting_last"] = t2
        if t2 != "So I said." { f.append("rebuild end: \(t2)") }
        let same = WordVoiceCheck.rebuild(words, keep: Array(repeating: true, count: words.count), original: "")
        if same != words.joined(separator: " ") { f.append("rebuild keep-all changed the text: \(same)") }
        // Time map: two parts glued with a 0.3 s gap.
        let map = WordVoiceCheck.SpeechMap(parts: [(start: 16_000, count: 16_000), (start: 80_000, count: 16_000)], gap: 4_800)
        let m1 = map.raw(0.5), m2 = map.raw(1.3 + 0.5), m3 = WordVoiceCheck.SpeechMap(parts: [], gap: 4_800, offset: 32_000).raw(1)
        r["map"] = [m1, m2, m3]
        if abs(m1 - 1.5) > 0.001 || abs(m2 - 5.5) > 0.001 || abs(m3 - 3) > 0.001 { f.append("speech map: \(m1) \(m2) \(m3)") }
        // Off / no voiceprint / Whisper → no check; Auto default.
        let me = Person(name: "Me")
        if DictationSettings.wordCheckRequest(pro: true, person: me, whisper: false, mode: .auto) != nil {
            f.append("word check ran without a trained voice")
        }
        var trained = me
        trained.samples = [VoiceSample(vector: [Float](repeating: 0.1, count: 8), meetingID: nil, clusterKey: VoiceEnrollment.tag + "test", addedAt: Date())]
        let on = DictationSettings.wordCheckRequest(pro: true, person: trained, whisper: false, mode: .auto)
        if on == nil { f.append("word check off with a trained voice on Auto") }
        if DictationSettings.wordCheckRequest(pro: true, person: trained, whisper: false, mode: .off) != nil { f.append("Off still checks") }
        if DictationSettings.wordCheckRequest(pro: true, person: trained, whisper: true, mode: .always) != nil { f.append("Whisper checked (no word timings)") }
        let saved = UserDefaults.standard.object(forKey: DictationSettings.wordVoiceKey)
        UserDefaults.standard.removeObject(forKey: DictationSettings.wordVoiceKey)
        if DictationSettings.wordVoiceMode != .auto { f.append("default is not Auto") }
        if let saved { UserDefaults.standard.set(saved, forKey: DictationSettings.wordVoiceKey) }
        r["pro_gate_unchanged_limits_on"] = PlanGate.limitsOn
        if PlanGate.limitsOn { f.append("PlanGate.limitsOn must stay false") }
        return (r, f)
    }

    // MARK: Fixture

    /// (enrollment clip, A's sentences) — LibriSpeech test-clean, same speaker, different clips.
    static let speakers: [(String, [String])] = [
        ("ls_1580-141083-0003.wav", ["ls_1580-141083-0004.wav", "ls_1580-141083-0041.wav"]),   // 3 sentences
        ("ls_8224-274381-0015.wav", ["ls_8224-274384-0012.wav"]),
    ]
    static let humanB = ["ls_2830-3980-0023.wav", "ls_7729-102255-0041.wav", "ls_5105-28233-0009.wav", "ls_4077-13751-0012.wav"]
    static let numberWords = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
                              "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
                              "twenty", "twenty-one", "twenty-two"]

    /// As VoiceScoring normalizes them ("twenty-two" → "twentytwo").
    static let numberSet = Set(numberWords.map { $0.replacingOccurrences(of: "-", with: "") } + (1...22).map { String($0) })

    static func rms(_ a: [Float]) -> Float {
        let v = a.filter { abs($0) > 0.002 }      // speech level: ignore silence
        guard !v.isEmpty else { return 0 }
        return sqrt(v.reduce(0) { $0 + $1 * $1 } / Float(v.count))
    }
    static func scaled(_ a: [Float], to level: Float) -> [Float] {
        let r = rms(a); return r > 0 ? a.map { $0 * level / r } : a
    }

    static func counting(dir: URL, voice: String) throws -> [Float] {
        var out = [Float](repeating: 0, count: 8_000)
        for (i, w) in numberWords.enumerated() {
            let url = dir.appendingPathComponent("count094_\(i).wav")
            guard VoiceBench.synth(w, voice: voice, to: url) else {
                throw NSError(domain: "SelfTest094", code: 2, userInfo: [NSLocalizedDescriptionKey: "say failed"])
            }
            let clip = try SpeechEngine.loadSamples(url)
            let slot = 21_120      // 1.32 s per number → ~29 s
            out += clip.count >= slot ? Array(clip.prefix(slot)) : clip + [Float](repeating: 0, count: slot - clip.count)
        }
        return out
    }

    static func addNoise(_ x: [Float], noise: [Float], snrDB: Float) -> [Float] {
        guard !noise.isEmpty else { return x }
        let nr = sqrt(noise.reduce(0) { $0 + $1 * $1 } / Float(noise.count))
        let g = nr > 0 ? rms(x) / pow(10, snrDB / 20) / nr : 0
        var y = x
        for i in y.indices { y[i] += noise[i % noise.count] * g }
        let peak = y.reduce(Float(0)) { max($0, abs($1)) }
        return peak > 0.99 ? y.map { $0 * 0.99 / peak } : y
    }

    /// Counting words in a text ("1", "22", "one", "twenty-two", "twenty"); A's own words excluded.
    static func countingWords(_ text: String, own: Set<String>) -> Int {
        let nums = numberSet
        return VoiceScoring.tokens(text).map(\.norm).filter { nums.contains($0) && !own.contains($0) }.count
    }

    /// A's WER with the counting words taken out of the hypothesis.
    static func ownWER(_ text: String, reference: String) -> Double {
        let ownSet = Set(VoiceScoring.tokens(reference).map(\.norm))
        let nums = numberSet
        let h = VoiceScoring.tokens(text).filter { !nums.contains($0.norm) || ownSet.contains($0.norm) }.map(\.raw).joined(separator: " ")
        let s = VoiceScoring.score(reference: reference, hypothesis: h)
        return s.refWords > 0 ? Double(s.wordEdits) / Double(s.refWords) * 100 : 0
    }

    struct Take { var text: String; var releaseMs: Double; var report: WordVoiceCheck.Report?; var gridMsPerSec: Double; var mode: String }

    /// Feeds `samples` through the live path (0.1 s slices), waits like a person talking in real
    /// time, then releases. `check` nil = the check off.
    static func take(_ samples: [Float], check: WordVoiceCheck.Request?) async throws -> Take {
        let session = UUID()
        await SpeechEngine.shared.liveVadStart(session: session, earlyParts: true, rewarm: false, voiceGrid: check != nil)
        var i = 0
        while i < samples.count {
            await SpeechEngine.shared.liveVadFeed(Array(samples[i..<min(samples.count, i + 1600)]))
            i += 1600
        }
        if check != nil { _ = await SpeechEngine.shared.voiceGridCatchUp(leaving: 1.0) }
        _ = await SpeechEngine.shared.tachysWaitForSpeculation()
        let gms = await SpeechEngine.shared.voiceGridMsPerSecond
        let t0 = Date()
        let t = try await SpeechEngine.shared.dictate(samples: samples, live: true, session: session, wordCheck: check)
        return Take(text: t.text, releaseMs: Date().timeIntervalSince(t0) * 1000, report: t.voiceCheck, gridMsPerSec: gms, mode: t.vadMode)
    }

    static func p95(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, Int((0.95 * Double(s.count)).rounded(.up)) - 1)]
    }

    static func reportDict(_ r: WordVoiceCheck.Report?) -> [String: Any] {
        guard let r else { return ["ran": false] }
        return ["ran": true, "words": r.words, "dropped": r.dropped, "second_voice": r.secondVoice, "applied": r.applied,
                "user_score": Double(r.userScore), "other_score": Double(r.otherScore),
                "runs": r.runs.map { [$0.0, $0.1, Double($0.2)] as [Any] }, "span_embeds": r.spanEmbeds, "added_ms": r.addedMs]
    }

    static func bench(libriDir: String) async throws -> ([String: Any], [String]) {
        var fail: [String] = []
        var out: [String: Any] = ["measured_on": "GitHub Actions macOS runner (virtual Mac, no Neural Engine); synthetic mixes (say counting + LibriSpeech), no user audio"]
        let dir = URL(fileURLWithPath: libriDir, isDirectory: true)
        let refs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("refs.json")))
        func load(_ n: String) throws -> [Float] { try SpeechEngine.loadSamples(dir.appendingPathComponent(n)) }
        try await SpeechEngine.shared.prepareDictation(model: .english, prewarm: false) { _, _ in }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("st094", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        guard let voice = VoiceBench.voices(max: 1).first else {
            throw NSError(domain: "SelfTest094", code: 1, userInfo: [NSLocalizedDescriptionKey: "no English say voice on this runner"])
        }
        out["counting_voice"] = "macOS say: \(voice)"
        let countRaw = try counting(dir: tmp, voice: voice)
        var noise: [Float] = []
        if let n = SelfTest.argValue("--noise-wav") { noise = (try? SpeechEngine.loadSamples(URL(fileURLWithPath: n))) ?? [] }
        out["room_noise"] = noise.isEmpty ? "none (no --noise-wav)" : "bundled crowd noise, steady, 15 dB under the speech"

        var countOff = 0, countOn = 0
        var werOff: [Double] = [], werOn: [Double] = []
        var added: [Double] = []
        var releaseOff: [Double] = [], releaseOn: [Double] = []
        var rows: [[String: Any]] = []
        var overlap: [String: [String: Any]] = [:]
        var clean: [[String: Any]] = []
        var human: [[String: Any]] = []
        for (enrollName, aNames) in speakers {
            let enroll = try load(enrollName)
            let secs = Double(enroll.count) / 16_000
            var spans: [Range<Double>] = [0..<secs]
            var t = 0.0
            while t + 3 <= secs { spans.append(t..<(t + 3)); t += 3 }
            let enrolled = try await SpeechEngine.shared.embedSpans(samples: enroll, spans: spans).map { VoiceMath.normalize($0) }
            let request = WordVoiceCheck.Request(enrolled: enrolled, mode: .auto, noisy: false)
            var a: [Float] = []
            for n in aNames { a += try load(n) + [Float](repeating: 0, count: 8_000) }
            let aRef = aNames.compactMap { refs[$0] }.joined(separator: " ")
            let own = Set(VoiceScoring.tokens(aRef).map(\.norm))
            let level = rms(a)
            let b = scaled(countRaw, to: level)
            let mix = addNoise(b + [Float](repeating: 0, count: 8_000) + a + [Float](repeating: 0, count: 8_000), noise: noise, snrDB: 15)
            // Main case, three times on (latency samples) and once off.
            let off = try await take(mix, check: nil)
            releaseOff.append(off.releaseMs)
            var ons: [Take] = []
            for _ in 0..<3 { ons.append(try await take(mix, check: request)) }
            let on = ons[0]
            for o in ons { if let r = o.report { added.append(r.addedMs) }; releaseOn.append(o.releaseMs) }
            let cOff = countingWords(off.text, own: own), cOn = countingWords(on.text, own: own)
            countOff += cOff; countOn += cOn
            let wOff = ownWER(off.text, reference: aRef), wOn = ownWER(on.text, reference: aRef)
            werOff.append(wOff); werOn.append(wOn)
            if ons.contains(where: { $0.text != on.text }) { fail.append("0.9.4 word check not repeatable on \(aNames[0])") }
            rows.append(["speaker_a": aNames, "enrolled_from": enrollName, "seconds": Double(mix.count) / 16_000,
                         "off_text": off.text, "on_text": on.text, "counting_heard_off": cOff, "counting_heard_on": cOn,
                         "a_wer_off_pct": wOff, "a_wer_on_pct": wOn, "check": reportDict(on.report),
                         "grid_ms_per_audio_second": on.gridMsPerSec, "vad_mode_on": on.mode,
                         "release_ms_off": off.releaseMs, "release_ms_on": ons.map(\.releaseMs)])
            log("0.9.4 \(aNames[0]): counting \(cOff) → \(cOn), A WER \(String(format: "%.1f", wOff)) → \(String(format: "%.1f", wOn)), \(on.report?.summary ?? "no check")")
            // Overlap: B counts OVER A (same start), -4 and 0 dB (report only).
            for db: Float in [-4, 0] {
                let bo = scaled(countRaw, to: level * pow(10, db / 20))
                var m = [Float](repeating: 0, count: max(bo.count, a.count) + 16_000)
                for (i, s) in a.enumerated() { m[i + 8_000] += s }
                for (i, s) in bo.enumerated() { m[i + 8_000] += s }
                m = addNoise(m, noise: noise, snrDB: 15)
                let o0 = try await take(m, check: nil), o1 = try await take(m, check: request)
                if let r = o1.report { added.append(r.addedMs) }
                let key = db == -4 ? "overlap_minus4db" : "overlap_0db"
                var e = overlap[key] ?? ["counting_heard_off": 0, "counting_heard_on": 0, "a_wer_off_pct": [Double](), "a_wer_on_pct": [Double]()]
                e["counting_heard_off"] = (e["counting_heard_off"] as? Int ?? 0) + countingWords(o0.text, own: own)
                e["counting_heard_on"] = (e["counting_heard_on"] as? Int ?? 0) + countingWords(o1.text, own: own)
                e["a_wer_off_pct"] = (e["a_wer_off_pct"] as? [Double] ?? []) + [ownWER(o0.text, reference: aRef)]
                e["a_wer_on_pct"] = (e["a_wer_on_pct"] as? [Double] ?? []) + [ownWER(o1.text, reference: aRef)]
                overlap[key] = e
            }
            // Clean room: A alone, no second voice, no noise → same text.
            let c0 = try await take(a, check: nil), c1 = try await take(a, check: request)
            if let r = c1.report { added.append(r.addedMs) }
            clean.append(["same": c0.text == c1.text, "off": c0.text, "on": c1.text, "check": reportDict(c1.report)])
            if c0.text != c1.text { fail.append("0.9.4 clean_room_unchanged: '\(c0.text)' vs '\(c1.text)'") }
            // A real second human voice (another LibriSpeech speaker) first, then A (report only).
            var hb: [Float] = []
            for n in humanB { hb += try load(n) + [Float](repeating: 0, count: 6_400) }
            hb = scaled(hb, to: level)
            let hm = addNoise(hb + [Float](repeating: 0, count: 8_000) + a, noise: noise, snrDB: 15)
            let h0 = try await take(hm, check: nil), h1 = try await take(hm, check: request)
            if let r = h1.report { added.append(r.addedMs) }
            let hbRef = humanB.compactMap { refs[$0] }.joined(separator: " ")
            let s0 = NearbyTalkerBench.score(primary: aRef, background: hbRef, hypothesis: h0.text)
            let s1 = NearbyTalkerBench.score(primary: aRef, background: hbRef, hypothesis: h1.text)
            human.append(["other_words_heard_off": s0["background_words"] ?? 0, "other_words_heard_on": s1["background_words"] ?? 0,
                          "a_wer_off": s0["primary_wer"] ?? 0, "a_wer_on": s1["primary_wer"] ?? 0, "check": reportDict(h1.report)])
        }
        let removed = countOff > 0 ? Double(countOff - countOn) / Double(countOff) * 100 : 0
        out["counting_removed"] = ["heard_off": countOff, "heard_on": countOn, "removed_pct": removed,
                                   "spoken": numberWords.count * speakers.count, "pass": removed >= 90]
        if countOff == 0 { fail.append("0.9.4 counting_removed: no counting words heard with the check off (fixture broken)") }
        else if removed < 90 { fail.append(String(format: "0.9.4 counting_removed: %.0f%% < 90%% (%d → %d)", removed, countOff, countOn)) }
        let mOff = werOff.reduce(0, +) / Double(max(1, werOff.count)), mOn = werOn.reduce(0, +) / Double(max(1, werOn.count))
        out["my_words_kept"] = ["a_wer_off_pct": werOff, "a_wer_on_pct": werOn, "mean_off": mOff, "mean_on": mOn,
                                "pass": mOn <= mOff + 2.0]
        if mOn > mOff + 2.0 { fail.append(String(format: "0.9.4 my_words_kept: A WER %.1f%% → %.1f%% (> +2 points)", mOff, mOn)) }
        for (k, v) in overlap { out[k] = v.merging(["report_only": true]) { a, _ in a } }
        out["clean_room_unchanged"] = clean
        out["human_second_voice"] = human
        let p = p95(added)
        out["latency"] = ["added_ms": added, "p95_added_ms": p, "release_ms_off": releaseOff, "release_ms_on": releaseOn,
                          "samples": added.count, "pass": p <= 200,
                          "note": "time after the speech model: last grid windows + the check (runner, not a real Mac)"]
        if added.isEmpty { fail.append("0.9.4 latency: the check never ran") }
        else if p > 200 { fail.append(String(format: "0.9.4 latency: P95 %.0f ms added > 200 ms", p)) }
        out["rows"] = rows
        log(String(format: "0.9.4 counting removed %.0f%% (%d → %d), A WER %.1f → %.1f, P95 added %.0f ms", removed, countOff, countOn, mOff, mOn, p))
        return (out, fail)
    }
}
