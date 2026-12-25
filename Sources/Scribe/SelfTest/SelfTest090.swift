// SelfTest090.swift
// `Scribe --selftest --suite targeted`: the 0.9 checks.
//   only_my_voice_big – "Only my voice" on 6 LibriSpeech speaker pairs: a separate turn, and TRUE
//                       overlap (both talk at once) with the other voice 8, 4 and 0 dB below/at
//                       the primary. Background words removed and primary WER, off vs on.
//   accuracy_guard    – dictation WER on the 40 bundled LibriSpeech clips; FAILS the build if it is
//                       more than 0.5 points worse than Resources/SelfTest/accuracy_baseline.json
//   speed_log         – the "TIMING launch→ready" / "TIMING first press …" lines in scribe.log
//   notes             – action items + decisions (rules), not-a-task phrases, Notion Markdown, PDF
//   search            – every word across titles, notes, transcripts; ranking; snippets
//   accessibility     – contrast of the new text/colour pairs
// GitHub runner = virtual Mac, no Neural Engine. LibriSpeech mixes are synthetic (software).

import AppKit
import Foundation
import PDFKit
import SwiftUI

enum SelfTest090 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        var fail: [String] = []
        let n = notesChecks(); out["notes"] = n.0; fail += n.1
        let e = await MainActor.run { exportChecks() }; out["export"] = e.0; fail += e.1
        let s = searchChecks(); out["search"] = s.0; fail += s.1
        // Unnamed call voices showed the raw key ("Speaker call:4").
        let room: String = Store.fallbackName(key: "S2")
        let call: String = Store.fallbackName(key: "call:S4")
        out["speaker_fallback_names"] = [room, call]
        if room != "Speaker 2" || call != "Call speaker 4" { fail.append("Speaker names: \(room) / \(call)") }
        let a = await MainActor.run { contrastChecks() }; out["accessibility"] = a.0; fail += a.1
        if let dir = SelfTest.argValue("--libri-dir") {
            do {
                let g = try await accuracyGuard(libriDir: dir); out["accuracy_guard"] = g.0; fail += g.1
            } catch { fail.append("Accuracy guard: \(error.localizedDescription)") }
            do { out["only_my_voice_big"] = try await onlyMyVoiceBig(libriDir: dir) }
            catch { fail.append("Only my voice (big): \(error.localizedDescription)") }
        } else {
            out["accuracy_guard"] = "skipped (needs --libri-dir)"
        }
        // Last: the dictation models were loaded above, so the launch line is in scribe.log by now.
        let t = speedLogChecks(); out["speed_log"] = t.0; fail += t.1
        for f in fail { log("0.9 FAIL: \(f)") }
        return (out, fail)
    }

    // MARK: 7. Only my voice, bigger

    /// (primary speaker's enrollment clip, primary test clip, background clip from another speaker)
    static let pairs: [(String, String, String)] = [
        ("ls_1580-141083-0003.wav", "ls_1580-141083-0004.wav", "ls_2830-3980-0023.wav"),
        ("ls_1188-133604-0042.wav", "ls_1188-133604-0007.wav", "ls_5105-28233-0009.wav"),
        ("ls_3575-170457-0043.wav", "ls_3575-170457-0035.wav", "ls_4077-13751-0012.wav"),
        ("ls_8463-294825-0012.wav", "ls_8463-294828-0023.wav", "ls_5639-40744-0028.wav"),
        ("ls_8224-274381-0015.wav", "ls_8224-274384-0012.wav", "ls_1284-1180-0008.wav"),
        ("ls_2830-3980-0017.wav", "ls_2830-3980-0023.wav", "ls_7729-102255-0041.wav"),
    ]

    static func onlyMyVoiceBig(libriDir: String) async throws -> [String: Any] {
        let dir = URL(fileURLWithPath: libriDir, isDirectory: true)
        let refs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("refs.json")))
        func load(_ name: String) throws -> [Float] { try SpeechEngine.loadSamples(dir.appendingPathComponent(name)) }
        try await SpeechEngine.shared.prepareDictation(model: .english, prewarm: false) { _, _ in }
        // condition name → (background relative dB, start: nil = after the primary + 1.5 s, 0 = same time)
        let conditions: [(String, Float, Bool)] = [("separate_turn_-8dB", -8, false), ("overlap_-8dB", -8, true),
                                                   ("overlap_-4dB", -4, true), ("overlap_0dB", 0, true)]
        var totals: [String: [String: Int]] = [:]
        var rows: [[String: Any]] = []
        for (enrollName, primaryName, backgroundName) in pairs {
            guard let pRef = refs[primaryName], let bRef = refs[backgroundName] else { throw CocoaError(.fileReadCorruptFile) }
            let enrollment = try load(enrollName), primary = try load(primaryName), background = try load(backgroundName)
            let voice = try await SpeechEngine.shared.embedSpans(samples: enrollment, spans: [0..<(Double(enrollment.count) / 16_000)])
            guard voice.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
            var row: [String: Any] = ["primary": primaryName, "background": backgroundName, "enrollment": enrollName]
            for (cond, db, overlap) in conditions {
                let start = overlap ? 0 : primary.count + 24_000
                let audio = NearbyTalkerBench.mix(primary: primary, background: background, backgroundStart: start, relativeDB: db)
                let off = try await SpeechEngine.shared.dictate(samples: audio)
                let on = try await SpeechEngine.shared.dictate(samples: audio, enrolledVoice: voice)
                let so = NearbyTalkerBench.score(primary: pRef, background: bRef, hypothesis: off.text)
                let sn = NearbyTalkerBench.score(primary: pRef, background: bRef, hypothesis: on.text)
                row[cond] = ["off": so, "on": sn]
                var t = totals[cond] ?? [:]
                t["eligible_background_words", default: 0] += so["eligible_background_words"] as? Int ?? 0
                t["background_words_off", default: 0] += so["background_words"] as? Int ?? 0
                t["background_words_on", default: 0] += sn["background_words"] as? Int ?? 0
                t["primary_words", default: 0] += so["primary_words"] as? Int ?? 0
                t["primary_edits_off", default: 0] += so["primary_edits"] as? Int ?? 0
                t["primary_edits_on", default: 0] += sn["primary_edits"] as? Int ?? 0
                totals[cond] = t
            }
            rows.append(row)
        }
        var summary: [String: Any] = [:]
        for (cond, t) in totals {
            let w = Double(max(t["primary_words"] ?? 0, 1))
            let bgOff: Int = t["background_words_off"] ?? 0
            let bgOn: Int = t["background_words_on"] ?? 0
            let editsOff: Double = Double(t["primary_edits_off"] ?? 0)
            let editsOn: Double = Double(t["primary_edits_on"] ?? 0)
            var c: [String: Any] = [:]
            c["background_words_heard_off"] = bgOff
            c["background_words_heard_on"] = bgOn
            c["background_words_removed"] = bgOff - bgOn
            c["eligible_background_words"] = t["eligible_background_words"] ?? 0
            c["primary_words"] = t["primary_words"] ?? 0
            c["primary_wer_off"] = editsOff / w
            c["primary_wer_on"] = editsOn / w
            summary[cond] = c
        }
        return ["measured_on": "GitHub Actions macOS runner (virtual Mac, no Neural Engine); synthetic LibriSpeech mixes",
                "pairs": pairs.count, "summary": summary, "rows": rows]
    }

    // MARK: 8. accuracy guard

    struct Baseline: Codable {
        var dictationWERPercent: Double
        var clips: Int
        var words: Int
        var measured: String
    }

    static let allowedWorseningPoints = 0.5

    /// true = OK (not more than 0.5 points worse).
    static func withinGuard(currentPercent: Double, baselinePercent: Double) -> Bool {
        currentPercent <= baselinePercent + allowedWorseningPoints + 1e-9
    }

    static func loadBaseline() -> Baseline? {
        guard let url = Bundle.main.url(forResource: "accuracy_baseline", withExtension: "json"),
              let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Baseline.self, from: d)
    }

    static func accuracyGuard(libriDir: String) async throws -> ([String: Any], [String]) {
        let dir = URL(fileURLWithPath: libriDir, isDirectory: true)
        let refs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("refs.json")))
        try await SpeechEngine.shared.prepareDictation(model: .english, prewarm: false) { _, _ in }
        var words = 0, edits = 0, clips = 0
        var worst: [(String, Int)] = []
        for name in refs.keys.sorted() {
            let samples = try SpeechEngine.loadSamples(dir.appendingPathComponent(name))
            let r = try await SpeechEngine.shared.dictate(samples: samples)
            let ref = VoiceScoring.tokens(refs[name] ?? "").map(\.norm)
            let hyp = VoiceScoring.tokens(r.text).map(\.norm)
            let e = VoiceScoring.align(ref, hyp).edits
            words += ref.count; edits += e; clips += 1
            if e > 0 { worst.append((name, e)) }
        }
        let wer = Double(edits) / Double(max(words, 1)) * 100
        var r: [String: Any] = ["clips": clips, "words": words, "edits": edits,
                                "dictation_wer_percent": (wer * 100).rounded() / 100,
                                "model": SpeechModel.english.title,
                                "clips_with_errors": worst.sorted { $0.1 > $1.1 }.prefix(10).map { "\($0.0): \($0.1)" },
                                "allowed_worsening_points": allowedWorseningPoints,
                                "measured_on": "GitHub Actions macOS runner (virtual Mac, no Neural Engine); LibriSpeech test-clean, real speech"]
        var f: [String] = []
        let rules = [withinGuard(currentPercent: 2.0, baselinePercent: 1.6),
                     withinGuard(currentPercent: 2.1, baselinePercent: 1.6),
                     !withinGuard(currentPercent: 2.2, baselinePercent: 1.6)]
        r["rule_checks"] = rules
        if rules != [true, true, true] { f.append("Accuracy guard: the 0.5-point rule is wrong") }
        if let b = loadBaseline() {
            r["baseline_percent"] = b.dictationWERPercent
            r["baseline_measured"] = b.measured
            r["change_points"] = ((wer - b.dictationWERPercent) * 100).rounded() / 100
            if b.clips != clips || b.words != words {
                f.append("Accuracy guard: the clip set changed (\(clips) clips / \(words) words vs baseline \(b.clips) / \(b.words)); re-measure the baseline")
            } else if !withinGuard(currentPercent: wer, baselinePercent: b.dictationWERPercent) {
                f.append(String(format: "Accuracy guard: dictation WER %.2f%% is more than %.1f points worse than the baseline %.2f%%",
                                wer, allowedWorseningPoints, b.dictationWERPercent))
            }
            r["guard"] = f.isEmpty ? "passed" : "failed"
        } else {
            // Record mode: no baseline yet. Nothing to compare with, so this run does not fail; it
            // prints the measurement to commit as Resources/SelfTest/accuracy_baseline.json.
            let runID = ProcessInfo.processInfo.environment["GITHUB_RUN_ID"] ?? "local"
            let rec = Baseline(dictationWERPercent: (wer * 100).rounded() / 100, clips: clips, words: words,
                               measured: "\(SpeechModel.english.title), LibriSpeech test-clean (real speech), GitHub Actions macOS runner (virtual Mac, no Neural Engine), run \(runID)")
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let json = (try? enc.encode(rec)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            r["baseline_percent"] = "missing"
            r["guard"] = "recorded (no baseline yet; not guarded this run)"
            r["baseline_record"] = json
            log("ACCURACY_BASELINE_RECORD:" + json.replacingOccurrences(of: "\n", with: " "))
        }
        return (r, f)
    }

    // MARK: 9. speed lines in scribe.log

    static func speedLogChecks() -> ([String: Any], [String]) {
        let line = AppLog.timingLine("launch→ready", ms: 1834.4, detail: "process start → dictation models loaded")
        let tail = (try? String(contentsOf: AppLog.url, encoding: .utf8)) ?? ""
        let launch = tail.split(separator: "\n").last(where: { $0.contains("TIMING launch→ready") }).map { String($0) }
        var f: [String] = []
        if !(line.hasPrefix("TIMING launch→ready 1834 ms (") && line.contains(AppLog.versionTag)) { f.append("Speed log: line format") }
        // The per-dictation line (DictationTiming.swift), on made-up moments.
        let p = Date(timeIntervalSince1970: 1_000)
        func at(_ ms: Double) -> Date { p.addingTimeInterval(ms / 1000) }
        var dt = DictationTiming(pressed: p, released: at(2_000), micStopRequested: at(2_150), micStopped: at(2_153),
                                 feedDone: at(2_160), modelsReady: at(2_160), textReady: at(2_300), sent: at(2_350),
                                 inserted: at(2_362), via: "clipboard-read", idle: 6, uptime: 60, modelsReadyAtPress: true,
                                 pressToAudioMs: 71, audioSeconds: 2.1, tachys: "full", quiet: false,
                                 ai: "used", aiWords: 9, aiHeadStartMs: 5_400,
                                 parts: [("asr", 120), ("vocab", nil)], method: "pasted", app: "com.example.app")
        let d = dt.detail
        for want in ["kind=warm", "press_audio=71", "hold=2000", "release_text=300", "text_sent=50", "sent_inserted=12",
                     "tail=150", "pipeline=140", "asr=120", "vocab=na", "tachys=full", "ai_words=9",
                     "ai=used", "ai_head_start=5400"] where !d.split(separator: " ").contains(Substring(want)) {
            f.append("Dictation timing line: no \(want) in \(d)")
        }
        if abs(dt.headlineMs - 350) > 0.5 { f.append("Dictation timing: headline \(dt.headlineMs), wanted 350") }
        dt.inserted = at(2_310)          // read before ⌘V = a clipboard manager, not the insertion
        if !dt.detail.contains("sent_inserted=na via=read-before-paste") { f.append("Dictation timing: early clipboard read counted") }
        if [nil, 5, 40, 95].map({ DictationTiming.kind(idle: $0).rawValue }) != ["first", "warm", "mid", "idle"] {
            f.append("Dictation timing: kinds")
        }
        // The self-test loads the dictation models in this process, so the launch line is there.
        if launch == nil { f.append("Speed log: no TIMING launch→ready line in scribe.log") }
        return (["format_example": line, "dictation_example": d, "launch_line_logged": launch ?? "none",
                 "note": "the numbers in these lines come from whatever Mac runs Scribe; the runner's are not a real Mac's"], f)
    }

    // MARK: 10. notes

    static func sampleLines() -> [NotesLine] {
        [NotesLine(speaker: "Robin Vale", text: "Okay, I'll go first. Let me see what we have."),
         NotesLine(speaker: "Ada Fenwick", text: "We decided to ship the beta on Friday. Can you hear me?"),
         NotesLine(speaker: "Robin Vale", text: "I'll send the release notes to the team by Thursday."),
         NotesLine(speaker: "Ada Fenwick", text: "Let's go with the blue logo for the launch page."),
         NotesLine(speaker: "Robin Vale", text: "Should we use the old server? We'll see."),
         NotesLine(speaker: "Ada Fenwick", text: "Can you book the meeting room for Monday?")]
    }

    static func notesChecks() -> ([String: Any], [String]) {
        let n = NotesMaker.extractive(lines: sampleLines())
        let tasks = n.actionItems.map(\.task)
        let ds = n.decisions ?? []
        let legacy = try? JSONDecoder().decode(MeetingNotes.self, from: Data(
            #"{"summary":"s","keyPoints":[],"actionItems":[],"method":"rules","createdAt":0,"seconds":0}"#.utf8))
        var r: [String: Bool] = [:]
        r["task_found"] = tasks.contains { $0.contains("release notes") }
        r["request_found"] = tasks.contains { $0.contains("book the meeting room") }
        r["meeting_talk_not_a_task"] = !tasks.contains { $0.contains("go first") || $0.contains("Let me see") || $0.contains("We'll see") }
        r["decision_found"] = ds.contains { $0.contains("ship the beta on Friday") } && ds.contains { $0.contains("blue logo") }
        r["decision_names_speaker"] = ds.contains { $0.hasSuffix("(Ada Fenwick)") }
        r["question_not_a_decision"] = !ds.contains { $0.contains("old server") }
        r["old_notes_load"] = legacy != nil && legacy?.decisions == nil
        return (["checks": r, "action_items": tasks, "decisions": ds,
                 "apple_intelligence": AppleIntelligence.isAvailable ? "available (decisions also asked of the model)" : AppleIntelligence.statusText],
                r.filter { !$0.value }.keys.sorted().map { "Notes: \($0)" })
    }

    // MARK: 12. export

    @MainActor static func sampleMeeting(lines: Int = 120) -> Meeting {
        var m = Meeting(title: "Launch plan * review", date: Date(timeIntervalSince1970: 1_800_000_000), duration: 1_830, audioFileName: "none.wav")
        m.status = .done
        m.clusters = [SpeakerCluster(key: "S1", talkSeconds: 900, centroid: [], spanEmbeddings: []),
                      SpeakerCluster(key: "call:S1", talkSeconds: 600, centroid: [], spanEmbeddings: [], isCall: true)]
        var utterances: [Utterance] = []
        for i in 0..<lines {
            let start: Double = Double(i) * 15
            let end: Double = start + 12
            let key: String = i % 2 == 0 ? "S1" : "call:S1"
            let text: String = i == 3 ? "# not a heading, and *not bold* either" : "Line \(i): we talked about the launch page and the beta."
            utterances.append(Utterance(start: start, end: end, speakerKey: key, text: text))
        }
        m.utterances = utterances
        var notes = NotesMaker.extractive(lines: sampleLines())
        notes.summary = "Robin Vale and Ada Fenwick planned the beta."
        m.notes = notes
        return m
    }

    @MainActor static func exportChecks() -> ([String: Any], [String]) {
        let m = sampleMeeting()
        let name: (String) -> String = { $0 == "S1" ? "Robin Vale" : "Ada Fenwick" }
        let md = Exporter.markdown(m, name: name)
        let pdf = Exporter.pdf(m, name: name)
        let doc = PDFDocument(data: pdf)
        let text = doc?.string ?? ""
        let shortPDF = Exporter.pdf(sampleMeeting(lines: 2), name: name)
        var shotSaved = false
        if let dir = SelfTest.argValue("--export-preview-dir"), let page = doc?.page(at: 0) {
            let img = page.thumbnail(of: NSSize(width: 1224, height: 1584), for: .mediaBox)
            if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                shotSaved = (try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("export-pdf-page1.png"))) != nil
            }
        }
        let mdSections: Bool = ["## Summary", "## Decisions", "## Action items", "## Who talked", "## Transcript"].allSatisfy { md.contains($0) }
        let pageCount: Int = doc?.pageCount ?? 0
        let shortPages: Int = PDFDocument(data: shortPDF)?.pageCount ?? 0
        let pdfText: Bool = text.contains("Decisions") && text.contains("Robin Vale") && text.contains("Line 119")
        var r: [String: Bool] = [:]
        r["md_title"] = md.hasPrefix("# Launch plan \\* review\n")
        r["md_sections"] = mdSections
        r["md_todos"] = md.contains("- [ ] ")
        r["md_no_code_spans"] = !md.contains("`")
        r["md_no_empty_todo"] = !md.contains("- [ ] \n")
        r["md_escapes_line_start"] = md.contains("\\# not a heading, and \\*not bold\\* either")
        r["md_call_marked"] = md.contains("**Ada Fenwick** (call)")
        r["pdf_is_pdf"] = pdf.starts(with: Data("%PDF".utf8))
        r["pdf_paginates"] = pageCount >= 3
        r["pdf_short_one_page"] = shortPages == 1
        r["pdf_has_text"] = pdfText
        return (["checks": r, "pdf_pages": doc?.pageCount ?? 0, "pdf_bytes": pdf.count, "md_chars": md.count,
                 "preview_png_saved": shotSaved, "md_head": String(md.prefix(600))],
                r.filter { !$0.value }.keys.sorted().map { "Export: \($0)" })
    }

    // MARK: 11. search

    static func searchChecks() -> ([String: Any], [String]) {
        func meeting(_ title: String, _ days: Double, _ lines: [String], decisions: [String] = []) -> Meeting {
            var m = Meeting(title: title, date: Date(timeIntervalSince1970: 1_800_000_000 + days * 86_400), duration: 600, audioFileName: "x.wav")
            m.status = .done
            m.utterances = lines.enumerated().map { Utterance(start: Double($0.offset) * 30, end: Double($0.offset) * 30 + 20, speakerKey: "S1", text: $0.element) }
            m.notes = MeetingNotes(summary: "Notes.", keyPoints: [], actionItems: [], method: .rules, createdAt: Date(), seconds: 0, decisions: decisions)
            return m
        }
        let a = meeting("Budget check", 1, ["We need the numbers by Friday.", "The budget is tight."])
        let b = meeting("Design sync", 2, ["Nothing about money.", "The Café logo is done.", "We talked budget twice: budget, budget."])
        let c = meeting("Robot build", 3, ["Motors and gears."], decisions: ["Use the blue frame (Robin Vale)"])
        let all = [a, b, c]
        func run(_ q: String) -> [MeetingSearch.Hit] {
            MeetingSearch.search(q, meetings: all, name: { _, _ in "Robin Vale" }, people: { _ in ["Ada Fenwick"] })
        }
        let budget = run("budget")
        let both = run("budget friday")
        let accent = run("cafe")
        let decision = run("blue frame")
        let person = run("ada")
        let none = run("zebra")
        var r: [String: Bool] = [:]
        r["title_match_first"] = budget.first?.id == a.id && budget.count == 2
        r["more_matches_next"] = budget.count == 2 && budget[1].id == b.id && budget[1].matches >= 3
        r["every_word_needed"] = both.map(\.id) == [a.id]
        r["accents_ignored"] = accent.map(\.id) == [b.id]
        r["transcript_line_time"] = accent.first?.field == .transcript && accent.first?.time == 30
        r["decisions_searched"] = decision.map(\.id) == [c.id] && decision.first?.field == .notes
        r["people_searched"] = person.count == 3
        r["nothing_found"] = none.isEmpty && run("  ").isEmpty
        return (["checks": r, "snippets": budget.map(\.snippet) + accent.map(\.snippet)],
                r.filter { !$0.value }.keys.sorted().map { "Search: \($0)" })
    }

    // MARK: 13. contrast

    @MainActor static func contrastChecks() -> ([String: Any], [String]) {
        func ns(_ c: Color) -> NSColor { NSColor(c) }
        let white = NSColor.white
        let pairs: [(String, NSColor, NSColor, Double)] = [
            ("white_on_indigo_tile", white, ns(Night.posterIndigo), 4.5),
            ("white_on_coral_tile_large", white, ns(Night.posterCoral), 3),
            ("white_on_green_tile_large", white, ns(Night.posterGreen), 3),
            ("white_on_black_tile", white, ns(Night.posterBlack), 7),
            ("text2_on_rail", ns(Night.text2), ns(Night.rail), 4.5),
            ("text2_on_well", ns(Night.text2), ns(Night.well), 4.5),
            ("text_on_selected", ns(Night.text), ns(Night.selected), 7),
            ("too_loud_text_on_surface", ns(Night.text), ns(Night.surface), 7),
            ("coral_capsule_text_on_black", ns(Night.posterCoral), ns(Night.posterBlack), 4.5),
            ("text_on_raised", ns(Night.text), ns(Night.raised), 7),
            ("unsure_word_text3_on_surface", ns(Night.text3), ns(Night.surface), 4.5),
            ("call_tag_text2_on_surface", ns(Night.text2), ns(Night.surface), 4.5),
        ]
        var r: [String: Any] = [:]
        var f: [String] = []
        for dark in [false, true] {
            var d: [String: Double] = [:]
            for (name, fg, bg, need) in pairs {
                let c = SelfTest072.contrast(fg, on: bg, dark: dark)
                d[name] = (c * 100).rounded() / 100
                if c < need { f.append("Contrast \(dark ? "dark" : "light"): \(name) \(String(format: "%.2f", c)) < \(need)") }
            }
            r[dark ? "dark" : "light"] = d
        }
        return (r, f)
    }
}
