// Vocabulary.swift
// Your personal word list (Settings › Vocabulary): names and terms the speech model doesn't
// know how to spell — "Onshape", "SwiftUI", "VEX V5"…
//
// Two layers, both conservative (a wrong "fix" is worse than a miss):
//  1. TEXT pass (always on, < 1 ms): spoken spellings of each term become the term.
//     • exact words in any case        "figma" → "Figma", "github" → "GitHub"
//     • split / spaced-out spellings   "on shape" → "Onshape", "swift ui" → "SwiftUI", "c a d" → "CAD"
//     • spoken digits                  "v five" → "V5"
//     • built-in sound-alikes for the defaults ("x code" → "Xcode", "git hub" → "GitHub")
//     • near-misses only for long terms (6+ letters), same first letter, at most 1 typo
//       (2 for 9+ letters) and ONLY if the heard word is not a real English word
//       (checked against macOS's /usr/share/dict/words).
//     • terms that are also everyday words ("Notion", "Scribe") only change after words like
//       "in/on/to/from/open/use/with" ("open notion" → "open Notion"; "the notion that…" stays).
//  2. ACOUSTIC pass (optional, Settings › Vocabulary): FluidAudio's CTC keyword spotter
//     (a 100 MB Parakeet CTC 110M helper model) checks each term against the AUDIO and
//     swaps in the term only when the sound matches better than what was transcribed.
//     See SpeechEngine.loadVocabularyBoost. Every swap it proposes goes through
//     `guardAcoustic` first (0.5 hotfix): its "spotter rescue" pass replaced plain words
//     with short terms on sound alone ("cute" → "CAD", "practise" → "CAD", "head" → "CAD").
//     Now a swap is refused when the heard word(s) are real English words (unless they're
//     just the term split up, "Swift UI" → "SwiftUI"), and terms of 3 characters or fewer
//     ("CAD", "VEX", "V5") are never given to the helper at all: they come only from the
//     text pass, which needs the exact spoken spelling ("cad", "c a d", "v five").
//     voice-test: the helper heard "So cute!" as the non-word "Sugud." and made it "Xcode."
//     So a swap now also needs the heard text to be SPELLED like the term (normalized edit
//     distance ≤ 0.34 and same first letter or consonant skeleton), never touches a single
//     word under 4 letters, and never touches the end of a reply of 3 words or fewer — unless
//     the heard text is just the term split up ("Swift UI" → "SwiftUI").

import Foundation

struct VocabularyTerm: Hashable, Sendable {
    var text: String
    var aliases: [String] = []
    /// Also an everyday English word: don't capitalize after an article ("the notion").
    var commonWord = false
    /// A name from People (personalNames): short ones get their own close-spelling repair.
    var personName = false
}

enum Vocabulary {
    static let key = "vocabularyTerms"
    static let boostKey = "vocabularyAcoustic"

    /// Common terms (editable in Settings › Vocabulary).
    static let defaults = ["VEX", "V5", "CAD", "Onshape", "Figma", "Notion", "SwiftUI", "Xcode",
                           "GitHub", "Scribe"]

    /// Extra spoken spellings for the default terms (lowercase).
    static let builtInAliases: [String: [String]] = [
        "VEX": ["vex", "vecs", "vexx"],
        "V5": ["v five", "v 5", "v-5", "vee five", "v. five", "v. 5"],
        "CAD": ["cad", "c a d"],
        "Onshape": ["on shape", "on-shape", "onshape", "on shapes"],
        "Figma": ["figma", "fig ma", "figmah"],
        "SwiftUI": ["swift ui", "swift u i", "swift you i", "swift u.i.", "swiftui", "swift-ui"],
        "Xcode": ["x code", "xcode", "x-code", "ex code", "excode"],
        "GitHub": ["github", "git hub", "git-hub", "get hub", "githubs"],
    ]
    static let commonWords: Set<String> = ["notion", "scribe"]

    /// The user's list (defaults until they edit it).
    static var words: [String] {
        get { UserDefaults.standard.stringArray(forKey: key) ?? defaults }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Acoustic matching with the helper model (Settings › Vocabulary). Default OFF since 0.5:
    /// on the CI runner (LibriSpeech, 40 clips) it put "CAD" into ordinary sentences and raised
    /// WER 1.59% → 1.99%, while the text pass alone already got every term right.
    /// (Those swaps are now blocked by `guardAcoustic`, but it stays off by default.)
    static var acousticBoost: Bool { UserDefaults.standard.object(forKey: boostKey) as? Bool ?? false }

    /// 0.9.2: decode-time boosting for Parakeet v3-family models (SpeechEngine.setDecodeVocabulary).
    /// Uncommon terms only; v2 ignores it. Kept on by the SelfTest092 A/B (runner, synthetic voices).
    static let decodeBiasKey = "vocabularyDecodeBias"
    static var decodeBias: Bool { UserDefaults.standard.object(forKey: decodeBiasKey) as? Bool ?? true }

    static var terms: [VocabularyTerm] { terms(from: words + (usePeopleNames ? personalNames : [])) }

    // MARK: Names from People (personal word list)
    //
    // The names of people you named (People, Name voices) join the word list automatically, so
    // "priya" comes out "Priya" and a close miss of a long name is fixed like any Vocabulary word.
    // They are NOT written into your list (Settings › Vocabulary stays yours); Store keeps this in
    // step with People. A name that is also an everyday word ("Will", "Grace", "Mark") gets the
    // same care as "Notion": the text pass leaves it alone in normal sentences.

    static let peopleNamesKey = "vocabularyPeopleNames"
    static var usePeopleNames: Bool { UserDefaults.standard.object(forKey: peopleNamesKey) as? Bool ?? true }

    private static let namesLock = NSLock()
    nonisolated(unsafe) private static var _personalNames: [String] = []
    static var personalNames: [String] {
        namesLock.lock(); defer { namesLock.unlock() }
        return _personalNames
    }

    /// Each capitalized word of 3+ letters in a person's name ("Priya", "O'Neill"), once.
    static func names(fromPeople people: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for full in people {
            for part in full.split(whereSeparator: { $0 == " " || $0 == "-" }) {
                let w = String(part).trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "'")))
                guard w.count >= 3, let f = w.first, f.isUppercase, w.allSatisfy({ $0.isLetter || $0 == "'" }),
                      seen.insert(w.lowercased()).inserted else { continue }
                out.append(w)
            }
        }
        return out
    }

    static func setPersonalNames(fromPeople people: [String]) {
        let n = names(fromPeople: people)
        namesLock.lock(); _personalNames = n; namesLock.unlock()
    }

    static func terms(from list: [String]) -> [VocabularyTerm] {
        var seen = Set<String>()
        return list.compactMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { return nil }
            let person = personalNames.contains(t)
            return VocabularyTerm(text: t, aliases: builtInAliases[t] ?? [],
                                  commonWord: commonWords.contains(t.lowercased()) || (person && CommonWords.contains(t)),
                                  personName: person)
        }
    }

    // MARK: - Text pass

    struct Rule {
        let regex: NSRegularExpression
        let replacement: String
        let commonWord: Bool
    }

    /// Spoken forms of a term (lowercase), generated from its spelling.
    static func spokenForms(_ term: VocabularyTerm) -> [String] {
        let t = term.text
        var forms = Set(term.aliases.map { $0.lowercased() })
        forms.insert(t.lowercased())
        // "SwiftUI" → "swift ui", "GitHub" → "git hub", "iPhone" stays (lowercase start).
        var split = ""
        let chars = Array(t)
        for (i, c) in chars.enumerated() {
            if i > 0, c.isUppercase, chars[i - 1].isLowercase { split += " " }
            if i > 0, c.isUppercase, i + 1 < chars.count, chars[i + 1].isLowercase, chars[i - 1].isUppercase { split += " " }
            split.append(c)
        }
        forms.insert(split.lowercased())
        // "CAD" → "c a d" (acronyms 2-5 letters).
        if t.count >= 2, t.count <= 5, t.allSatisfy({ $0.isUppercase && $0.isLetter }) {
            forms.insert(t.lowercased().map(String.init).joined(separator: " "))
        }
        // "V5" → "v five"; "3D" → "three d".
        let digitWords = ["0": "zero", "1": "one", "2": "two", "3": "three", "4": "four", "5": "five",
                          "6": "six", "7": "seven", "8": "eight", "9": "nine"]
        if t.contains(where: \.isNumber), t.count <= 6 {
            var spoken: [String] = []
            for c in t.lowercased() {
                if let w = digitWords[String(c)] { spoken.append(w) } else if c.isLetter { spoken.append(String(c)) }
            }
            forms.insert(spoken.joined(separator: " "))
        }
        // Multi-word terms: also the words run together ("grandforks").
        return forms.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
    }

    nonisolated(unsafe) private static var cache: (list: [VocabularyTerm], rules: [Rule])?
    private static let lock = NSLock()

    static func rules(for terms: [VocabularyTerm]) -> [Rule] {
        lock.lock(); defer { lock.unlock() }
        if let c = cache, c.list == terms { return c.rules }
        var out: [Rule] = []
        // Longest terms first, so "VEX V5" wins over a shorter term inside it.
        for term in terms.sorted(by: { $0.text.count > $1.text.count }) {
            let forms = spokenForms(term).map { form -> String in
                // Spaces/hyphens/dots between parts are interchangeable; punctuation is escaped.
                form.split(whereSeparator: { $0 == " " || $0 == "-" })
                    .map { NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined(separator: "[\\s\\-]+")
            }
            let pattern = "(?i)(?<![\\w'’])(?:" + forms.joined(separator: "|") + ")(?![\\w’]|'(?!s\\b))"
            if let re = try? NSRegularExpression(pattern: pattern) {
                out.append(Rule(regex: re, replacement: term.text, commonWord: term.commonWord))
            }
        }
        cache = (terms, out)
        return out
    }

    /// An everyday-word term ("notion") becomes the app name only right after one of these.
    static let appContext: Set<String> = ["in", "into", "on", "onto", "to", "from", "open", "opened", "opening",
                                          "use", "used", "using", "with", "at", "via", "through", "inside", "check"]

    /// Apply the list to `text`. Pure and fast (regexes are cached per list).
    static func apply(_ text: String, terms: [VocabularyTerm] = Vocabulary.terms) -> String {
        guard !terms.isEmpty, !text.isEmpty else { return text }
        var s = text
        for rule in rules(for: terms) {
            let ns = s as NSString
            let matches = rule.regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            var result = ""
            var last = 0
            for m in matches {
                let found = ns.substring(with: m.range)
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                var keep = false
                if rule.commonWord {
                    // "the notion that" / "a scribe" stay everyday words; "in notion" → "in Notion".
                    let before = ns.substring(to: m.range.location)
                    let prev = before.split(whereSeparator: { !$0.isLetter }).last.map { $0.lowercased() } ?? ""
                    if !appContext.contains(prev) { keep = true }
                }
                result += keep ? found : rule.replacement
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            s = result
        }
        return fuzzy(s, terms: terms)
    }

    // MARK: - Near-misses (long single-word terms only)

    /// macOS's word list, to avoid "fixing" real words. Loaded once, lazily (~0.1 s).
    nonisolated(unsafe) private static var dictionary: Set<String>?
    nonisolated(unsafe) static var dictionaryPath = "/usr/share/dict/words"
    static func englishWords() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        if let d = dictionary { return d }
        let text = (try? String(contentsOfFile: dictionaryPath, encoding: .utf8)) ?? ""
        let d = Set(text.split(separator: "\n").map { $0.lowercased() })
        dictionary = d
        return d
    }
    static func preload() { _ = englishWords() }

    static func fuzzy(_ text: String, terms: [VocabularyTerm]) -> String {
        let candidates = terms.filter { !$0.text.contains(" ") && $0.text.count >= 6 && $0.text.allSatisfy(\.isLetter) }
        let shortNames = shortNameCandidates(terms)
        guard !candidates.isEmpty || !shortNames.isEmpty else { return text }
        let dict = englishWords()
        guard !dict.isEmpty else { return text }           // no word list: no guessing
        var out = ""
        var word = ""
        func flush() {
            defer { word = "" }
            guard word.count >= 3 else { out += word; return }
            let lw = word.lowercased()
            if candidates.contains(where: { $0.text == word }) || shortNames.contains(where: { $0.text == word }) { out += word; return }
            if word.count >= 5 && !dict.contains(lw) {
                for t in candidates {
                    let lt = t.text.lowercased()
                    // Same word in another case is the exact pass's job (it knows "the notion" rules).
                    guard lt != lw, lt.first == lw.first, abs(lt.count - lw.count) <= 2 else { continue }
                    let maxD = lt.count >= 9 ? 2 : 1
                    if editDistance(lw, lt, limit: maxD) <= maxD { out += t.text; return }
                }
            }
            if !shortNames.isEmpty, let n = shortNameMatch(word, names: shortNames, dict: dict) { out += n; return }
            out += word
        }
        for ch in text {
            if ch.isLetter { word.append(ch) } else { flush(); out.append(ch) }
        }
        flush()
        return out
    }

    // MARK: - Short names from People
    //
    // The long-term repair above skips words under 5 letters and needs 6+ letter terms, so a short
    // name the speech model misspells stays wrong (scoreboard run 50582180011: "Priya" heard as
    // "Pridaya"). Names from People of 3 to 5 letters get their own repair, by spelling, strict on
    // purpose because a short name is close to many words:
    //  • the heard word is NOT a real English word (word list + inflections) or an everyday word
    //  • same first letter, length from one shorter to two longer than the name
    //  • at most 1 letter off for a 3-4 letter name, 2 for a 5-letter name
    //  • exactly one name is closest: two names equally close → nothing changes
    // It compares spellings, not sounds: a name the model spells with a different first letter
    // ("Shavon" for Siobhan) is not caught.

    static func shortNameCandidates(_ terms: [VocabularyTerm]) -> [VocabularyTerm] {
        terms.filter { $0.personName && (3...5).contains($0.text.count) && $0.text.allSatisfy(\.isLetter) }
    }

    static func shortNameMatch(_ heard: String, names: [VocabularyTerm], dict: Set<String>) -> String? {
        let lw = heard.lowercased()
        guard heard.count >= 3, !isEnglishWord(heard, dict: dict), !CommonWords.contains(lw) else { return nil }
        var best: (d: Int, name: String)?
        var tie = false
        for t in names {
            let ln = t.text.lowercased()
            guard ln != lw, ln.first == lw.first, lw.count >= ln.count - 1, lw.count <= ln.count + 2 else { continue }
            let limit = ln.count >= 5 ? 2 : 1
            let d = editDistance(lw, ln, limit: limit)
            guard d <= limit else { continue }
            if let b = best {
                if d < b.d { best = (d, t.text); tie = false } else if d == b.d && b.name != t.text { tie = true }
            } else {
                best = (d, t.text)
            }
        }
        return tie ? nil : best?.name
    }

    // MARK: - Guard for the acoustic helper

    /// Terms the acoustic helper may insert: longer than 3 letters/digits. Short acronyms
    /// ("CAD", "VEX", "V5") sound like too many everyday words; the text pass handles them.
    static let acousticMinTermLength = 4
    /// Always on in the app. Only the self-test turns it off, to show what 0.5.21 did.
    nonisolated(unsafe) static var acousticGuard = true
    static func core(_ s: String) -> String { String(s.filter { $0.isLetter || $0.isNumber }) }
    static func acousticTerms(_ terms: [VocabularyTerm]) -> [VocabularyTerm] {
        guard acousticGuard else { return terms }
        return terms.filter { core($0.text).count >= acousticMinTermLength }
    }

    /// Is `word` a real English word (macOS's word list, plus simple inflections and
    /// British spellings the list lacks: "nods", "practise", "colours", "it's")?
    /// With no word list every word counts as English, so the helper can't guess.
    static func isEnglishWord(_ word: String, dict: Set<String>) -> Bool {
        var w = word.lowercased().replacingOccurrences(of: "’", with: "'")
        w = String(w.drop(while: { !$0.isLetter && !$0.isNumber }))
        while let l = w.last, !l.isLetter, !l.isNumber { w.removeLast() }
        guard w.contains(where: \.isLetter) else { return false }
        if dict.isEmpty { return true }
        if dict.contains(w) { return true }
        for c in ["'s", "'re", "'ll", "'ve", "'d", "'m", "n't"] where w.hasSuffix(c) && w.count > c.count + 1 {
            w = String(w.dropLast(c.count)); if dict.contains(w) { return true }
        }
        var stems: [String] = []
        func cut(_ suffix: String, _ adds: [String] = [""]) {
            guard w.hasSuffix(suffix), w.count >= suffix.count + 2 else { return }
            let base = String(w.dropLast(suffix.count))
            for a in adds { stems.append(base + a) }
            // "running" → "run", "nodded" → "nod"
            if let l = base.last, base.count >= 3, base.dropLast().last == l { stems.append(String(base.dropLast())) }
        }
        cut("ies", ["y"]); cut("ied", ["y"]); cut("es"); cut("s")
        cut("ed", ["", "e"]); cut("ing", ["", "e"]); cut("er", ["", "e"]); cut("est", ["", "e"])
        cut("ly"); cut("ness")
        // British spellings: practise → practice / practize, colour → color, centre → center.
        let british: [(String, [String])] = [("ise", ["ice", "ize"]), ("ised", ["ized", "iced", "ize", "ice"]), ("ising", ["izing", "icing", "ize", "ice"]),
                        ("ises", ["izes", "ices", "ize", "ice"]), ("our", ["or"]), ("ours", ["ors", "or"]), ("re", ["er"])]
        for (b, us) in british where w.hasSuffix(b) {
            let base = String(w.dropLast(b.count))
            for u in us { stems.append(base + u) }
        }
        return stems.contains { $0.count >= 2 && dict.contains($0) }
    }

    /// May the acoustic helper replace the heard words `original` with the term `replacement`?
    /// `utterance` = the whole transcript the words came from (for the short-reply rule).
    static func acousticReplacementAllowed(original: String, replacement: String, dict: Set<String>,
                                           terms: [VocabularyTerm] = Vocabulary.terms,
                                           utterance: String? = nil) -> Bool {
        let term = core(replacement).lowercased()
        guard term.count >= acousticMinTermLength else { return false }      // "CAD", "VEX", "V5": text pass only
        let words = splitWords(original)
        guard !words.isEmpty else { return false }
        // Never overwrite another term that was already heard ("Vex V5" → "Xcode").
        let otherTerms = Set(terms.filter { core($0.text).lowercased() != term }
            .flatMap { t in [t.text] + t.aliases.filter { !$0.contains(" ") } }
            .map { core($0).lowercased() }.filter { !$0.isEmpty })
        if words.contains(where: { otherTerms.contains(core($0).lowercased()) }) { return false }
        // The term split into pieces ("Swift UI", "fig ma", "on shade"): a respelling, not a new word.
        let joined = core(words.joined()).lowercased()
        if words.count >= 2 {
            let limit = term.count >= 6 ? 1 : 0
            if editDistance(joined, term, limit: limit) <= limit { return true }
        }
        // voice-test: a single short heard word ("Done", "cute") is never swapped.
        if words.count == 1, core(words[0]).count < 4 { return false }
        // …nor the last word(s) of a short reply ("So cute!" heard as "Sugud." → "Xcode.").
        if let u = utterance, isTailOfShortUtterance(words, utterance: u) { return false }
        // The heard text must be spelled like the term: normalized edit distance ≤ 0.34 and the
        // same first letter or the same consonant skeleton ("OnShade" ≈ "Onshape"; "Sugud" ≠ "Xcode").
        guard similarSpelling(joined, term) else { return false }
        // And something heard isn't a real word ("OnShade"): a word of 3+ letters (no digits)
        // missing from the word list. "cute", "head", "practise", "notion" are real words.
        return words.contains { w in
            let c = core(w)
            return c.count >= 3 && c.allSatisfy(\.isLetter) && !isEnglishWord(w, dict: dict)
        }
    }

    static func splitWords(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "\n" || $0 == "\t" })
            .map(String.init).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
    }

    /// Max normalized edit distance between heard text and term for an acoustic swap.
    static let acousticMaxDistance = 0.34

    /// "onshade" ~ "onshape": edit distance / longer length ≤ 0.34, plus the same first letter or
    /// the same consonant skeleton (vowels dropped, doubled letters merged).
    static func similarSpelling(_ heard: String, _ term: String) -> Bool {
        let a = core(heard).lowercased(), b = core(term).lowercased()
        guard !a.isEmpty, !b.isEmpty else { return false }
        let n = max(a.count, b.count)
        let d = editDistance(a, b, limit: n)
        guard Double(d) / Double(n) <= acousticMaxDistance else { return false }
        return a.first == b.first || consonantSkeleton(a) == consonantSkeleton(b)
    }

    static func consonantSkeleton(_ s: String) -> String {
        var out = ""
        for c in s.lowercased() where c.isLetter && !"aeiouy".contains(c) {
            if out.last != c { out.append(c) }
        }
        return out
    }

    /// The heard words are the end of an utterance of 3 words or fewer.
    static func isTailOfShortUtterance(_ heard: [String], utterance: String) -> Bool {
        let all = splitWords(utterance).map { core($0).lowercased() }
        guard !all.isEmpty, all.count <= 3 else { return false }
        let h = heard.map { core($0).lowercased() }
        return h.count <= all.count && Array(all.suffix(h.count)) == h
    }

    /// Apply only the helper's swaps that pass `acousticReplacementAllowed`.
    /// `original` = the speech model's text, `rescored` = the helper's text with all its swaps,
    /// `replacements` = (heard words, term) for each swap it made.
    static func guardAcoustic(original: String, rescored: String, replacements: [(from: String, to: String)],
                              dict: Set<String>? = nil) -> (text: String, accepted: [(from: String, to: String)], rejected: [(from: String, to: String)]) {
        guard acousticGuard else { return (rescored, replacements, []) }
        let d = dict ?? englishWords()
        var accepted: [(from: String, to: String)] = []
        var rejected: [(from: String, to: String)] = []
        for r in replacements {
            if !r.to.isEmpty, acousticReplacementAllowed(original: r.from, replacement: r.to, dict: d, utterance: original) { accepted.append(r) } else { rejected.append(r) }
        }
        if accepted.isEmpty { return (original, [], rejected) }
        if rejected.isEmpty { return (rescored, accepted, []) }
        // Mixed: redo the accepted swaps on the speech model's own text.
        var s = original
        var cursor = 0
        var kept: [(from: String, to: String)] = []
        for r in accepted {
            let parts = r.from.split(whereSeparator: { $0 == " " || $0 == "-" }).map { core(String($0)) }.filter { !$0.isEmpty }
            guard !parts.isEmpty else { rejected.append(r); continue }
            let pattern = "(?i)(?<![\\p{L}\\p{N}])" + parts.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "[\\s\\-]+") + "(?![\\p{L}\\p{N}])"
            let ns = s as NSString
            guard cursor <= ns.length, let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, range: NSRange(location: cursor, length: ns.length - cursor)) else {
                rejected.append(r); continue
            }
            let to = core(r.to).isEmpty ? r.to : r.to.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            s = ns.replacingCharacters(in: m.range, with: to)
            cursor = m.range.location + (to as NSString).length
            kept.append(r)
        }
        return (s, kept, rejected)
    }

    /// Damerau-Levenshtein (optimal string alignment) with an early exit.
    static func editDistance(_ a: String, _ b: String, limit: Int) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev2 = [Int](repeating: 0, count: y.count + 1)
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + [Int](repeating: 0, count: y.count)
            var rowMin = cur[0]
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                if i > 1, j > 1, x[i - 1] == y[j - 2], x[i - 2] == y[j - 1] { cur[j] = min(cur[j], prev2[j - 2] + 1) }
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > limit { return limit + 1 }
            prev2 = prev
            prev = cur
        }
        return prev[y.count]
    }
}
