// SelfTestCleanup.swift
// FocusedCleanup: which sentences go to Apple Intelligence, and what comes back into the text.
// The model is played by a function, because GitHub's Macs don't have Apple Intelligence.

import Foundation

enum FocusedCleanupCheck {
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ s: String) { lock.withLock { list.append(s) } }
        var all: [String] { lock.withLock { list } }
    }

    static func run() async -> (report: [String: Any], failures: [String]) {
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { failures.append("focused cleanup: \(what)") } }

        for s in ["Let's meet at 5, no wait, at 6.", "I mean the blue one.", "It was, like, huge.", "You know, it works.",
                  "We need the the red one.", "Send it to Sam, sorry, Alex.", "Scratch that.", "It works, you know."] {
            check(FocusedCleanup.needsModel(s), "should be sent: \(s)")
        }
        for s in ["I like it.", "Do you know the answer?", "Well, I think so.", "Basically, it works.", "I said that that was fine.",
                  "Sorry, I'm late.", "It had had problems.", "Wait for me at the door.", "We can't meet, and I'm fine with it."] {
            check(!FocusedCleanup.needsModel(s), "should not be sent: \(s)")
        }
        for (said, model, ok) in [
            ("Let's meet at 5, no wait, at 6.", "Let's meet at 6.", true),
            ("Meet at 5. No wait. At 6.", "Meet at 6.", true),
            ("I want the red one, I mean, the blue one.", "I want the blue one.", true),
            ("It was, like, huge.", "It was huge.", true),
            ("We need the the red one.", "We need the red one.", true),
            ("The motor is broken. I mean, we can fix it.", "The motor is broken. We can fix it.", true),
            ("The motor is broken. I mean, we can fix it.", "We can fix it.", false),
            ("Bring the battery and the charger. It was, like, huge.", "Bring the battery. It was huge.", false),
            ("Let's meet at 5, no wait, at 6 by the door.", "Let's meet at 6.", false),
            ("You know, I really think we should go.", "I think we should go.", false),
            ("We need the the red one.", "We need a red one.", false),
        ] {
            check(FocusedCleanup.acceptable(original: said, cleaned: model) == ok, "\(said) → \(model) should be \(ok ? "kept" : "turned down")")
        }
        let long = "First, a plain sentence. Is it? Yes! Version 2.5 is out. no end here"
        check(FocusedCleanup.sentences(long).joined(separator: " ") == long, "sentences must join to the same text")
        check(FocusedCleanup.sentences(long).count == 5, "sentence count \(FocusedCleanup.sentences(long).count)")

        /// Runs `text` with a pretend model that answers from `answers` (nil = failed) after `delay` s.
        func go(_ text: String, _ answers: [String: String], delay: Double = 0, timeout: Double = 5) async -> (FocusedCleanup.Outcome, [String], Double) {
            let asked = Asked(), t = Date()
            let o = await FocusedCleanup.run(text, timeout: timeout) { part, _ in
                asked.add(part)
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
                return answers[part]
            }
            return (o, asked.all, Date().timeIntervalSince(t))
        }
        let plain = "The robot is ready. We test it on Friday. Bring the spare battery."
        var (o, asked, s) = await go(plain, [:])
        check(o.ai == .clean && o.text == plain && asked.isEmpty && o.sent == 0, "a clean dictation must not ask the model")

        let one = "The robot is ready. Let's meet at 5, no wait, at 6. Bring the spare battery. Thanks for the help."
        let span = "The robot is ready. Let's meet at 5, no wait, at 6."
        (o, asked, s) = await go(one, [span: "The robot is ready. Let's meet at 6."])
        check(asked == [span], "sent \(asked)")
        check(o.ai == .used && o.text == "The robot is ready. Let's meet at 6. Bring the spare battery. Thanks for the help.", "one correction: \(o.text)")

        let alone = "Meet at 5. No wait. At 6. Bring the battery."
        (o, asked, s) = await go(alone, ["Meet at 5. No wait. At 6.": "Meet at 6."])
        check(o.text == "Meet at 6. Bring the battery.", "marker on its own: \(o.text), sent \(asked)")

        // An answer instead of a clean-up, a failure: the rules' text stays.
        (o, asked, s) = await go(one, [span: "Sure! I have scheduled your meeting for six o'clock."])
        check(o.ai == .unused && o.text == one, "an answer must be turned down")
        (o, asked, s) = await go(one, [:])
        check(o.ai == .unused && o.text == one, "a failed model must change nothing")

        // Out of time: nothing lost, and the part that was ready is kept.
        (o, asked, s) = await go(one, [span: "The robot is ready."], delay: 3, timeout: 0.1)
        check(o.ai == .timeout && o.text == one && s < 1, "timeout: \(o.ai) after \(s) s")
        let two = "It was, like, huge. A plain one. Another plain one. Give me the the red one."
        (o, asked, s) = await go(two, ["It was, like, huge.": "It was huge.", "Another plain one. Give me the the red one.": "Another plain one. Give me the red one."],
                                 delay: 0.4, timeout: 0.6)
        check(o.ai == .used && o.text == "It was huge. A plain one. Another plain one. Give me the the red one.", "half in time: \(o.text)")
        return (["sent_words": o.sent, "pass": failures.isEmpty], failures)
    }
}
