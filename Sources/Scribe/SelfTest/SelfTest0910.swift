// SelfTest0910.swift
// 0.9.1.0 Scribe Pro (preview, Stripe TEST MODE) checks: the Free/Pro gates (ProPlan.swift).
//   limits        – dictation 10,000 words/week (block only the NEXT dictation), 3 meetings/week
//                   (last week's don't count), Pro unlimited.
//   no_data_loss  – a real Store in a temp folder: the dictation that crosses the limit is kept in
//                   full (history + ledger); meetings older than 30 days are hidden on Free but still
//                   in the store and still on disk after a reload; Pro shows all of them again;
//                   smart notes are still stored on Free.
//   grace         – a cached Pro plan works offline for 7 days after the last server check and up
//                   to 7 days past its paid period; then Free.
//   override      – the hidden proOverride switch ("pro" / "free") beats the cache.
//   server        – the entitlements row JSON (pro / none / garbage) and the scribe://checkout links.
// Invented sample data only. No network, no Stripe.

import Foundation

enum SelfTest0910 {
    static func log(_ s: String) { SelfTest.log(s) }

    @MainActor static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = ["measured_on": "runner"]
        var fail: [String] = []
        let a = limits(); out["limits"] = a.0; fail += a.1
        let b = noDataLoss(); out["no_data_loss"] = b.0; fail += b.1
        let c = grace(); out["grace"] = c.0; fail += c.1
        let d = overrideCheck(); out["override"] = d.0; fail += d.1
        let e = server(); out["server"] = e.0; fail += e.1
        for f in fail { log("0.9.1.0 FAIL: \(f)") }
        log(fail.isEmpty ? "0.9.1.0 Pro gating checks: ALL PASS" : "0.9.1.0 Pro gating checks: \(fail.count) failed")
        return (out, fail)
    }

    // A fixed Wednesday noon, Gregorian, so "this week" is well defined.
    static let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; c.firstWeekday = 1; return c }()
    static let now: Date = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 12))!

    static func meeting(_ title: String, daysAgo: Double, status: MeetingStatus = .done) -> Meeting {
        var m = Meeting(title: title, date: now.addingTimeInterval(-daysAgo * 86_400), duration: 600, audioFileName: "none.wav")
        m.status = status
        return m
    }

    static func words(_ n: Int) -> String { Array(repeating: "word", count: n).joined(separator: " ") }

    // MARK: Limits

    static func limits() -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        func check(_ name: String, _ ok: Bool) { r[name] = ok; if !ok { f.append("Limits: \(name)") } }
        check("9999_words_not_blocked", !PlanGate.dictationBlocked(wordsThisWeek: 9_999, pro: false))
        check("10000_words_blocked_on_free", PlanGate.dictationBlocked(wordsThisWeek: 10_000, pro: false))
        check("pro_never_blocked", !PlanGate.dictationBlocked(wordsThisWeek: 1_000_000, pro: true))
        check("crossing_detected", PlanGate.crossedLimit(before: 9_990, after: 10_010, pro: false))
        check("already_over_not_crossing", !PlanGate.crossedLimit(before: 10_010, after: 10_050, pro: false))
        check("pro_never_crosses", !PlanGate.crossedLimit(before: 9_990, after: 10_010, pro: true))
        check("words_left", PlanGate.wordsLeft(wordsThisWeek: 2_500, pro: false) == 7_500 && PlanGate.wordsLeft(wordsThisWeek: 1, pro: true) == nil)
        // Week: Sun Nov 29 – Sat Dec 5 (firstWeekday 1). Two this week, one 4 days ago (Sat, last week).
        let ms = [meeting("A", daysAgo: 0.1), meeting("B", daysAgo: 2), meeting("C", daysAgo: 4)]
        let n = PlanGate.meetingsThisWeek(ms, now: now, calendar: cal)
        r["meetings_this_week"] = n
        check("last_week_not_counted", n == 2)
        check("third_meeting_allowed", PlanGate.canStartMeeting(pro: false, meetings: ms, now: now, calendar: cal))
        let full = ms + [meeting("D", daysAgo: 1)]
        check("fourth_meeting_refused_on_free", !PlanGate.canStartMeeting(pro: false, meetings: full, now: now, calendar: cal))
        check("pro_unlimited_meetings", PlanGate.canStartMeeting(pro: true, meetings: full + full, now: now, calendar: cal))
        return (r, f)
    }

    // MARK: No data loss

    @MainActor static func noDataLoss() -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ScribeProTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(folder: dir)
        // Dictation: 9,900 words this week, then one of 300 words crosses the limit.
        let today = Date()
        store.addDictation(DictationEntry(date: today, text: words(9_900), raw: words(9_900), method: .none,
                                          audioSeconds: 60, latencySeconds: 0.3, appName: "Notes"))
        let before = store.dictationStats.wordsThisWeek
        let crossing = DictationEntry(date: today, text: words(300), raw: words(300), method: .none,
                                      audioSeconds: 10, latencySeconds: 0.3, appName: "Notes")
        store.addDictation(crossing)
        let after = store.dictationStats.wordsThisWeek
        r["words_before"] = before; r["words_after"] = after
        if !PlanGate.crossedLimit(before: before, after: after, pro: false) { f.append("No data loss: crossing dictation not detected (\(before) → \(after))") }
        if store.dictations.first?.id != crossing.id || store.dictations.first?.wordCount != 300 {
            f.append("No data loss: the crossing dictation isn't kept in full")
        }
        if !PlanGate.dictationBlocked(wordsThisWeek: after, pro: false) { f.append("No data loss: next dictation not blocked after the limit") }
        if PlanGate.dictationBlocked(wordsThisWeek: after, pro: true) { f.append("No data loss: Pro blocked") }

        // Meetings: 10, 40 and 400 days old + an old one still processing.
        var notes = MeetingNotes(summary: "Sample", keyPoints: [], actionItems: [ActionItem(task: "Send the draft", owner: "Sam")],
                                 method: .none, createdAt: now, seconds: 0.1)
        notes.decisions = ["Ship on Friday"]
        var recent = meeting("Recent", daysAgo: 10); recent.notes = notes
        let old = meeting("Old", daysAgo: 40)
        let ancient = meeting("Ancient", daysAgo: 400)
        let busy = meeting("Old but processing", daysAgo: 45, status: .processing)
        store.meetings = [recent, old, ancient, busy]
        store.save()
        let freeVisible = PlanGate.visible(store.meetings, pro: false, now: now)
        r["free_visible"] = freeVisible.map(\.title)
        r["free_hidden"] = PlanGate.hiddenCount(store.meetings, pro: false, now: now)
        if Set(freeVisible.map(\.title)) != ["Recent", "Old but processing"] { f.append("History: Free shows \(freeVisible.map(\.title))") }
        if PlanGate.hiddenCount(store.meetings, pro: false, now: now) != 2 { f.append("History: hidden count wrong") }
        if store.meetings.count != 4 { f.append("History: hiding removed meetings from the store") }
        Store.flushSaves()
        let reloaded = Store(folder: dir)
        r["reloaded_meetings"] = reloaded.meetings.count
        if reloaded.meetings.count != 4 { f.append("History: \(reloaded.meetings.count) meetings on disk after reload, wanted 4") }
        if PlanGate.visible(reloaded.meetings, pro: true, now: now).count != 4 { f.append("History: Pro doesn't show every meeting") }
        let kept = reloaded.meetings.first { $0.title == "Recent" }?.notes
        if kept?.decisions != ["Ship on Friday"] || kept?.actionItems.count != 1 { f.append("Smart notes: not kept on disk") }
        r["dictations_after_reload"] = reloaded.dictations.count
        if reloaded.dictations.count != 2 { f.append("No data loss: \(reloaded.dictations.count) dictations after reload, wanted 2") }
        return (r, f)
    }

    // MARK: Grace

    static func grace() -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        func pro(checked: Double, until: Double?) -> CachedEntitlement {
            CachedEntitlement(plan: "pro", status: "active", proUntil: until.map { now.addingTimeInterval($0 * 86_400) },
                              checkedAt: now.addingTimeInterval(-checked * 86_400), userID: "sample")
        }
        let cases: [(String, CachedEntitlement?, Bool)] = [
            ("checked_now", pro(checked: 0, until: 20), true),
            ("offline_6_days", pro(checked: 6, until: 20), true),
            ("offline_8_days", pro(checked: 8, until: 20), false),
            ("period_ended_3_days_ago", pro(checked: 1, until: -3), true),
            ("period_ended_8_days_ago", pro(checked: 1, until: -8), false),
            ("no_period_end", pro(checked: 2, until: nil), true),
            ("free_cache", CachedEntitlement(plan: "free", status: "canceled", proUntil: nil, checkedAt: now, userID: "sample"), false),
            ("no_cache", nil, false),
        ]
        for (name, c, want) in cases {
            let got = PlanGate.isPro(cached: c, override: nil, now: now)
            r[name] = got
            if got != want { f.append("Grace: \(name) gave \(got ? "Pro" : "Free"), wanted \(want ? "Pro" : "Free")") }
        }
        let ends = PlanGate.graceEnds(pro(checked: 2, until: 20))
        let want = now.addingTimeInterval(5 * 86_400)
        if abs(ends.timeIntervalSince(want)) > 1 { f.append("Grace: ends \(ends), wanted \(want)") }
        return (r, f)
    }

    // MARK: Override

    @MainActor static func overrideCheck() -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        let proCache = CachedEntitlement(plan: "pro", status: "active", proUntil: now.addingTimeInterval(86_400 * 20),
                                         checkedAt: now, userID: "sample")
        let a = PlanGate.isPro(cached: nil, override: "pro", now: now)
        let b = PlanGate.isPro(cached: proCache, override: "free", now: now)
        let c = PlanGate.isPro(cached: nil, override: "bogus", now: now)
        r["override_pro_without_plan"] = a; r["override_free_with_pro_plan"] = b; r["unknown_override_ignored"] = !c
        if !a { f.append("Override: proOverride=pro didn't give Pro") }
        if b { f.append("Override: proOverride=free didn't give Free") }
        if c { f.append("Override: an unknown value gave Pro") }
        // The real model reads the key from its defaults.
        let suiteName = "scribe-pro-selftest-\(UUID().uuidString)"
        if let suite = UserDefaults(suiteName: suiteName) {
            suite.set("pro", forKey: PlanGate.overrideKey)
            let m = ProModel(defaults: suite)
            r["model_reads_override"] = m.isPro
            if !m.isPro { f.append("Override: ProModel ignored proOverride in its defaults") }
            // The model's gates follow it.
            let ms = [meeting("Old", daysAgo: 90)]
            if m.visibleMeetings(ms).count != 1 { f.append("Override: Pro model hid an old meeting") }
            suite.removePersistentDomain(forName: suiteName)
        }
        let freeModel = ProModel.preview(pro: false, now: now)
        if freeModel.isPro || freeModel.visibleMeetings([meeting("Old", daysAgo: 90)]).count != 0 { f.append("Override: Free preview model gates wrong") }
        let offline = ProModel.preview(pro: true, now: now, checkedAgo: 3 * 86_400)
        r["offline_status_line"] = offline.statusLine
        if !offline.isPro || !offline.statusLine.hasPrefix("Offline") { f.append("Grace: offline Pro model says \(offline.statusLine)") }
        return (r, f)
    }

    // MARK: Server answers + links

    @MainActor static func server() -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        let proRow = Data(#"[{"plan":"pro","status":"active","pro_until":"2027-01-03T20:12:24+00:00"}]"#.utf8)
        let e1 = PlanGate.entitlement(fromRows: proRow, userID: "u", now: now)
        r["pro_row"] = e1?.plan ?? "nil"
        if e1?.plan != "pro" || e1?.proUntil == nil || !PlanGate.isPro(cached: e1, override: nil, now: now) { f.append("Server: pro row not read as Pro") }
        let e2 = PlanGate.entitlement(fromRows: Data("[]".utf8), userID: "u", now: now)
        if e2?.plan != "free" { f.append("Server: no row should be Free") }
        let canceled = Data(#"[{"plan":"free","status":"canceled","pro_until":"2026-12-03T20:14:00.123456+00:00"}]"#.utf8)
        let e3 = PlanGate.entitlement(fromRows: canceled, userID: "u", now: now)
        if e3?.plan != "free" || PlanGate.isPro(cached: e3, override: nil, now: now) { f.append("Server: canceled row not Free") }
        if PlanGate.entitlement(fromRows: Data("{\"message\":\"JWT expired\"}".utf8), userID: "u", now: now) != nil {
            f.append("Server: an error body was read as a plan (would drop a cached Pro)")
        }
        // Cache round trip.
        if let e1, let d = try? JSONEncoder().encode(e1), (try? JSONDecoder().decode(CachedEntitlement.self, from: d)) != e1 {
            f.append("Server: cache doesn't survive a round trip")
        }
        // scribe://checkout links (back from Stripe) vs the sign-in link.
        let m = ProModel.preview(pro: false, now: now)
        let cancel = m.handleCallback(URL(string: "scribe://checkout?status=cancel")!)
        r["cancel_notice"] = m.notice ?? ""
        if !cancel || m.notice?.contains("Nothing was charged") != true || !m.openPlanRequest { f.append("Links: checkout cancel not handled") }
        if m.handleCallback(URL(string: "scribe://auth-callback?code=abc")!) { f.append("Links: the sign-in link was taken as a checkout link") }
        m.ask(.export)
        if m.prompt != .export { f.append("Links: ask() didn't open the upgrade prompt") }
        _ = m.handleCallback(URL(string: "scribe://checkout?status=success&session_id=cs_test_sample")!)
        if m.prompt != nil { f.append("Links: the upgrade sheet stayed open after checkout") }
        // Prices shown match the plan Archer set ($10 / $96).
        if ProPrice.monthly.amount != "$10" || ProPrice.yearly.amount != "$96" { f.append("Prices: \(ProPrice.monthly.amount) / \(ProPrice.yearly.amount)") }
        // Export gating: PDF and Markdown are Pro, txt / srt free.
        let proFormats = ExportFormat.allCases.filter(\.needsPro).map(\.rawValue)
        r["pro_export_formats"] = proFormats
        if Set(proFormats) != ["pdf", "md"] { f.append("Export: Pro formats are \(proFormats)") }
        return (r, f)
    }
}
