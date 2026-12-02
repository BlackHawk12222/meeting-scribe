// SelfTest081.swift
// `Scribe --selftest --suite targeted`: the 0.8.1 fixes.
//   version      – scribe.log gets "Scribe <version> (build <n>)" (launch, dictation start, meeting start)
//   call_voices  – a call voice split in two is merged back (CallSplit.mergeSameVoice); the software
//                  call fixture (2 LibriSpeech voices) must come out as 2 call voices, each one voice
//   words_first  – Auto / On / Off, the recording-noise rule (RoomNoise) on the real clips
//   pull_back    – pulling down at the top of a meeting goes back, from scroll events (wheel + trackpad)
//   tombstones   – a deleted word / correction stays deleted after a sync, and can be added back
//   clip_caps    – saved correction clips: per-clip limit, total limit, oldest removed first
// GitHub runner = virtual Mac, no Neural Engine. The call fixture is a software mix, not a real call.

import AppKit
import Foundation
import FluidAudio
import SwiftUI

enum SelfTest081 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        var fail: [String] = []
        let v = versionCheck(); out["version"] = v.0; fail += v.1
        let c = callMergeRules(); out["call_merge_rules"] = c.0; fail += c.1
        if let meeting = SelfTest.argValue("--meeting-wav"), let libri = SelfTest.argValue("--libri-dir") {
            let a = await callVoicesAcoustic(meetingWav: meeting, libriDir: libri)
            out["call_voices_acoustic"] = a.0; fail += a.1
        } else {
            out["call_voices_acoustic"] = "skipped (needs --meeting-wav and --libri-dir)"
        }
        let w = wordsFirstAuto(); out["words_first_auto"] = w.0; fail += w.1
        let p = await MainActor.run { pullRules() }; out["pull_rules"] = p.0; fail += p.1
        let pl = await pullLive(); out["pull_live"] = pl.0; fail += pl.1
        let t = await MainActor.run { tombstoneCheck() }; out["tombstones"] = t.0; fail += t.1
        let k = clipCaps(); out["clip_caps"] = k.0; fail += k.1
        for f in fail { log("0.8.1 FAIL: \(f)") }
        return (out, fail)
    }

    // MARK: 1. version line

    static func versionCheck() -> ([String: Any], [String]) {
        let plist = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let tag = AppLog.versionTag
        AppLog.logVersion("selftest")
        let tail = (try? String(contentsOf: AppLog.url, encoding: .utf8))?.split(separator: "\n").suffix(5).joined(separator: "\n") ?? ""
        var f: [String] = []
        if plist.isEmpty || !tag.contains(plist) || tag.contains("?") { f.append("version: tag '\(tag)' lacks the app version") }
        if !tail.contains("selftest: \(tag)") { f.append("version: the version line didn't reach scribe.log") }
        return (["tag": tag, "plist_version": plist, "logged": tail.contains(tag)], f)
    }

    // MARK: 2. call voices

    static func callMergeRules() -> ([String: Any], [String]) {
        func n(_ v: [Float]) -> [Float] { VoiceMath.normalize(v) }
        let a = SpeakerCluster(key: "S1", talkSeconds: 30, centroid: n([1, 0, 0]), spanEmbeddings: [n([1, 0, 0])])
        let a2 = SpeakerCluster(key: "S2", talkSeconds: 10, centroid: n([0.9, 0.15, 0]), spanEmbeddings: [n([0.9, 0.15, 0])])
        let b = SpeakerCluster(key: "S3", talkSeconds: 20, centroid: n([0, 1, 0]), spanEmbeddings: [n([0, 1, 0])])
        let tiny = SpeakerCluster(key: "S4", talkSeconds: 1, centroid: n([0.1, 0.2, 1]), spanEmbeddings: [n([0.1, 0.2, 1])])
        let segs: [CallSplit.Seg] = [(0, 5, "S1"), (5, 8, "S2"), (8, 12, "S3"), (12, 13, "S4")]
        let m = CallSplit.mergeSameVoice(segments: segs, clusters: [a, a2, b, tiny])
        let keep = CallSplit.mergeSameVoice(segments: [(0, 5, "S1"), (5, 9, "S3")], clusters: [a, b])
        let r: [String: Bool] = [
            "split_voice_merged": m.merges["S2"] == "S1",
            "different_voices_kept": m.clusters.contains { $0.key == "S3" } && keep.clusters.count == 2 && keep.merges.isEmpty,
            "tiny_voice_folded": m.merges["S4"] != nil && m.clusters.count == 2,
            "segments_rekeyed": Set(m.segments.map(\.label)) == Set(m.clusters.map(\.key)),
            "talk_time_kept": abs(m.clusters.reduce(0) { $0 + $1.talkSeconds } - 61) < 1e-9,
            "single_voice_untouched": CallSplit.mergeSameVoice(segments: [(0, 1, "S1")], clusters: [tiny]).clusters.count == 1,
            "mixed_voice_turns_reassigned": {
                // S9 mixed two people: its first turn sounds like S1, its second like S3.
                let orig: [CallSplit.Seg] = [(0, 2, "S1"), (2, 4, "S9"), (4, 6, "S9"), (6, 8, "S3")]
                let merged: [CallSplit.Seg] = [(0, 2, "S1"), (2, 4, "S1"), (4, 6, "S1"), (6, 8, "S3")]
                let r = CallSplit.reassign(original: orig, merged: merged, merges: ["S9": "S1"],
                                           embeddings: [1: n([1, 0.1, 0]), 2: n([0.1, 1, 0])],
                                           centroids: ["S1": n([1, 0, 0]), "S3": n([0, 1, 0])])
                return r.map(\.label) == ["S1", "S1", "S3", "S3"]
            }(),
        ]
        return (r, r.filter { !$0.value }.keys.sorted().map { "Call voices: \($0)" })
    }

    /// The same software call fixture as SelfTest080.roomCallAcoustic (AMI room 0–90 s + 4
    /// LibriSpeech clips from 2 voices on the call track), scored per voice.
    static func callVoicesAcoustic(meetingWav: String, libriDir: String) async -> ([String: Any], [String]) {
        do {
            let sr = 16_000
            let room = Array(try SpeechEngine.loadSamples(URL(fileURLWithPath: meetingWav)).prefix(90 * sr))
            guard room.count == 90 * sr else { return (["skipped": "meeting clip shorter than 90 s"], []) }
            let dir = URL(fileURLWithPath: libriDir, isDirectory: true)
            let clips = [("ls_1580-141083-0004.wav", 8.0, "1580"), ("ls_1188-133604-0042.wav", 32.0, "1188"),
                         ("ls_1580-141083-0003.wav", 55.0, "1580"), ("ls_1188-133604-0007.wav", 72.0, "1188")]
            func rms(_ a: ArraySlice<Float>) -> Float { (a.reduce(0) { $0 + $1 * $1 } / Float(max(a.count, 1))).squareRoot() }
            let roomRMS = rms(room[...])
            var call = [Float](repeating: 0, count: room.count)
            var truth: [(Double, Double, String)] = []
            for (name, at, voice) in clips {
                let c = try SpeechEngine.loadSamples(dir.appendingPathComponent(name))
                let g = rms(c[...]) > 0 ? roomRMS / rms(c[...]) : 0
                let a = Int(at * Double(sr)), n = min(c.count, call.count - a)
                guard n > 0 else { continue }
                for i in 0..<n { call[a + i] += c[i] * g }
                truth.append((at, at + Double(n) / Double(sr), voice))
            }
            var mix = room
            for i in 0..<mix.count { mix[i] += call[i] }
            let peak = mix.reduce(Float(0)) { max($0, abs($1)) }
            if peak > 0.95 { let k = 0.95 / peak; for i in 0..<mix.count { mix[i] *= k; call[i] *= k } }

            // Raw call diarization (what 0.8.0 kept) vs merged (0.8.1).
            let raw = try await SpeechEngine.shared.diarize(samples: call, setting: .auto)
            let merged = await SpeechEngine.shared.mergeCallVoices(raw, samples: call)
            func voiceShare(_ d: SpeechEngine.Diarized) -> [String: [String: Double]] {
                var out: [String: [String: Double]] = [:]
                for c in d.clusters {
                    var by: [String: Double] = [:]
                    for s in d.segments where s.speakerId == c.key {
                        for t in truth {
                            let o = min(Double(s.endTimeSeconds), t.1) - max(Double(s.startTimeSeconds), t.0)
                            if o > 0 { by[t.2, default: 0] += o }
                        }
                    }
                    out[c.key] = by.mapValues { ($0 * 10).rounded() / 10 }
                }
                return out
            }
            var cos: [String: Double] = [:]
            for i in 0..<raw.clusters.count {
                for j in (i + 1)..<raw.clusters.count where !raw.clusters[i].centroid.isEmpty && !raw.clusters[j].centroid.isEmpty {
                    cos["\(raw.clusters[i].key)-\(raw.clusters[j].key)"] =
                        (Double(VoiceMath.cosine(raw.clusters[i].centroid, raw.clusters[j].centroid)) * 1000).rounded() / 1000
                }
            }
            let split = try await SpeechEngine.shared.diarizeRoomAndCall(samples: mix, call: call, setting: .auto)
            let callVoices = split.clusters.filter { $0.isCall == true }
            let share = voiceShare(merged)
            // Purity: each kept call voice is mostly one real voice.
            let purity = share.values.map { by -> Double in
                let tot = by.values.reduce(0, +)
                return tot > 0 ? (by.values.max() ?? 0) / tot : 1
            }
            let r: [String: Any] = [
                "data": "software mix: AMI ES2004a 0-90 s (room) + 4 LibriSpeech clips, 2 voices (call), equal RMS",
                "raw_call_voices": raw.clusters.count,
                "raw_talk_seconds": Dictionary(uniqueKeysWithValues: raw.clusters.map { ($0.key, ($0.talkSeconds * 10).rounded() / 10) }),
                "raw_voice_seconds_by_true_voice": voiceShare(raw),
                "raw_pairwise_cosine": cos,
                "merged_call_voices": merged.clusters.count,
                "merged_voice_seconds_by_true_voice": share,
                "merged_min_purity": purity.min() ?? 0,
                "room_and_call_call_voices": callVoices.count,
                "room_and_call_room_voices": split.clusters.count - callVoices.count,
                "merge_threshold": Double(CallSplit.sameVoiceCosine), "min_voice_seconds": CallSplit.minVoiceSeconds,
            ]
            var f: [String] = []
            if callVoices.count != 2 { f.append("Call voices: \(callVoices.count) call voices for 2 real voices (raw \(raw.clusters.count))") }
            if (purity.min() ?? 0) < 0.8 { f.append("Call voices: a merged call voice mixes two real voices (purity \(purity.min() ?? 0))") }
            return (r, f)
        } catch {
            return (["error": "\(error)"], ["Call voices: \(error.localizedDescription)"])
        }
    }

    // MARK: 3. words first on Auto

    static func wordsFirstAuto() -> ([String: Any], [String]) {
        var r: [String: Any] = [:]
        var f: [String] = []
        let suite = "scribe.selftest081.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let fresh = WordsFirst.mode(d)
        d.set(true, forKey: WordsFirst.enabledKey)
        let migratedOn = WordsFirst.mode(d)
        d.set(false, forKey: WordsFirst.enabledKey)
        let migratedOff = WordsFirst.mode(d)
        d.set(WordsFirst.Mode.off.rawValue, forKey: WordsFirst.modeKey)
        let chosen = WordsFirst.mode(d)
        // Synthetic: 0.1 s frames. Quiet room (-70 dBFS) with speech (-25) → spread 45 dB.
        func tone(_ db: Float, seconds: Double) -> [Float] {
            let a = powf(10, db / 20) * 1.4142
            return (0..<Int(seconds * 16_000)).map { a * sinf(Float($0) * 0.2) }
        }
        var quiet: [Float] = [], loud: [Float] = []
        for i in 0..<60 { quiet += tone(i % 3 == 0 ? -25 : -70, seconds: 0.5); loud += tone(i % 3 == 0 ? -25 : -38, seconds: 0.5) }
        let q = RoomNoise.estimate(quiet), l = RoomNoise.estimate(loud)
        let rules: [String: Bool] = [
            "default_is_auto": fresh == .auto,
            "old_on_stays_on": migratedOn == .on,
            "old_off_becomes_auto": migratedOff == .auto,
            "choice_kept": chosen == .off,
            "on_always": WordsFirst.decide(mode: .on, noise: q).on,
            "off_never": !WordsFirst.decide(mode: .off, noise: l).on,
            "auto_quiet_off": q.map { !WordsFirst.decide(mode: .auto, noise: $0).on } ?? false,
            "auto_loud_on": l.map { WordsFirst.decide(mode: .auto, noise: $0).on } ?? false,
            "auto_unknown_off": !WordsFirst.decide(mode: .auto, noise: nil).on,
            "too_short_unknown": RoomNoise.estimate([Float](repeating: 0.1, count: 16_000)) == nil,
            "silence_unknown": RoomNoise.estimate([Float](repeating: 0, count: 160_000)) == nil,
        ]
        r["rules"] = rules
        f += rules.filter { !$0.value }.keys.sorted().map { "Words first auto: \($0)" }
        // The real clips the noisy suite scores (BENCHMARKS §I/§L): clean AMI must stay off, the
        // recorded loud rooms must turn it on.
        var real: [String: Any] = [:]
        func row(_ name: String, _ s: [Float], wantLoud: Bool) {
            guard let n = RoomNoise.estimate(s) else { real[name] = "no estimate"; f.append("Words first auto: no estimate for \(name)"); return }
            real[name] = ["floor_db": Double(n.floorDB), "speech_db": Double(n.speechDB), "spread_db": Double(n.spreadDB), "loud": n.isLoud]
            if n.isLoud != wantLoud { f.append("Words first auto: \(name) measured \(n.isLoud ? "loud" : "not loud") (spread \(n.spreadDB) dB)") }
        }
        if let m = SelfTest.argValue("--meeting-wav"), let s = try? SpeechEngine.loadSamples(URL(fileURLWithPath: m)) {
            row("ES2004a_clean_300s", Array(s.prefix(300 * 16_000)), wantLoud: false)
        }
        if let dir = RealNoiseBench.fixtureDirectory() {
            for meeting in RealNoiseBench.meetings {
                if let c = try? RealNoiseBench.load(meeting, from: dir) { row(meeting, c.samples, wantLoud: true) }
            }
        }
        r["real_clips"] = real
        r["loud_below_spread_db"] = Double(RoomNoise.loudSpreadDB)
        return (r, f)
    }

    // MARK: 4. pull down to go back

    @MainActor static func pullRules() -> ([String: Any], [String]) {
        var t = MeetingsNav.PullTracker()
        // Trackpad at the top: 4 × 15 pt in one gesture → back on the 4th.
        var hits: [Bool] = []
        for i in 0..<4 { hits.append(t.feed(deltaY: 15, precise: true, atTop: true, began: i == 0, momentum: false, time: 1 + Double(i) * 0.02)) }
        var small = MeetingsNav.PullTracker()
        let smallHit = small.feed(deltaY: 20, precise: true, atTop: true, began: true, momentum: false, time: 1)
        var wheel = MeetingsNav.PullTracker()
        var wheelHits: [Bool] = []
        for i in 0..<4 { wheelHits.append(wheel.feed(deltaY: 1, precise: false, atTop: true, began: false, momentum: false, time: 1 + Double(i) * 0.08)) }
        var flick = MeetingsNav.PullTracker()
        var flickHit = false
        for i in 0..<10 { flickHit = flickHit || flick.feed(deltaY: 30, precise: true, atTop: true, began: false, momentum: true, time: 1 + Double(i) * 0.01) }
        // Scrolled up from the middle of the page to the top in one gesture: doesn't count.
        var fromBelow = MeetingsNav.PullTracker()
        var belowHit = fromBelow.feed(deltaY: 30, precise: true, atTop: false, began: true, momentum: false, time: 1)
        for i in 1..<6 { belowHit = belowHit || fromBelow.feed(deltaY: 30, precise: true, atTop: true, began: false, momentum: false, time: 1 + Double(i) * 0.02) }
        // A slow pull with long pauses doesn't add up.
        var slow = MeetingsNav.PullTracker()
        var slowHit = false
        for i in 0..<6 { slowHit = slowHit || slow.feed(deltaY: 15, precise: true, atTop: true, began: false, momentum: false, time: 1 + Double(i) * 0.6) }
        // Scrolling down in between resets.
        var back = MeetingsNav.PullTracker()
        _ = back.feed(deltaY: 40, precise: true, atTop: true, began: true, momentum: false, time: 1)
        _ = back.feed(deltaY: -5, precise: true, atTop: true, began: false, momentum: false, time: 1.02)
        let backHit = back.feed(deltaY: 20, precise: true, atTop: true, began: false, momentum: false, time: 1.04)
        let r: [String: Bool] = [
            "trackpad_pull_returns": hits == [false, false, false, true],
            "small_pull_stays": !smallHit,
            "wheel_four_notches_return": wheelHits == [false, false, false, true],
            "momentum_never": !flickHit,
            "gesture_from_below_top_never": !belowHit,
            "pauses_reset": !slowHit,
            "scroll_down_resets": !backHit,
        ]
        return (r, r.filter { !$0.value }.keys.sorted().map { "Pull back: \($0)" })
    }

    /// A real meeting page (MeetingsPage → MeetingDetailView) and real NSEvent scroll events
    /// (made from CGEvents) through the probe's scroll handler.
    @MainActor static func pullLive() async -> ([String: Any], [String]) {
        var r: [String: Any] = [:]
        var f: [String] = []
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = cal.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 15))!
        let (meetings, people) = SelfTest0732.sampleMeetings(now: now, cal: cal)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("st081-pull-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = Store(folder: tmp)
        store.engineReady = true
        store.people = people
        store.meetings = meetings
        let box = SelfTest0732.NavBox()
        let view = SelfTest0732.Harness(box: box).environmentObject(store).environmentObject(AppModel.shared)
            .frame(width: 1000, height: 700)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: view)
        w.orderFrontRegardless()
        defer { w.close() }
        func settle(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        func event(_ dy: Int32, precise: Bool, phase: Int64 = 0) -> NSEvent? {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                                   wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return nil }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            if phase != 0 { cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
            return NSEvent(cgEvent: cg)
        }
        await settle(0.6)
        for (i, (name, precise, dy)) in [("trackpad", true, Int32(16)), ("wheel", false, Int32(1))].enumerated() {
            let id = meetings[i].id
            box.selected = id
            await settle(1.0)
            guard let probe = MeetingBackProbeView.attached.first(where: { $0.window === w }) else {
                f.append("Pull back (\(name)): the meeting didn't open"); continue
            }
            var row: [String: Any] = ["at_top": probe.atTop, "scroll_view_found": probe.scrollView != nil]
            if let e = event(precise ? 8 : 0, precise: precise, phase: precise ? 1 : 0) { _ = probe.handleScroll(e, anywhere: true) }
            if box.selected != id { f.append("Pull back (\(name)): a tiny pull went back") }
            var events = 0
            var delta: Double = 0
            var precisions: [Bool] = []
            while box.selected != nil, events < 8, let e = event(dy, precise: precise) {
                delta = Double(e.scrollingDeltaY)
                precisions.append(e.hasPreciseScrollingDeltas)
                events += 1
                _ = probe.handleScroll(e, anywhere: true)
                await settle(0.03)
            }
            await settle(0.3)
            let back = box.selected == nil
            row["events_to_return"] = events
            row["event_delta_y"] = delta
            row["event_precise"] = precisions.first ?? false
            row["returned"] = back
            r[name] = row
            if !back { f.append("Pull back (\(name)): \(events) scroll events at the top didn't go back") }
            box.selected = nil
            await settle(0.4)
        }
        r["note"] = "synthetic NSEvents made from CGEvents, fed to the probe's handler (window/pointer checks skipped); no physical trackpad or mouse"
        return (r, f)
    }

    // MARK: 5. tombstones

    @MainActor static func tombstoneCheck() -> ([String: Any], [String]) {
        let s1 = "scribe.st081.macA.\(UUID().uuidString)", s2 = "scribe.st081.macB.\(UUID().uuidString)"
        let a = UserDefaults(suiteName: s1)!, b = UserDefaults(suiteName: s2)!
        defer { a.removePersistentDomain(forName: s1); b.removePersistentDomain(forName: s2) }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("st081-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = Store(folder: tmp)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func sync(_ mac: UserDefaults, cloud: inout [SyncKind: Data], at t: Date) {
            SyncTombstones.recordLocalChanges(defaults: mac, now: t)
            for k in SyncTombstones.kinds { if let d = cloud[k] { SyncPayload.apply(k, data: d, remoteWins: false, store: store, defaults: mac) } }
            for k in SyncTombstones.kinds { cloud[k] = SyncPayload.plaintext(k, store: store, defaults: mac) }
            SyncTombstones.snapshot(defaults: mac)
        }
        func vocab(_ d: UserDefaults) -> [String] { d.stringArray(forKey: Vocabulary.key) ?? [] }
        func dict(_ d: UserDefaults) -> [String] { (d.array(forKey: DictionaryReplacements.key) as? [[String]] ?? []).compactMap(\.first) }
        var cloud: [SyncKind: Data] = [:]
        for d in [a, b] {
            d.set(["Robin Vale", "Ada Fenwick"], forKey: Vocabulary.key)
            d.set([["robin veil", "Robin Vale"], ["ada fen wick", "Ada Fenwick"]], forKey: DictionaryReplacements.key)
        }
        sync(a, cloud: &cloud, at: t0)
        sync(b, cloud: &cloud, at: t0.addingTimeInterval(10))
        // Mac A deletes a word and a correction, then syncs; Mac B (still has both) syncs.
        a.set(["Ada Fenwick"], forKey: Vocabulary.key)
        a.set([["ada fen wick", "Ada Fenwick"]], forKey: DictionaryReplacements.key)
        sync(a, cloud: &cloud, at: t0.addingTimeInterval(100))
        let aAfter = (vocab(a), dict(a))
        sync(b, cloud: &cloud, at: t0.addingTimeInterval(110))
        let bAfter = (vocab(b), dict(b))
        // Old behavior check: a 0.8.0-style payload (no tombstones) with the word still in it.
        var legacy = [String: Any]()
        legacy[Vocabulary.key] = ["Robin Vale", "Ada Fenwick"]
        let legacyData = try! PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        SyncPayload.apply(.vocabulary, data: legacyData, remoteWins: false, store: store, defaults: a)
        let aAfterLegacy = vocab(a)
        sync(a, cloud: &cloud, at: t0.addingTimeInterval(150))
        // Later, Mac B adds the word back; it must come back on Mac A too.
        b.set(vocab(b) + ["Robin Vale"], forKey: Vocabulary.key)
        sync(b, cloud: &cloud, at: t0.addingTimeInterval(200))
        sync(a, cloud: &cloud, at: t0.addingTimeInterval(210))
        let revived = vocab(a)
        let r: [String: Bool] = [
            "deleted_word_gone_on_this_mac": !aAfter.0.contains("Robin Vale") && aAfter.0.contains("Ada Fenwick"),
            "deleted_correction_gone_on_this_mac": !aAfter.1.contains("robin veil") && aAfter.1.contains("ada fen wick"),
            "deleted_word_gone_on_other_mac": !bAfter.0.contains("Robin Vale") && bAfter.0.contains("Ada Fenwick"),
            "deleted_correction_gone_on_other_mac": !bAfter.1.contains("robin veil"),
            "old_payload_cannot_bring_it_back": !aAfterLegacy.contains("Robin Vale"),
            "added_back_later_returns": revived.contains("Robin Vale"),
            "tombstone_in_payload": (try? PropertyListSerialization.propertyList(from: cloud[.vocabulary] ?? Data(), format: nil) as? [String: Any])?[SyncTombstones.payloadKey] != nil,
        ]
        let out: [String: Any] = ["checks": r, "mac_a_vocab": aAfter.0, "mac_b_vocab": bAfter.0, "after_readd": revived]
        return (out, r.filter { !$0.value }.keys.sorted().map { "Sync tombstones: \($0)" })
    }

    // MARK: 6. correction clip caps

    static func clipCaps() -> ([String: Any], [String]) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("st081-caps-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        // 5 pairs of 100 KB WAV + small JSON, oldest first.
        var stems: [String] = []
        for i in 0..<5 {
            let stem = "clip\(i)"
            stems.append(stem)
            let wav = dir.appendingPathComponent("\(stem).wav"), js = dir.appendingPathComponent("\(stem).json")
            try? Data(count: 100_000).write(to: wav)
            try? Data("{}".utf8).write(to: js)
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 60)
            for u in [wav, js] { try? fm.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: u.path) }
        }
        let removed = CorrectionStore.enforceCap(dir, maxBytes: 250_000)
        let left = Set(((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).map { ($0 as NSString).deletingPathExtension })
        let wasOn = UserDefaults.standard.object(forKey: CorrectionStore.key)
        CorrectionStore.enabled = true
        defer { if let wasOn { UserDefaults.standard.set(wasOn, forKey: CorrectionStore.key) } else { UserDefaults.standard.removeObject(forKey: CorrectionStore.key) } }
        let base = dir.appendingPathComponent("base", isDirectory: true)
        let longSaved = CorrectionStore.saveClip(base, samples: [Float](repeating: 0.01, count: 31 * 16_000), source: "meeting", original: "a", corrected: "b")
        let shortSaved = CorrectionStore.saveClip(base, samples: [Float](repeating: 0.01, count: 2 * 16_000), source: "meeting", original: "a", corrected: "b")
        let id = UUID()
        CorrectionStore.keepPending(base, id: id, samples: [Float](repeating: 0.01, count: 40 * 16_000))
        let longPending = fm.fileExists(atPath: CorrectionStore.pending(base).appendingPathComponent("\(id.uuidString).wav").path)
        let r: [String: Bool] = [
            "oldest_removed_first": left == Set(["clip3", "clip4"]) && removed == 3,
            "wav_and_json_together": ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("clip") }.count == 4,
            "clip_over_limit_not_saved": !longSaved,
            "normal_clip_saved": shortSaved,
            "long_pending_not_kept": !longPending,
            "limits_sane": CorrectionStore.maxClipSeconds == 30 && CorrectionStore.maxSavedBytes == 200_000_000 && CorrectionStore.maxPendingBytes == 100_000_000,
        ]
        let out: [String: Any] = ["checks": r, "max_clip_seconds": CorrectionStore.maxClipSeconds,
                                  "max_saved_mb": CorrectionStore.maxSavedBytes / 1_000_000, "max_pending_mb": CorrectionStore.maxPendingBytes / 1_000_000]
        return (out, r.filter { !$0.value }.keys.sorted().map { "Clip caps: \($0)" })
    }
}
