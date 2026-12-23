// SelfTestPersonalWords.swift
// `--suite targeted`: names of people you named join the dictation word list (Vocabulary.personalNames).
// Text only, no audio, no user data:
//   • which words of a name are taken ("Priya Shah" → Priya, Shah; "Al" and "dr." are not)
//   • "priya" in dictated text comes out "Priya"
//   • a name that is also an everyday word ("Will") does not change "I will go"
//   • the Settings switch off → names are not used
//   • short names misspelled by the speech model are fixed ("Pridaya" → "Priya", scoreboard
//     run 50582180011), but real words ("pride", "prior") and a tie between two names are not

import Foundation

extension SelfTest {
    static func personalWordsTest() -> ([String: Any], [String]) {
        var fail: [String] = []
        var r: [String: Any] = [:]
        let before = Vocabulary.personalNames
        let defaults = UserDefaults.standard
        let savedSwitch = defaults.object(forKey: Vocabulary.peopleNamesKey)
        defer {
            Vocabulary.setPersonalNames(fromPeople: before)
            if let s = savedSwitch { defaults.set(s, forKey: Vocabulary.peopleNamesKey) } else { defaults.removeObject(forKey: Vocabulary.peopleNamesKey) }
        }

        let taken = Vocabulary.names(fromPeople: ["Priya Shah", "Al", "dr. Kenji", "Siobhan O'Neill", "priya shah"])
        r["names_taken"] = taken
        if taken != ["Priya", "Shah", "Kenji", "Siobhan", "O'Neill"] { fail.append("personal words: names taken \(taken)") }

        defaults.set(true, forKey: Vocabulary.peopleNamesKey)
        Vocabulary.setPersonalNames(fromPeople: ["Priya Shah", "Will Turner"])
        let fixed = Vocabulary.apply("i talked to priya about the plan", terms: Vocabulary.terms)
        r["priya"] = fixed
        if !fixed.contains("Priya") { fail.append("personal words: \"priya\" not spelled as the person's name: \(fixed)") }
        let will = Vocabulary.apply("i will go tomorrow", terms: Vocabulary.terms)
        r["will"] = will
        if will.contains("Will") { fail.append("personal words: everyday word \"will\" was capitalized: \(will)") }

        // Short names: close spellings that aren't real words become the name.
        Vocabulary.setPersonalNames(fromPeople: ["Priya Shah", "Kenji Sato", "Kenzo Ito"])
        let shortCases: [(String, String)] = [
            ("share it with Pridaya.", "share it with Priya."),
            ("ask Priyya first", "ask Priya first"),            // ("Pria" is in the Mac word list: left alone)
            ("I take pride in it", "I take pride in it"),       // real word
            ("the prior plan", "the prior plan"),               // real word
            ("Kenjo said yes", "Kenjo said yes"),               // as close to Kenji as to Kenzo
            ("ask Kenjii today", "ask Kenji today"),
        ]
        var shortOut: [String] = []
        for (heard, want) in shortCases {
            let got = Vocabulary.apply(heard, terms: Vocabulary.terms)
            shortOut.append(got)
            if got != want { fail.append("personal words: short name \"\(heard)\" → \"\(got)\", wanted \"\(want)\"") }
        }
        r["short_names"] = shortOut
        Vocabulary.setPersonalNames(fromPeople: [])
        let noPeople = Vocabulary.apply("share it with Pridaya.", terms: Vocabulary.terms)
        r["short_no_people"] = noPeople
        if noPeople.contains("Priya") { fail.append("personal words: \"Priya\" inserted with no such person") }
        Vocabulary.setPersonalNames(fromPeople: ["Priya Shah", "Will Turner"])

        defaults.set(false, forKey: Vocabulary.peopleNamesKey)
        if Vocabulary.apply("share it with Pridaya.", terms: Vocabulary.terms).contains("Priya") {
            fail.append("personal words: short name fixed with the switch off")
        }
        if Vocabulary.terms.contains(where: { $0.text == "Priya" }) { fail.append("personal words: names still used with the switch off") }

        log("personal words: \(fail.isEmpty ? "PASS" : "FAIL \(fail)")")
        return (r, fail)
    }
}
