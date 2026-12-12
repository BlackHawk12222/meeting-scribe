// SelfTest092.swift
// 0.9.2 targeted checks + A/B measurements (GitHub Actions macOS runner = virtual Mac, no Neural
// Engine; synthetic `say` voices where noted). Numbers are runner numbers, not a real Mac's.
//
// Phase 1 (models):
//   fluidaudio_version   – the build resolved FluidAudio 0.18.7 (Package.resolved in the bundle).
//   decode_terms         – decode-time "Boost my words" never boosts everyday / common / short words.
//   embedding_ab         – AMI ES2004a (first 300 s, real meeting) diarized ONCE, then Scribe's voice
//                          vectors made with WeSpeaker vs CAM++ v2: DER of the diarizer turns (same for
//                          both: FluidAudio's VBx always clusters on WeSpeaker), DER after words-first
//                          (assigns missed speech by voice vector, so it depends on the model), and
//                          speaker-verification EER on reference turns. Same again with crowd noise
//                          mixed in at 5 dB SNR (the noisy bench's noise file).
//   v3_decode_vocab_ab   – Parakeet v3 with vs without decode-time vocabulary: LibriSpeech WER (40
//                          real clips), term hits on synthetic sentences, terms inserted into
//                          "false friend" sentences.
// Phase 2 (ignore unimportant speakers): see SelfTest092+Background.swift.

import Foundation
import FluidAudio

enum SelfTest092 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        var fail: [String] = []
        let v = fluidAudioVersion(); out["fluidaudio_version"] = v.0; fail += v.1
        let d = decodeTermsCheck(); out["decode_terms"] = d.0; fail += d.1
        let bg = await SelfTest092Background.run()
        out["background_speakers"] = bg.0; fail += bg.1
        SelfTest.mark("v092 background done")
        do {
            let e = try await embeddingAB(); out["embedding_ab"] = e.0; fail += e.1
        } catch { out["embedding_ab_error"] = "\(error)"; fail.append("0.9.2 embedding A/B: \(error.localizedDescription)") }
        SelfTest.mark("v092 embedding_ab done")
        do {
            out["v3_decode_vocab_ab"] = try await v3DecodeVocabAB()
        } catch { out["v3_decode_vocab_ab_error"] = "\(error)" }
        SelfTest.mark("v092 v3_decode_vocab_ab done")
        out["measured_on"] = "GitHub Actions macOS runner (virtual Mac, no Neural Engine); AMI + LibriSpeech real speech, vocabulary sentences synthetic (say)"
        for f in fail { log("0.9.2 FAIL: \(f)") }
        return (out, fail)
    }

    // MARK: FluidAudio version

    static func fluidAudioVersion() -> ([String: Any], [String]) {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("Licenses/Package.resolved"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pins = json["pins"] as? [[String: Any]] else {
            return (["resolved": "missing"], ["0.9.2: Package.resolved not in the app bundle"])
        }
        let fa = pins.first { ($0["identity"] as? String) == "fluidaudio" }
        let ver = (fa?["state"] as? [String: Any])?["version"] as? String ?? "?"
        return (["fluidaudio": ver], ver == "0.18.7" ? [] : ["0.9.2: FluidAudio resolved \(ver), want 0.18.7"])
    }

    // MARK: Decode-time vocabulary filter

    static func decodeTermsCheck() -> ([String: Any], [String]) {
        var f: [String] = []
        let terms = Vocabulary.terms(from: Vocabulary.defaults + ["meeting", "the robot", "Kubernetes", "OK", "Supabase"])
        let kept = SpeechEngine.decodeTerms(terms).map(\.text)
        for bad in ["Notion", "Scribe", "VEX", "CAD", "V5", "meeting", "the robot", "OK"] where kept.contains(bad) {
            f.append("0.9.2 decode vocabulary boosts the common/short word '\(bad)'")
        }
        for good in ["Figma", "Xcode", "Kubernetes"] where !kept.contains(good) {
            f.append("0.9.2 decode vocabulary dropped the uncommon term '\(good)'")
        }
        return (["kept": kept], f)
    }

    // MARK: Speaker embedding A/B (AMI)

    struct Turn { var speaker: String; var span: Range<Double> }

    /// Reference turns of one speaker that overlap nobody else, at least 2 s long (≤ 10 per speaker).
    static func cleanTurns(_ ref: [SelfTest.RefSeg]) -> [Turn] {
        var by: [String: [Turn]] = [:]
        for r in ref where r.end - r.start >= 2 {
            let overlaps = ref.contains { $0.speaker != r.speaker && $0.start < r.end && $0.end > r.start }
            if !overlaps { by[r.speaker, default: []].append(Turn(speaker: r.speaker, span: r.start..<min(r.end, r.start + 8))) }
        }
        return by.values.flatMap { $0.sorted { ($0.span.upperBound - $0.span.lowerBound) > ($1.span.upperBound - $1.span.lowerBound) }.prefix(10) }
    }

    /// Equal error rate of same-speaker vs different-speaker cosine scores (percent).
    static func eer(same: [Float], diff: [Float]) -> Double {
        guard !same.isEmpty, !diff.isEmpty else { return -1 }
        var best = (gap: Double.infinity, eer: 100.0)
        for t in stride(from: -1.0, through: 1.0, by: 0.005) {
            let frr = Double(same.filter { Double($0) < t }.count) / Double(same.count)
            let far = Double(diff.filter { Double($0) >= t }.count) / Double(diff.count)
            if abs(frr - far) < best.gap { best = (abs(frr - far), (frr + far) / 2 * 100) }
        }
        return (best.eer * 100).rounded() / 100
    }

    static func der(_ ref: [SelfTest.RefSeg], _ hyp: [TimedSpeakerSegment]) -> DERResult {
        DiarizationDER.compute(
            ref: ref.map { DERSpeakerSegment(speaker: $0.speaker, start: $0.start, end: $0.end) },
            hyp: hyp.filter { $0.endTimeSeconds > $0.startTimeSeconds }.map {
                DERSpeakerSegment(speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
            })
    }

    static func r4(_ x: Double) -> Double { (x * 10_000).rounded() / 10_000 }

    /// One audio condition: diarize once, then each embedding model.
    static func abCondition(samples: [Float], ref: [SelfTest.RefSeg]) async throws -> [String: Any] {
        let engine = SpeechEngine.shared
        let prepared = try await engine.prepareDiarization(samples: samples)
        let words = try await engine.transcribe(samples: samples).words
        let turns = cleanTurns(ref)
        var out: [String: Any] = ["reference_speakers": Set(ref.map(\.speaker)).count, "verification_turns": turns.count]
        for model in SpeakerEmbeddingModel.allCases {
            await engine.setEmbeddingOverride(model)
            var r: [String: Any] = [:]
            do {
                let te = Date()
                let vecs = try await engine.vectors(samples: samples, spans: turns.map(\.span), model: model).map(VoiceMath.normalize)
                r["embed_ms_per_turn"] = (Date().timeIntervalSince(te) * 1000 / Double(max(1, turns.count))).rounded()
                var same: [Float] = [], diff: [Float] = []
                for i in 0..<vecs.count { for j in (i + 1)..<vecs.count {
                    let c = VoiceMath.cosine(vecs[i], vecs[j])
                    if turns[i].speaker == turns[j].speaker { same.append(c) } else { diff.append(c) }
                } }
                r["verification_eer_percent"] = eer(same: same, diff: diff)
                r["mean_cos_same"] = same.isEmpty ? 0 : r4(Double(same.reduce(0, +) / Float(same.count)))
                r["mean_cos_diff"] = diff.isEmpty ? 0 : r4(Double(diff.reduce(0, +) / Float(diff.count)))
                let d = try await engine.cluster(prepared, samples: samples, setting: DiarizerSetting(embedding: model))
                let raw = der(ref, d.segments)
                let wf = await engine.wordsFirstSegments(d.segments, words: words, clusters: d.clusters,
                                                         samples: samples, enabled: true)
                let after = der(ref, wf)
                r["clusters"] = d.clusters.count
                r["der_diarizer"] = r4(raw.der)
                r["der_after_words_first"] = r4(after.der)
                r["der_after_words_first_miss_fa_conf_seconds"] = [r4(after.miss), r4(after.falseAlarm), r4(after.confusion)]
            } catch {
                r["error"] = "\(error)"
            }
            out[model.rawValue] = r
            await engine.setEmbeddingOverride(nil)
        }
        return out
    }

    static func embeddingAB() async throws -> ([String: Any], [String]) {
        guard let wav = SelfTest.argValue("--meeting-wav") else { return (["skipped": "no --meeting-wav"], []) }
        try await SpeechEngine.shared.prepare { _, _ in }
        let seconds = 300.0
        let rttm = try String(contentsOf: URL(string: "\(SelfTest.rttmBase)/ES2004a.rttm")!, encoding: .utf8)
        let ref = SelfTest.parseRTTM(rttm, limit: seconds)
        let samples = Array(try SpeechEngine.loadSamples(URL(fileURLWithPath: wav)).prefix(Int(seconds * 16_000)))
        var out: [String: Any] = ["meeting": "AMI ES2004a first \(Int(seconds)) s"]
        var f: [String] = []
        log("0.9.2 embedding A/B: clean")
        let clean = try await abCondition(samples: samples, ref: ref)
        out["clean"] = clean
        if let np = SelfTest.argValue("--noise-wav"), let noise = try? SpeechEngine.loadSamples(URL(fileURLWithPath: np)), !noise.isEmpty {
            log("0.9.2 embedding A/B: crowd noise 5 dB")
            out["crowd_5db"] = try await abCondition(samples: VoiceBench.mix(samples, noise: noise, offset: 0, snr: 5), ref: ref)
        } else { out["crowd_5db"] = "skipped (no --noise-wav)" }
        func derWF(_ cond: Any?, _ m: SpeakerEmbeddingModel) -> Double? {
            ((cond as? [String: Any])?[m.rawValue] as? [String: Any])?["der_after_words_first"] as? Double
        }
        if let a = derWF(clean, .wespeaker), let b = derWF(clean, .campPlusV2) {
            out["campplus_lower_der_clean"] = b < a
            var noisyLower: Bool?
            if let na = derWF(out["crowd_5db"], .wespeaker), let nb = derWF(out["crowd_5db"], .campPlusV2) { noisyLower = nb < na }
            out["campplus_lower_der_noisy"] = noisyLower.map { $0 as Any } ?? "n/a"
            out["recommend_default"] = (b < a && noisyLower != false) ? SpeakerEmbeddingModel.campPlusV2.rawValue : SpeakerEmbeddingModel.wespeaker.rawValue
        } else {
            f.append("0.9.2 embedding A/B: DER missing for a model (see embedding_ab)")
        }
        out["default_in_this_build"] = SpeakerEmbeddingModel.defaultModel.rawValue
        if derWF(clean, .wespeaker) == nil { f.append("0.9.2: WeSpeaker path failed on AMI") }
        return (out, f)
    }

    // MARK: Parakeet v3 decode-time vocabulary A/B

    static func v3DecodeVocabAB() async throws -> [String: Any] {
        guard let libri = SelfTest.argValue("--libri-dir") else { return ["skipped": "no --libri-dir"] }
        let tl = Date()
        let ms = await MainActor.run { ModelStore.shared }
        try? await ms.ensure(["asr-v3"])
        let mgr = try await SpeechEngine.loadManager(.multilingual)
        var out: [String: Any] = ["load_seconds": Date().timeIntervalSince(tl)]
        let terms = SpeechEngine.decodeTerms(Vocabulary.terms(from: Vocabulary.defaults))
        out["terms"] = terms.map(\.text)
        let fa = terms.map { CustomVocabularyTerm(text: $0.text, weight: nil, aliases: $0.aliases.isEmpty ? nil : $0.aliases) }
        func tx(_ a: [Float]) async throws -> String {
            var x = a
            if x.count < 16_000 { x += [Float](repeating: 0, count: 16_000 - x.count) }
            var st = TdtDecoderState.make(decoderLayers: await mgr.decoderLayerCount)
            return try await mgr.transcribe(x, decoderState: &st).text
        }
        let dir = URL(fileURLWithPath: libri, isDirectory: true)
        let refs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("refs.json")))
        var clips: [(String, [Float])] = []
        for name in refs.keys.sorted() { clips.append((name, try SpeechEngine.loadSamples(dir.appendingPathComponent(name)))) }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("v092vocab", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var synth: [(String, [String], [Float])] = []
        for (i, (s, t)) in (SelfTest.vocabSentences + SelfTest.falseFriendSentences.map { ($0, []) }).enumerated() {
            let u = tmp.appendingPathComponent("v\(i).wav")
            if SelfTest.say(s, to: u), let a = try? SpeechEngine.loadSamples(u) { synth.append((s, t, a)) }
        }
        for on in [false, true] {
            await mgr.setCustomVocabulary(on ? fa : [])
            var words = 0, edits = 0
            for (name, a) in clips {
                let ref = VoiceScoring.tokens(refs[name] ?? "").map(\.norm)
                let hyp = VoiceScoring.tokens(try await tx(a)).map(\.norm)
                words += ref.count; edits += VoiceScoring.align(ref, hyp).edits
            }
            var hits = 0, want = 0, inserted: [String] = []
            for (s, t, a) in synth {
                let text = try await tx(a)
                let boosted = t.filter { term in terms.contains { $0.text == term } }
                want += boosted.count
                hits += boosted.filter { text.contains($0) }.count
                inserted += SelfTest.insertedTerms(text, reference: s)
            }
            out[on ? "with_vocab" : "without_vocab"] = [
                "librispeech_wer_percent": (Double(edits) / Double(max(words, 1)) * 10_000).rounded() / 100,
                "words": words, "boosted_term_hits": "\(hits)/\(want)", "inserted_terms": inserted,
            ] as [String: Any]
        }
        await mgr.setCustomVocabulary([])
        if let a = out["without_vocab"] as? [String: Any], let b = out["with_vocab"] as? [String: Any],
           let wa = a["librispeech_wer_percent"] as? Double, let wb = b["librispeech_wer_percent"] as? Double {
            let insA = (a["inserted_terms"] as? [String])?.count ?? 0, insB = (b["inserted_terms"] as? [String])?.count ?? 0
            out["as_good_or_better"] = wb <= wa && insB <= insA
        }
        out["note"] = "Parakeet v3 raw text (no text pass); synthetic say voices for the term sentences"
        return out
    }
}
