// SelfTest092+Background.swift
// 0.9.2 Phase 2 checks: ignore unimportant speakers (announcers, PA, TV). Synthetic meetings and
// voice vectors in a throwaway library folder; no models, no audio files.
//
//  fold          – "Not important" folds the speaker's lines into Background rows; nothing deleted
//  left_out      – Background lines are not in notes (rules notes), search, .txt/.srt/.md export
//  undo          – Undo restores the exact state; "Bring back" keeps a speaker out of every rule
//  ignore_voice  – "Always ignore this voice" saves it; a later meeting folds only the matching
//                  speaker (not a different voice, not a speaker you confirmed); Un-ignore unfolds
//  only_named    – "Only people I named" folds unnamed speakers once someone is named; assigned
//                  microphones count as named; off by default
//  announcer     – the preview guess flags long one-way unanswered turns, adds the thin-sound sign
//                  on band-limited noise, never on wideband noise, and never folds by itself
//  codable       – meetings saved before 0.9.2 still load; the new fields survive a save

import Foundation

enum SelfTest092Background {
    static let announcer = "Flight two two is now boarding at gate seven"

    @MainActor static func sampleMeeting(title: String = "Practice") -> Meeting {
        var m = Meeting(title: title, date: Date(), duration: 120, audioFileName: "x.wav")
        m.status = .done
        let a = SelfTest072.vec(11), b = SelfTest072.vec(12), pa = SelfTest072.vec(13)
        m.clusters = [
            SpeakerCluster(key: "S1", talkSeconds: 40, centroid: a, spanEmbeddings: [SelfTest072.jitter(a, 1, 0.2)]),
            SpeakerCluster(key: "S2", talkSeconds: 35, centroid: b, spanEmbeddings: [SelfTest072.jitter(b, 2, 0.2)]),
            SpeakerCluster(key: "S3", talkSeconds: 36, centroid: pa,
                           spanEmbeddings: [SelfTest072.jitter(pa, 3, 0.2), SelfTest072.jitter(pa, 4, 0.2)]),
        ]
        // S1 and S2 talk back and forth; S3 makes two long announcements nobody answers.
        m.utterances = [
            Utterance(start: 0, end: 5, speakerKey: "S1", text: "Let's check the robot arm before the match."),
            Utterance(start: 5.4, end: 9, speakerKey: "S2", text: "The left motor is still loose."),
            Utterance(start: 9.5, end: 13, speakerKey: "S1", text: "Okay, tighten it and test the lift."),
            Utterance(start: 16, end: 34, speakerKey: "S3", text: announcer + ", please have your boarding pass ready."),
            Utterance(start: 41, end: 46, speakerKey: "S2", text: "We decided to use the long arm for the finals."),
            Utterance(start: 46.5, end: 52, speakerKey: "S1", text: "I will print the new gear tonight."),
            Utterance(start: 56, end: 74, speakerKey: "S3", text: "Final call for flight two two, the gate is closing."),
            Utterance(start: 81, end: 86, speakerKey: "S2", text: "Great, send me the file when it's done."),
        ]
        return m
    }

    @MainActor static func run() async -> ([String: Any], [String]) {
        var r: [String: Any] = [:]
        var f: [String] = []
        let defaults = UserDefaults.standard
        let savedOnlyNamed = defaults.object(forKey: BackgroundSpeakers.onlyNamedKey)
        let savedAI = defaults.object(forKey: "aiNotes")
        defaults.set(false, forKey: BackgroundSpeakers.onlyNamedKey)
        defaults.set(false, forKey: "aiNotes")      // deterministic rules notes
        defer {
            defaults.set(savedOnlyNamed, forKey: BackgroundSpeakers.onlyNamedKey)
            defaults.set(savedAI, forKey: "aiNotes")
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("st092-bg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = Store(folder: tmp)
        let m0 = sampleMeeting()
        store.meetings = [m0]
        let id = m0.id

        // fold
        let beforeOpt = store.setNotImportant(meetingID: id, key: "S3", true, remakeNotes: false)
        guard let m1 = store.meetings.first, let before = beforeOpt else { return (r, ["0.9.2 bg: setNotImportant failed"]) }
        let rows = BackgroundSpeakers.rows(m1, onlyNamed: false)
        let bgRows = rows.compactMap { row -> [Utterance]? in if case .background(let us) = row { return us } else { return nil } }
        r["fold"] = ["rows": rows.count, "background_rows": bgRows.count, "lines_kept": m1.utterances.count]
        if bgRows.count != 2 || bgRows.flatMap({ $0 }).contains(where: { $0.speakerKey != "S3" }) { f.append("0.9.2 bg: S3's two turns should fold into 2 Background rows") }
        if m1.utterances.count != m0.utterances.count { f.append("0.9.2 bg: lines were deleted (\(m1.utterances.count) of \(m0.utterances.count) left)") }
        if m1.foreground(onlyNamed: false).utterances.contains(where: { $0.speakerKey == "S3" }) { f.append("0.9.2 bg: foreground still has S3") }
        if !store.isBackground(meetingID: id, key: "S3") || store.isBackground(meetingID: id, key: "S1") { f.append("0.9.2 bg: isBackground wrong") }

        // left out of notes, search, export
        await store.makeNotes(id)
        let notes = store.meetings.first?.notes
        let notesText = ([notes?.summary ?? ""] + (notes?.keyPoints ?? []) + (notes?.decisions ?? []) + (notes?.actionItems.map(\.task) ?? []))
            .joined(separator: " ").lowercased()
        var lo: [String: Any] = ["notes_left_out": notes?.leftOut ?? [], "notes_made": notes != nil]
        if notes == nil { f.append("0.9.2 bg: notes were not made") }
        if notesText.contains("boarding") || notesText.contains("flight") { f.append("0.9.2 bg: the announcer is in the notes") }
        if notes?.leftOut != ["S3"] { f.append("0.9.2 bg: notes.leftOut = \(notes?.leftOut ?? [])") }
        if store.notesLeftOutChanged(store.meetings[0]) { f.append("0.9.2 bg: notes flagged stale right after making them") }
        let hitsBoarding = store.searchHits("boarding").count, hitsMotor = store.searchHits("motor").count
        lo["search_boarding"] = hitsBoarding; lo["search_motor"] = hitsMotor
        if hitsBoarding != 0 { f.append("0.9.2 bg: search finds a Background line") }
        if hitsMotor != 1 { f.append("0.9.2 bg: search lost a normal line") }
        let m2 = store.meetings[0]
        for fmt in [ExportFormat.txt, .srt, .md] {
            let text = Exporter.render(m2, format: fmt) { store.displayName(m2, key: $0) }
            if text.lowercased().contains("boarding") { f.append("0.9.2 bg: \(fmt.rawValue) export has a Background line") }
            if !text.contains("left motor") { f.append("0.9.2 bg: \(fmt.rawValue) export lost a normal line") }
        }
        if Exporter.attributed(m2.foreground(), name: { store.displayName(m2, key: $0) }).string.lowercased().contains("boarding") {
            f.append("0.9.2 bg: PDF text has a Background line")
        }
        r["left_out"] = lo

        // undo + bring back
        store.restoreBackground(before, remakeNotes: false)
        if store.isBackground(meetingID: id, key: "S3") { f.append("0.9.2 bg: Undo did not unfold S3") }
        if store.meetings[0].clusters.first(where: { $0.key == "S3" })?.keepInForeground != nil { f.append("0.9.2 bg: Undo left a Bring-back flag") }
        if !store.notesLeftOutChanged(store.meetings[0]) { f.append("0.9.2 bg: notes not flagged stale after Undo") }
        store.setNotImportant(meetingID: id, key: "S3", true, remakeNotes: false)
        store.setNotImportant(meetingID: id, key: "S3", false, remakeNotes: false)
        defaults.set(true, forKey: BackgroundSpeakers.onlyNamedKey)
        if let k = store.meetings[0].clusters.firstIndex(where: { $0.key == "S1" }) { store.meetings[0].clusters[k].personID = UUID() }
        let broughtBack = !store.isBackground(meetingID: id, key: "S3")
        let s2Folded = store.isBackground(meetingID: id, key: "S2")
        defaults.set(false, forKey: BackgroundSpeakers.onlyNamedKey)
        r["undo"] = ["brought_back_stays_with_only_named": broughtBack, "unnamed_s2_folds_with_only_named": s2Folded]
        if !broughtBack { f.append("0.9.2 bg: a speaker you brought back was folded again by Only people I named") }
        if !s2Folded { f.append("0.9.2 bg: Only people I named did not fold an unnamed speaker") }

        // always ignore this voice
        let vid = store.alwaysIgnore(meetingID: id, key: "S3", remakeNotes: false)
        var iv: [String: Any] = ["saved": store.ignoredVoices.count]
        if vid == nil || store.ignoredVoices.count != 1 { f.append("0.9.2 bg: Always ignore did not save the voice") }
        if store.meetings[0].clusters.first(where: { $0.key == "S3" })?.background != .ignoredVoice { f.append("0.9.2 bg: Always ignore did not fold the speaker") }
        var next = sampleMeeting(title: "Next week")
        let pa = SelfTest072.vec(13)
        next.clusters = [
            SpeakerCluster(key: "S1", talkSeconds: 40, centroid: SelfTest072.jitter(pa, 21, 0.3), spanEmbeddings: []),   // same PA voice
            SpeakerCluster(key: "S2", talkSeconds: 35, centroid: SelfTest072.vec(30), spanEmbeddings: []),               // someone else
            SpeakerCluster(key: "S3", talkSeconds: 20, centroid: SelfTest072.jitter(pa, 22, 0.3), spanEmbeddings: [], confirmed: true),
        ]
        store.meetings.append(next)
        store.applyBackgroundRules(to: next.id, samples: nil)
        let n2 = store.meetings[1]
        let folded = n2.clusters.filter { $0.background == .ignoredVoice }.map(\.key)
        iv["next_meeting_folded"] = folded
        if folded != ["S1"] { f.append("0.9.2 bg: ignored voice folded \(folded) in the next meeting, want [S1] (S3 is confirmed)") }
        // Reloads from disk.
        Store.flushSaves()
        store.save(); Store.flushSaves()
        let reloaded = Store(folder: tmp)
        iv["reloaded"] = reloaded.ignoredVoices.count
        if reloaded.ignoredVoices.count != 1 { f.append("0.9.2 bg: ignored voices not saved to disk") }
        if let vid { store.unignoreVoice(vid, remakeNotes: false) }
        let still = store.meetings.flatMap(\.clusters).filter { $0.background == .ignoredVoice }.count
        iv["after_unignore_folded"] = still
        if !store.ignoredVoices.isEmpty || still != 0 { f.append("0.9.2 bg: Un-ignore left \(still) speakers folded") }
        r["ignore_voice"] = iv

        // only people I named
        var on = sampleMeeting(title: "Nobody named")
        on.clusters = on.clusters.map { var c = $0; c.background = nil; c.personID = nil; return c }
        let noneNamed = BackgroundSpeakers.keys(on, onlyNamed: true)
        var named = on
        named.clusters[0].personID = UUID()
        let someNamed = BackgroundSpeakers.keys(named, onlyNamed: true)
        var mic = on
        mic.microphoneSpeakerNames = ["S1": "Coach", "S2": "Sam"]
        let micKeys = BackgroundSpeakers.keys(mic, onlyNamed: true)
        r["only_named"] = ["none_named": noneNamed.sorted(), "s1_named": someNamed.sorted(), "mics": micKeys.sorted(),
                           "default_off": UserDefaults.standard.object(forKey: BackgroundSpeakers.onlyNamedKey) as? Bool ?? false] as [String: Any]
        if !noneNamed.isEmpty { f.append("0.9.2 bg: Only people I named folded a meeting where nobody has a name") }
        if someNamed != ["S2", "S3"] { f.append("0.9.2 bg: Only people I named folded \(someNamed.sorted())") }
        if micKeys != ["S3"] { f.append("0.9.2 bg: named microphones not treated as named (\(micKeys.sorted()))") }

        // announcer guess (preview)
        let plain = sampleMeeting()
        let turns = BackgroundSpeakers.guess(plain)
        var wide: [Float] = []
        var rng = SeededRandom(seed: 92)
        for i in 0..<(16_000 * 4) {
            let noise = Float(rng.next() * 2 - 1) * 0.3
            let phase = 2 * Float.pi * 140 * Float(i) / 16_000
            wide.append(noise + 0.3 * sin(phase))
        }
        let thin = Biquad.run(Biquad.run(Biquad.run(Biquad.run(wide, .highpass(400)), .highpass(400)), .lowpass(3_000)), .lowpass(3_000))
        let rw = BackgroundSpeakers.outOfBandRatio(wide, spans: [0..<4]) ?? -1
        let rt = BackgroundSpeakers.outOfBandRatio(thin, spans: [0..<4]) ?? -1
        let withBand = BackgroundSpeakers.guess(plain, band: ["S1": rw, "S2": rw, "S3": rt])
        var talky = plain                     // S3 answered right away → no guess from turns alone
        talky.utterances[4].start = 34.5
        talky.utterances[7].start = 74.5
        let answered = BackgroundSpeakers.guess(talky)
        r["announcer"] = ["guessed": turns.keys.sorted(), "s3_reasons": turns["S3"]?.reasons ?? [],
                          "band_wide": (rw * 10_000).rounded() / 10_000, "band_thin": (rt * 10_000).rounded() / 10_000,
                          "with_band_reasons": withBand["S3"]?.reasons ?? [], "answered_guess": answered.keys.sorted(),
                          "note": "synthetic noise + 140 Hz tone; thin = 400-3000 Hz band"] as [String: Any]
        if turns.keys.sorted() != ["S3"] { f.append("0.9.2 bg: announcer guess flagged \(turns.keys.sorted()), want [S3]") }
        if !(rt < BackgroundSpeakers.thinBandRatio && rw > BackgroundSpeakers.thinBandRatio) {
            f.append(String(format: "0.9.2 bg: band ratio wide %.4f / thin %.4f vs limit %.3f", rw, rt, BackgroundSpeakers.thinBandRatio))
        }
        if withBand["S3"]?.reasons.contains("sounds like a loudspeaker") != true || withBand["S1"] != nil { f.append("0.9.2 bg: thin-sound sign wrong") }
        if answered["S3"] != nil { f.append("0.9.2 bg: a speaker others answer was guessed as an announcer") }
        store.meetings.append(plain)
        store.applyBackgroundRules(to: plain.id, samples: nil)
        if let c = store.meetings.last?.clusters.first(where: { $0.key == "S3" }) {
            if c.announcerGuess == nil { f.append("0.9.2 bg: announcer guess not stored on the speaker") }
            if c.background != nil || store.isBackground(meetingID: plain.id, key: "S3") { f.append("0.9.2 bg: the announcer guess folded a speaker by itself") }
        }

        // codable
        do {
            let enc = JSONEncoder(), dec = JSONDecoder()
            enc.dateEncodingStrategy = .iso8601; dec.dateDecodingStrategy = .iso8601
            var mm = sampleMeeting(); mm.clusters[2].background = .notImportant; mm.clusters[2].announcerGuess = AnnouncerGuess(reasons: ["x"])
            let back = try dec.decode(Meeting.self, from: enc.encode(mm))
            if back.clusters[2].background != .notImportant || back.clusters[2].announcerGuess?.reasons != ["x"] { f.append("0.9.2 bg: new fields lost in a save") }
            var obj = try JSONSerialization.jsonObject(with: enc.encode(sampleMeeting())) as! [String: Any]
            obj["clusters"] = (obj["clusters"] as! [[String: Any]]).map { c in
                c.filter { !["background", "ignoredVoiceID", "keepInForeground", "announcerGuess"].contains($0.key) }
            }
            _ = try dec.decode(Meeting.self, from: JSONSerialization.data(withJSONObject: obj))
            r["codable"] = "ok"
        } catch {
            f.append("0.9.2 bg: Codable: \(error)")
        }
        for x in f { SelfTest.log(x) }
        return (r, f)
    }
}
