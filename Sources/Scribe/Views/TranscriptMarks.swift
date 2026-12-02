// TranscriptMarks.swift (0.8)
// Two small marks on a meeting transcript:
//  • unsure words: words the speech model was not sure about are drawn in a lighter text color, so
//    you know where to look; the line's pencil (the existing fix flow) corrects them and Scribe
//    learns the fix. A line you already edited is drawn plainly (its words no longer match).
//  • "call": a speaker heard through the Mac's sound (CallSplit.swift), not in the room.

import SwiftUI

enum UnsureWords {
    /// Words below this confidence (0...1) are drawn lighter.
    static let threshold: Float = 0.5

    /// For each space-separated token of `text`, whether it is unsure. nil = nothing to mark
    /// (no confidences, or the line was edited so tokens no longer match the timed words).
    static func marks(text: String, start: Double, end: Double, words: [Word]?) -> [Bool]? {
        guard let words, !words.isEmpty else { return nil }
        let mine = words.filter { $0.start >= start - 0.001 && $0.end <= end + 0.001 }
        let tokens = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard !mine.isEmpty, tokens.count == mine.count,
              zip(tokens, mine).allSatisfy({ $0 == $1.text }) else { return nil }
        let marks = mine.map { ($0.confidence ?? 1) < threshold }
        return marks.contains(true) ? marks : nil
    }

    /// The line as styled text: unsure words lighter, the rest normal.
    static func styled(_ text: String, marks: [Bool], normal: Color, unsure: Color) -> AttributedString {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var out = AttributedString()
        for (i, t) in tokens.enumerated() {
            var piece = AttributedString(i == tokens.count - 1 ? t : t + " ")
            piece.swiftUI.foregroundColor = (i < marks.count && marks[i]) ? unsure : normal
            out += piece
        }
        return out
    }

    static let help = "Lighter words: Scribe wasn't sure. Click the pencil to fix them."
}

/// A small "call" label next to a speaker heard through the Mac's sound.
struct CallTag: View {
    var body: some View {
        Text("call")
            .font(.nightMeta)
            .foregroundStyle(Night.text2)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Night.line2, lineWidth: 1))
            .accessibilityLabel("On the call")
            .help("Heard through the Mac's sound (on the call)")
    }
}
