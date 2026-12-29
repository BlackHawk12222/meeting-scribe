// DictationTiming.swift
// One "TIMING dictation …" line in scribe.log per dictation, with every stage between the key and
// the text, so a real Mac can say where the time goes. Measuring only: nothing here waits, and the
// line is written after the text is in (once the clipboard decision is made).
//
//   TIMING dictation 212 ms (kind=warm idle_s=6.1 up_s=840.2 press_audio=71 hold=2900 audio_s=3.0
//     tachys=hit quiet=yes release_text=150 text_sent=62 sent_inserted=9 via=clipboard-read …)
//
// The headline number is key release → paste sent (→ text ready when nothing was sent).
// Never contains the text, only stage times, the app's bundle id and the paste method.
//   kind=first  the first press since Scribe started      kind=idle  ≥ 80 s since the last one
//   kind=warm   < 20 s since the last one                 kind=mid   anything between
// Summary: scripts/latency.py report

import Foundation

struct DictationTiming: Sendable {
    enum Kind: String, Sendable { case first, idle, mid, warm }

    /// `idle`: seconds since the last press or finished dictation (nil = none since launch).
    /// 20 s = SpeechEngine.rewarmAfterIdle: from there on a press starts the re-warm pass.
    static func kind(idle: Double?) -> Kind {
        guard let idle else { return .first }
        return idle >= 80 ? .idle : idle < 20 ? .warm : .mid
    }

    // Moments.
    var pressed: Date
    /// The key-up event's own time (a busy main thread can deliver it late).
    var released: Date
    var micStopRequested: Date
    var micStopped: Date
    var feedDone: Date
    var modelsReady: Date
    var textReady: Date
    /// ⌘V: the moment V went down. Direct typing: just before the Accessibility call. nil = nothing sent.
    var sent: Date?
    /// ⌘V: when an app first read the clipboard promise. Direct typing: the text box was read back
    /// and holds the text. nil = can't tell.
    var inserted: Date?
    var via = "none"

    // Facts.
    var idle: Double?
    var uptime: Double
    var modelsReadyAtPress: Bool
    var pressToAudioMs: Double?
    var audioSeconds: Double
    var tachys: String
    /// The 150 ms tail wait was skipped (already quiet).
    var quiet: Bool
    /// Dictation.AIOutcome: whether the AI clean-up's text was used, or the wait was for nothing.
    var ai = "na"
    /// Words sent to it (0 = none needed it, or it wasn't asked).
    var aiWords = 0
    /// Words the speech model heard, and words in the text that went in. Counts only.
    var heardWords = 0, textWords = 0
    /// How long before the text stage Apple Intelligence was started (nil = not started early).
    var aiHeadStartMs: Double?

    // Parts of the text and paste stages, in ms (nil = didn't happen).
    var parts: [(name: String, ms: Double?)] = []
    var method: String
    var app: String

    private static func ms(_ a: Date, _ b: Date?) -> String {
        guard let b else { return "na" }
        return String(Int((b.timeIntervalSince(a) * 1000).rounded()))
    }

    /// Key release → paste sent, or → text ready when nothing was sent.
    var headlineMs: Double { max(0, (sent ?? textReady).timeIntervalSince(released) * 1000) }

    /// key=value pairs, space separated; times in ms unless the key ends in _s.
    var detail: String {
        // A clipboard manager can read the promise before ⌘V: that isn't the insertion.
        var landed = "na", how = via
        if let sent, let inserted {
            if inserted >= sent { landed = Self.ms(sent, inserted) } else { how = "read-before-paste" }
        }
        var kv: [(String, String)] = [
            ("kind", Self.kind(idle: idle).rawValue),
            ("idle_s", idle.map { String(format: "%.1f", $0) } ?? "na"),
            ("up_s", String(format: "%.1f", uptime)),
            ("models_at_press", modelsReadyAtPress ? "ready" : "loading"),
            ("press_audio", pressToAudioMs.map { String(Int($0.rounded())) } ?? "na"),
            ("hold", Self.ms(pressed, released)),
            ("audio_s", String(format: "%.1f", audioSeconds)),
            ("tachys", tachys), ("quiet", quiet ? "yes" : "no"),
            ("ai", ai), ("ai_words", String(aiWords)), ("heard", String(heardWords)), ("typed", String(textWords)), ("ai_head_start", aiHeadStartMs.map { String(Int($0.rounded())) } ?? "na"),
            ("release_text", Self.ms(released, textReady)),
            ("text_sent", sent.map { Self.ms(textReady, $0) } ?? "na"),
            ("sent_inserted", landed), ("via", how),
            ("tail", Self.ms(released, micStopRequested)),
            ("mic_stop", Self.ms(micStopRequested, micStopped)),
            ("feed", Self.ms(micStopped, feedDone)),
            ("models_wait", Self.ms(feedDone, modelsReady)),
            ("pipeline", Self.ms(modelsReady, textReady)),
        ]
        kv += parts.map { ($0.name, $0.ms.map { String(Int($0.rounded())) } ?? "na") }
        kv += [("method", method), ("app", app)]
        return kv.map { "\($0.0)=\($0.1.replacingOccurrences(of: " ", with: "_"))" }.joined(separator: " ")
    }
}
