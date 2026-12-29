// FocusedCleanup.swift
// Sends Apple Intelligence only the sentences that need it.
//
// The model's time grows with how much it has to write, and it used to write the whole dictation
// again: on a real Mac 9 of 14 dictations of 8 s or more ran out of time and got nothing for the
// wait. The rules already do "um", stutters, numbers and capitals, so what is left for the model is
// what rules can't do safely: "at 5, no wait, at 6", "you know" as a filler, a doubled word.
// No such sentence = no wait. Every other sentence is exactly what the rules made of it.

import Foundation

enum FocusedCleanup {
    /// Said when correcting yourself.
    static let corrections = ["no wait", "wait no", "wait actually", "actually no", "no actually", "no sorry", "sorry no",
                              "sorry i mean", "i mean", "i meant", "scratch that", "strike that", "delete that", "never mind",
                              "nevermind", "or rather", "let me rephrase", "let me start over", "let me restart", "correction"]
    /// Fillers only when set off by commas: "it was, like, huge" but not "I like it". "Well," and
    /// "Basically," are your own words and stay.
    private static let reAside = try! NSRegularExpression(pattern: "(?i)(?:(?:^|, *)(?:like|you know)|, *sorry)(?: *,|[.!?]? *$)")
    private static let reDoubled = try! NSRegularExpression(pattern: "(?i)(?<![\\p{L}'’])([\\p{L}'’]+),? \\1(?![\\p{L}'’])")
    /// Correct or meant when said twice.
    static let doubledOK: Set<String> = ["that", "had", "very", "really", "so", "no", "yes", "yeah", "bye", "ha", "much", "many", "is", "you"]

    static func needsModel(_ sentence: String) -> Bool {
        let words = " " + TextCleanup.words(sentence.replacingOccurrences(of: "’", with: "'")).joined(separator: " ") + " "
        if corrections.contains(where: { words.contains(" \($0) ") }) { return true }
        let all = NSRange(sentence.startIndex..., in: sentence)
        if reAside.firstMatch(in: sentence, range: all) != nil { return true }
        return reDoubled.matches(in: sentence, range: all).contains {
            !doubledOK.contains((sentence as NSString).substring(with: $0.range(at: 1)).lowercased())
        }
    }

    /// The text cut after each ". " "? " "! ". Joined again with a space it is the same text.
    static func sentences(_ text: String) -> [String] {
        var out: [String] = [], now = ""
        for word in text.components(separatedBy: " ") {
            now += now.isEmpty ? word : " " + word
            if let l = word.last, ".?!".contains(l) { out.append(now); now = "" }
        }
        if !now.isEmpty { out.append(now) }
        return out
    }

    /// Runs of sentences to send. The one before comes along (a correction is often about it), and
    /// the one after when the marker stands alone ("At 5. No wait. At 6.").
    static func spans(_ s: [String]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        for i in s.indices where needsModel(s[i]) {
            let alone = TextCleanup.words(s[i]).count <= 3
            let r = max(0, i - 1)..<min(s.count, i + (alone ? 2 : 1))
            if let last = out.last, r.lowerBound < last.upperBound { out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound) }
            else { out.append(r) }
        }
        return out
    }

    /// Markers that also start ordinary sentences ("I mean, we can fix it"): they may only undo
    /// words of their own sentence.
    static let mild: Set<String> = ["i mean", "i meant", "never mind", "nevermind", "correction", "sorry i mean"]
    /// How many words before a marker a correction may take back.
    static let takesBack = 6

    /// Word by word: which ones the model may leave out. Everything else must still be there.
    static func droppable(_ text: String) -> (words: [String], may: [Bool]) {
        var words: [String] = [], may: [Bool] = []
        for s in sentences(text.replacingOccurrences(of: "’", with: "'")) {
            let own = TextCleanup.words(s), start = words.count
            words += own
            may += own.map { _ in false }
            for i in own.indices.dropFirst() where own[i] == own[i - 1] && !doubledOK.contains(own[i]) { may[start + i] = true }
            for m in reAside.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                let before = TextCleanup.words((s as NSString).substring(to: m.range.location)).count
                let n = TextCleanup.words((s as NSString).substring(with: m.range)).count
                for i in before..<min(before + n, own.count) { may[start + i] = true }
            }
            for c in corrections {
                let marker = c.split(separator: " ").map(String.init)
                guard own.count >= marker.count else { continue }
                for i in 0...(own.count - marker.count) where Array(own[i..<i + marker.count]) == marker {
                    let from = max(mild.contains(c) ? start : 0, start + i - takesBack)
                    for k in from..<(start + i + marker.count) { may[k] = true }
                }
            }
        }
        return (words, may)
    }

    /// The model may only leave out a correction, a filler or a doubled word, and add nothing.
    /// One lost word that you meant is worse than an "um" that stays.
    static func acceptable(original: String, cleaned: String) -> Bool {
        let (a, may) = droppable(original), b = TextCleanup.words(cleaned.replacingOccurrences(of: "’", with: "'"))
        guard !a.isEmpty, !b.isEmpty, b.count <= a.count else { return false }
        // Can `b` be made from `a` by leaving out droppable words only?
        var reach = [Bool](repeating: false, count: b.count + 1)
        reach[0] = true
        for i in a.indices {
            for j in stride(from: b.count, through: 0, by: -1) {
                reach[j] = (may[i] && reach[j]) || (j > 0 && reach[j - 1] && b[j - 1] == a[i])
            }
        }
        return reach[b.count]
    }

    struct Outcome: Sendable {
        var text: String
        var ai: Dictation.AIOutcome
        /// Words sent to the model, for the TIMING line.
        var sent = 0
    }

    private final class Done: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [Int: String] = [:]
        subscript(i: Int) -> String? {
            get { lock.withLock { texts[i] } }
            set { lock.withLock { texts[i] = newValue } }
        }
    }

    /// `text` is what the rules made. `ask(sentences, first)` runs the model. Waits at most
    /// `timeout` seconds; spans finished by then are kept.
    static func run(_ text: String, timeout: Double, ask: @escaping @Sendable (String, Bool) async -> String?) async -> Outcome {
        let s = sentences(text), spans = spans(s)
        guard !spans.isEmpty else { return Outcome(text: text, ai: .clean) }
        let parts = spans.map { s[$0].joined(separator: " ") }
        let done = Done()
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for (i, p) in parts.enumerated() {
                    guard !Task.isCancelled else { return false }
                    if let c = await ask(p, i == 0), !Task.isCancelled, acceptable(original: p, cleaned: c) { done[i] = c }
                }
                return true
            }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        var out: [String] = [], at = 0, used = false
        for (i, r) in spans.enumerated() {
            out += s[at..<r.lowerBound]
            if let c = done[i] { out.append(c); used = true } else { out += s[r] }
            at = r.upperBound
        }
        out += s[at...]
        return Outcome(text: used ? out.joined(separator: " ") : text, ai: used ? .used : finished ? .unused : .timeout,
                       sent: parts.reduce(0) { $0 + TextCleanup.words($1).count })
    }
}
