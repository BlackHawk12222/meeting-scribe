// MeetingSearch.swift (0.9)
// Search across every meeting: titles, notes (summary, key points, decisions, action items),
// transcripts and the people in them. All on this Mac.
//   • Every word you type must appear somewhere in the meeting ("budget friday" finds a meeting
//     whose title says budget and whose transcript says Friday). Case and accents don't matter.
//   • Results are ranked: title matches first, then the most matches, then the newest.
//   • The snippet comes from the place that matches the most words (title, then notes, then the
//     transcript line, with its time), plus how many matches the meeting has.

import Foundation

enum MeetingSearch {
    enum Field: String { case title, notes, transcript, people }

    struct Hit: Equatable {
        var id: UUID
        var snippet: String
        var field: Field
        var matches: Int
        /// Where the best transcript line starts (seconds), when the snippet is from the transcript.
        var time: Double?
    }

    static func terms(_ q: String) -> [String] {
        q.split(whereSeparator: { $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func count(_ term: String, in text: String) -> Int {
        guard !term.isEmpty else { return 0 }
        var n = 0
        var r = text.startIndex..<text.endIndex
        while let f = text.range(of: term, options: [], range: r) { n += 1; r = f.upperBound..<text.endIndex }
        return n
    }

    /// ~100 characters around the first term found.
    static func snippet(_ text: String, terms: [String]) -> String {
        let folded = fold(text)
        guard folded.count == text.count,
              let r = terms.compactMap({ folded.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return String(text.prefix(100))
        }
        let a = folded.distance(from: folded.startIndex, to: r.lowerBound)
        let b = folded.distance(from: folded.startIndex, to: r.upperBound)
        let start = text.index(text.startIndex, offsetBy: max(0, a - 40))
        let end = text.index(text.startIndex, offsetBy: min(text.count, b + 60))
        return (start > text.startIndex ? "…" : "") + String(text[start..<end]) + (end < text.endIndex ? "…" : "")
    }

    static func search(_ query: String, meetings: [Meeting], name: (Meeting, String) -> String,
                       people: (Meeting) -> [String]) -> [Hit] {
        let ts = terms(query).map(fold)
        guard !ts.isEmpty else { return [] }
        var hits: [(Hit, Date, Bool)] = []
        for m in meetings {
            let title = m.title
            var notesText = ""
            if let n = m.notes {
                notesText = ([n.summary] + n.keyPoints + (n.decisions ?? []) + n.actionItems.map { "\($0.task) (\($0.owner))" })
                    .joined(separator: " · ")
            }
            let lines = m.utterances.map { (u: $0, text: "\(name(m, $0.speakerKey)): \($0.text)") }
            let peopleText = people(m).joined(separator: ", ")
            let all = fold([title, notesText, peopleText].joined(separator: "\n") + "\n" + lines.map(\.text).joined(separator: "\n"))
            guard ts.allSatisfy({ all.contains($0) }) else { continue }
            let total = ts.reduce(0) { $0 + count($1, in: all) }
            func covered(_ s: String) -> Int { let f = fold(s); return ts.filter { f.contains($0) }.count }
            // Best place for the snippet: the field (or transcript line) with the most words.
            var best: (Field, String, Double?, Int) = (.title, title, nil, covered(title))
            let nc = covered(notesText)
            if nc > best.3 { best = (.notes, "Notes: " + snippet(notesText, terms: ts), nil, nc) }
            if best.3 < ts.count {
                var lineBest: (String, Double, Int)?
                for l in lines {
                    let c = covered(l.text)
                    if c > (lineBest?.2 ?? 0) { lineBest = (l.text, l.u.start, c); if c == ts.count { break } }
                }
                if let lb = lineBest, lb.2 > best.3 {
                    best = (.transcript, "\(Exporter.clock(lb.1)) " + snippet(lb.0, terms: ts), lb.1, lb.2)
                }
            }
            let pc = covered(peopleText)
            if pc > best.3 { best = (.people, "People: " + snippet(peopleText, terms: ts), nil, pc) }
            let titleHit = covered(title) == ts.count
            var text = best.0 == .title ? snippet(title, terms: ts) : best.1
            if total > 1 { text = "\(total) matches · " + text }
            hits.append((Hit(id: m.id, snippet: text, field: best.0, matches: total, time: best.2), m.date, titleHit))
        }
        return hits.sorted {
            if $0.2 != $1.2 { return $0.2 }
            if $0.0.matches != $1.0.matches { return $0.0.matches > $1.0.matches }
            return $0.1 > $1.1
        }.map(\.0)
    }
}
