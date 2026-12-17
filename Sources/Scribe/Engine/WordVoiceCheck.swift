// WordVoiceCheck.swift (0.9.4 "Skip other voices", under Only my voice)
// After Parakeet has returned its words with timings, each word is checked against your voiceprint,
// so someone talking near you (counting, a phone call next to you) is not written down.
//
// How (all on finished words, nothing before the speech model, so Tachys and early sentences stay on):
//  1. While you talk, SpeechEngine embeds a 1.2 s window every 0.5 s of the recording (the "voice
//     grid"). After release only the last second or so is left to embed.
//  2. Each word takes the grid window nearest its middle; neighbours (±2 words) are averaged.
//  3. The words are split into two groups (2-means on the vectors with the recording's own average
//     taken out, so the room and the mic don't dominate). The group that sounds more like your
//     voiceprint is you.
//  4. Nothing changes unless the other group clearly sounds less like you (its mean score is at
//     most 86 % of yours). Then each run of ≥ 3 "other" words (≥ 1 s) is embedded as ONE span and
//     compared with your longest run, also embedded whole: only a run at most 82 % as close to the
//     voiceprint as your own speech is dropped. Ratios, not raw scores, so the rule holds for both
//     speaker models (WeSpeaker, CAM++) and for loud and quiet rooms.
//  5. Auto drops those runs only when the room is noisy or a second voice was found (a confirmed run
//     of ≥ 6 words and ≥ 2.5 s). Always drops every confirmed run. When unsure, words stay:
//     losing your words is worse than one extra word.
// The thresholds were picked on software mixes (BENCHMARKS.md §Q); nothing here is a trained model.

import Foundation

enum WordVoiceMode: String, CaseIterable, Identifiable, Sendable {
    case off, auto, always
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Auto"
        case .always: return "Always"
        }
    }
}

enum WordVoiceCheck {
    struct Request: Sendable {
        var enrolled: [[Float]]
        var mode: WordVoiceMode
        /// The noise meter said this take was noisy (capsule "Too loud here" or the recording's spread).
        var noisy: Bool
    }

    struct GridWindow: Sendable {
        var center: Double      // seconds, in the recording's own time
        var vector: [Float]
    }

    /// A word in the recording's own time (seconds from the start of the take).
    struct TimedWord: Sendable {
        var start: Double
        var end: Double
        var text: String
    }

    struct Report: Sendable {
        var words = 0
        var dropped = 0
        var secondVoice = false
        var applied = false
        var userScore: Float = 0
        var otherScore: Float = 0
        /// (first word, end word, ratio) of every run that was checked whole.
        var runs: [(Int, Int, Float)] = []
        var spanEmbeds = 0
        /// Time after the speech model: waiting for the last grid windows + the check itself.
        var addedMs: Double = 0
        var summary: String {
            if !applied && dropped == 0 {
                return secondVoice ? "second voice found, nothing dropped" : "kept all \(words) words"
            }
            return "dropped \(dropped) of \(words) words (second voice \(secondVoice ? "yes" : "no"))"
        }
    }

    // Tuned in the sandbox on LibriSpeech pairs + crowd noise (see the file header).
    static let window = 1.2
    static let hop = 0.5
    static let smooth = 2
    static let groupRatio: Float = 0.86
    static let runRatio: Float = 0.82
    static let gateWords = 6
    static let gateSeconds = 2.5
    static let dropWords = 3
    static let dropSeconds = 1.0
    static let maxRunsChecked = 3

    // MARK: - Math

    static func normalize(_ v: [Float]) -> [Float] { VoiceMath.normalize(v) }
    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var s: Float = 0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }
    static func mean(_ vs: [[Float]]) -> [Float] {
        guard let f = vs.first else { return [] }
        var m = [Float](repeating: 0, count: f.count)
        for v in vs where v.count == m.count { for i in 0..<m.count { m[i] += v[i] } }
        let n = Float(vs.count)
        return m.map { $0 / n }
    }
    static func score(_ v: [Float], _ enrolled: [[Float]]) -> Float {
        VoiceMatcher.score(normalize(v), samples: enrolled, mode: .topK)
    }

    static func runs(_ mask: [Bool]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var i = 0
        while i < mask.count {
            if mask[i] {
                var j = i
                while j < mask.count, mask[j] { j += 1 }
                out.append(i..<j)
                i = j
            } else { i += 1 }
        }
        return out
    }

    /// Which words to keep. `embedSpan` embeds one span of the recording (seconds) as a whole.
    static func decide(words: [TimedWord], grid: [GridWindow], request: Request,
                       embedSpan: (Double, Double) async -> [Float]?) async -> (keep: [Bool], report: Report) {
        let n = words.count
        var keep = [Bool](repeating: true, count: n)
        var report = Report(words: n)
        let dims = request.enrolled.first?.count ?? 0
        guard request.mode != .off, n > dropWords, dims > 0,
              !grid.isEmpty, grid.allSatisfy({ $0.vector.count == dims && $0.vector.allSatisfy(\.isFinite) }) else { return (keep, report) }
        let gv = grid.map { normalize($0.vector) }
        // 2. nearest grid window per word
        let centers = grid.map(\.center)
        let V: [[Float]] = words.map { w in
            let c = (w.start + w.end) / 2
            var best = 0
            var bestD = Double.infinity
            for (i, x) in centers.enumerated() where abs(x - c) < bestD { bestD = abs(x - c); best = i }
            return gv[best]
        }
        let gm = mean(gv)
        func smoothed(_ X: [[Float]]) -> [[Float]] {
            (0..<n).map { i in normalize(mean(Array(X[max(0, i - smooth)...min(n - 1, i + smooth)]))) }
        }
        let raw = smoothed(V)
        let U = V.map { v in normalize(zip(v, gm).map { $0 - $1 }) }
        let centred = smoothed(U)
        let sc = raw.map { score($0, request.enrolled) }
        guard sc.allSatisfy(\.isFinite), let hi = sc.indices.max(by: { sc[$0] < sc[$1] }),
              let lo = sc.indices.min(by: { sc[$0] < sc[$1] }), hi != lo else { return (keep, report) }
        // 3. two groups
        var cu = centred[hi], co = centred[lo]
        var lab = [Bool](repeating: true, count: n)
        for it in 0..<12 {
            let new = centred.map { dot($0, cu) >= dot($0, co) }
            if !new.contains(false) || !new.contains(true) { return (keep, report) }
            if it > 0, new == lab { break }
            lab = new
            cu = normalize(mean(centred.indices.filter { lab[$0] }.map { centred[$0] }))
            co = normalize(mean(centred.indices.filter { !lab[$0] }.map { centred[$0] }))
        }
        func groupMean(_ mine: Bool) -> Float {
            let s = sc.indices.filter { lab[$0] == mine }.map { sc[$0] }
            return s.isEmpty ? 0 : s.reduce(0, +) / Float(s.count)
        }
        var su = groupMean(true), so = groupMean(false)
        if so > su { lab = lab.map { !$0 }; swap(&su, &so) }
        report.userScore = su; report.otherScore = so
        // 4. the other group must clearly sound less like you
        guard su > 0, so / su <= groupRatio else { return (keep, report) }
        func secs(_ r: Range<Int>) -> Double { words[r.upperBound - 1].end - words[r.lowerBound].start }
        let candidates = runs(lab.map { !$0 }).filter { $0.count >= dropWords && secs($0) >= dropSeconds }
            .sorted { secs($0) > secs($1) }.prefix(maxRunsChecked)
        guard !candidates.isEmpty, let mine = runs(lab).max(by: { secs($0) < secs($1) }) else { return (keep, report) }
        func spanOf(_ r: Range<Int>) -> (Double, Double) {
            var s = words[r.lowerBound].start, e = words[r.upperBound - 1].end
            if e - s > 10 { let m = (s + e) / 2; s = m - 5; e = m + 5 }
            if e - s < 0.5 { let m = (s + e) / 2; s = max(0, m - 0.25); e = s + 0.5 }
            return (s, e)
        }
        let (us, ue) = spanOf(mine)
        report.spanEmbeds += 1
        guard let uv = await embedSpan(us, ue), uv.count == dims else { return (keep, report) }
        let ru = score(uv, request.enrolled)
        guard ru.isFinite, ru > 0 else { return (keep, report) }
        var confirmed: [Range<Int>] = []
        for r in candidates {
            let (s, e) = spanOf(r)
            report.spanEmbeds += 1
            guard let v = await embedSpan(s, e), v.count == dims else { continue }
            let ratio = score(v, request.enrolled) / ru
            report.runs.append((r.lowerBound, r.upperBound, ratio))
            if ratio.isFinite, ratio <= runRatio { confirmed.append(r) }
        }
        report.secondVoice = confirmed.contains { $0.count >= gateWords && secs($0) >= gateSeconds }
        // Edges: smoothing blurs the 2 words on each side of a turn change; a word there joins the
        // run only when its OWN window is closer to the other voice and scores under yours.
        func other(_ i: Int) -> Bool { dot(U[i], co) > dot(U[i], cu) && score(V[i], request.enrolled) < su }
        confirmed = confirmed.map { r in
            var a = r.lowerBound, b = r.upperBound
            while a > 0, r.lowerBound - a < smooth, other(a - 1) { a -= 1 }
            while b < n, b - r.upperBound < smooth, other(b) { b += 1 }
            return a..<b
        }
        // 5. Auto: only in a noisy room or with a second voice. Always: every confirmed run.
        let apply = request.mode == .always || report.secondVoice || request.noisy
        guard apply, !confirmed.isEmpty else { return (keep, report) }
        report.applied = true
        for r in confirmed { for i in r { keep[i] = false } }
        report.dropped = keep.filter { !$0 }.count
        return (keep, report)
    }

    // MARK: - Text

    /// One clean sentence from the kept words: capitals at sentence starts, a final full stop when
    /// the original had one, no dangling commas.
    static func rebuild(_ words: [String], keep: [Bool], original: String) -> String {
        var out: [String] = []
        var sentenceStart = true
        for (w, k) in zip(words, keep) {
            if !k {
                // A dropped word that ended a sentence also ends the kept text before it.
                if let last = w.last, ".?!".contains(last) { sentenceStart = true; terminate(&out) }
                continue
            }
            var t = w
            if sentenceStart, let f = t.first, f.isLowercase { t = f.uppercased() + t.dropFirst() }
            out.append(t)
            sentenceStart = t.last.map { ".?!".contains($0) } ?? false
        }
        guard !out.isEmpty else { return "" }
        if let last = original.trimmingCharacters(in: .whitespacesAndNewlines).last, ".?!".contains(last) { terminate(&out) }
        return out.joined(separator: " ")
    }

    private static func terminate(_ out: inout [String]) {
        guard var last = out.last else { return }
        while let c = last.last, ",;:".contains(c) { last.removeLast() }
        if let c = last.last, !".?!".contains(c) { last += "." }
        out[out.count - 1] = last
    }

    // MARK: - Time map

    /// Maps the glued speech the model heard (VAD parts + 0.3 s gaps) back to the recording's time.
    struct SpeechMap: Sendable {
        var parts: [(start: Int, count: Int)]
        var gap: Int
        var offset: Int = 0        // used when the model heard the recording itself from `offset`

        func raw(_ seconds: Double) -> Double {
            let s = Int(seconds * 16_000)
            guard !parts.isEmpty else { return Double(offset + s) / 16_000 }
            var at = 0
            for p in parts {
                if s < at + p.count { return Double(p.start + max(0, s - at)) / 16_000 }
                if s < at + p.count + gap { return Double(p.start + p.count) / 16_000 }
                at += p.count + gap
            }
            let last = parts[parts.count - 1]
            return Double(last.start + last.count) / 16_000
        }
    }
}
