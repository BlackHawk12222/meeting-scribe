// ProPlan.swift
// 0.9.1.0 Scribe Pro (preview, Stripe TEST MODE): what Free and Pro include, and the pure rules the
// app gates on. No UI and no network here, so the self-test checks every rule with fixed dates.
//
// Free: dictation 10,000 words a week · 3 meetings a week (speakers + notes) · 30-day meeting
//       history · custom words + learned fix-ups.
// Pro:  unlimited dictation · unlimited meetings and history · live transcript · smart notes
//       (decisions + action items) · search across every meeting · PDF / Markdown export ·
//       encrypted sync · My voice training + Only my voice.
//
// Gating never loses data:
//   • meetings older than 30 days are HIDDEN on Free, never deleted (upgrade and they're back);
//   • a dictation that crosses the weekly limit is still typed; only the NEXT one is refused,
//     before you say anything;
//   • a meeting that's already recording is never stopped; only starting a 4th one in a week is;
//   • smart notes are still written on Free (just shown with Pro).

import Foundation

enum ProFeature: String, CaseIterable, Identifiable {
    case unlimitedDictation, unlimitedMeetings, fullHistory, liveTranscript, smartNotes, searchAll, export, sync, myVoice
    var id: String { rawValue }

    var title: String {
        switch self {
        case .unlimitedDictation: return "Unlimited dictation"
        case .unlimitedMeetings: return "Unlimited meetings"
        case .fullHistory: return "Your whole meeting history"
        case .liveTranscript: return "Live transcript while you record"
        case .smartNotes: return "Smart notes: decisions and action items"
        case .searchAll: return "Search across every meeting"
        case .export: return "PDF and Markdown export"
        case .sync: return "Encrypted sync across your Macs"
        case .myVoice: return "My voice training and Only my voice"
        }
    }

    /// Why the upgrade sheet opened.
    var reason: String {
        switch self {
        case .unlimitedDictation: return "You've used this week's \(PlanLimits.dictationWordsPerWeek.formatted()) free dictation words. What you just said was typed. Pro has no limit."
        case .unlimitedMeetings: return "Free includes \(PlanLimits.meetingsPerWeek) meetings a week. Pro records as many as you like."
        case .fullHistory: return "Free shows the last \(PlanLimits.historyDays) days. Older meetings are kept on this Mac, and Pro shows them again."
        case .liveTranscript: return "See the words appear while the meeting records."
        case .smartNotes: return "Scribe already picked out the decisions and action items. Pro shows them."
        case .searchAll: return "Search every meeting you've ever recorded."
        case .export: return "Save meetings as PDF or Markdown."
        case .sync: return "Back up and sync your words, fixes and settings, end-to-end encrypted."
        case .myVoice: return "Teach Scribe your voice, and dictate with Only my voice."
        }
    }
}

enum PlanLimits {
    static let dictationWordsPerWeek = 10_000
    static let meetingsPerWeek = 3
    static let historyDays = 30
    /// A Pro plan cached on this Mac keeps working this long without reaching the server.
    static let graceDays = 7
}

/// Prices shown in the app. The server picks the real Stripe price by lookup_key.
enum ProPrice: String, CaseIterable, Identifiable {
    case monthly, yearly
    var id: String { rawValue }
    var amount: String { self == .monthly ? "$10" : "$96" }
    var per: String { self == .monthly ? "a month" : "a year" }
    var note: String { self == .monthly ? "Cancel any time" : "$8 a month, save 20%" }
}

/// The plan as this Mac last heard it from the server (UserDefaults, JSON).
struct CachedEntitlement: Codable, Equatable {
    var plan: String              // "free" | "pro"
    var status: String            // Stripe status, or "none"
    var proUntil: Date?
    /// When the server last answered.
    var checkedAt: Date
    var userID: String
}

enum PlanGate {
    /// 0.9.1.0: Free limits are OFF for everyone until real (live-mode) payments exist.
    /// Everyone gets every feature, and nothing asks to upgrade. Flip to true to turn Pro on.
    static let limitsOn = false

    static let overrideKey = "proOverride"        // hidden debug switch: "pro" or "free"
    static let cacheKey = "proEntitlementCache"

    // MARK: Pro or not

    /// Pro right now? The debug override wins; otherwise a cached Pro plan counts while the server
    /// was reached within the last 7 days and the paid period (plus 7 days) hasn't ended.
    static func isPro(cached: CachedEntitlement?, override: String?, now: Date) -> Bool {
        if override == "pro" { return true }
        if override == "free" { return false }
        guard let c = cached, c.plan == "pro" else { return false }
        let grace = Double(PlanLimits.graceDays) * 86_400
        if now.timeIntervalSince(c.checkedAt) > grace { return false }
        if let until = c.proUntil, now > until.addingTimeInterval(grace) { return false }
        return true
    }

    /// When a cached Pro plan stops counting if the server stays out of reach.
    static func graceEnds(_ c: CachedEntitlement) -> Date {
        let grace = Double(PlanLimits.graceDays) * 86_400
        let byCheck = c.checkedAt.addingTimeInterval(grace)
        guard let until = c.proUntil else { return byCheck }
        return min(byCheck, until.addingTimeInterval(grace))
    }

    // MARK: Weeks (the same calendar week as the Home tiles)

    static func weekStart(_ now: Date, calendar: Calendar = .current) -> Date {
        calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
    }

    static func meetingsThisWeek(_ meetings: [Meeting], now: Date, calendar: Calendar = .current) -> Int {
        let start = weekStart(now, calendar: calendar)
        return meetings.filter { $0.date >= start && $0.date <= now.addingTimeInterval(60) }.count
    }

    static func canStartMeeting(pro: Bool, meetings: [Meeting], now: Date, calendar: Calendar = .current) -> Bool {
        pro || meetingsThisWeek(meetings, now: now, calendar: calendar) < PlanLimits.meetingsPerWeek
    }

    // MARK: History (hidden, never deleted)

    static func historyCutoff(_ now: Date) -> Date {
        now.addingTimeInterval(-Double(PlanLimits.historyDays) * 86_400)
    }

    static func isVisible(_ m: Meeting, pro: Bool, now: Date) -> Bool {
        pro || m.date >= historyCutoff(now) || m.status == .processing || m.status == .recorded
    }

    static func visible(_ meetings: [Meeting], pro: Bool, now: Date) -> [Meeting] {
        pro ? meetings : meetings.filter { isVisible($0, pro: false, now: now) }
    }

    static func hiddenCount(_ meetings: [Meeting], pro: Bool, now: Date) -> Int {
        pro ? 0 : meetings.count - visible(meetings, pro: false, now: now).count
    }

    // MARK: Dictation

    /// Words left this week (nil = unlimited).
    static func wordsLeft(wordsThisWeek: Int, pro: Bool) -> Int? {
        pro ? nil : max(0, PlanLimits.dictationWordsPerWeek - wordsThisWeek)
    }

    /// Refuse a NEW dictation (before you talk) once the week's words are used up.
    static func dictationBlocked(wordsThisWeek: Int, pro: Bool) -> Bool {
        !pro && wordsThisWeek >= PlanLimits.dictationWordsPerWeek
    }

    /// The dictation that was just typed crossed the limit: show the upgrade prompt after it.
    static func crossedLimit(before: Int, after: Int, pro: Bool) -> Bool {
        !pro && before < PlanLimits.dictationWordsPerWeek && after >= PlanLimits.dictationWordsPerWeek
    }

    // MARK: Server answer

    /// PostgREST row → cache. nil row (never upgraded) = free.
    static func entitlement(fromRows data: Data, userID: String, now: Date) -> CachedEntitlement? {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        guard let r = rows.first else {
            return CachedEntitlement(plan: "free", status: "none", proUntil: nil, checkedAt: now, userID: userID)
        }
        let plan = (r["plan"] as? String) == "pro" ? "pro" : "free"
        let until = (r["pro_until"] as? String).flatMap(SupabaseClient.parseDate)
        return CachedEntitlement(plan: plan, status: (r["status"] as? String) ?? "none", proUntil: until,
                                 checkedAt: now, userID: userID)
    }
}
