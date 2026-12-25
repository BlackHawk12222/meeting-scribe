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

    /// The model must have tidied this span, not answered it or dropped it.
    static func acceptable(original: String, cleaned: String) -> Bool {
        let a = TextCleanup.words(original), b = TextCleanup.words(cleaned)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let said = Set(a)
        let kept = Double(b.filter { said.contains($0) }.count) / Double(b.count)
        return kept >= 0.8 && Double(b.count) >= 0.25 * Double(a.count) && b.count <= a.count + 1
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
