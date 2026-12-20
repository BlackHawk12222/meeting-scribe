// SelfTestPersonalWords.swift
// `--suite targeted`: names of people you named join the dictation word list (Vocabulary.personalNames).
// Text only, no audio, no user data:
//   • which words of a name are taken ("Priya Shah" → Priya, Shah; "Al" and "dr." are not)
//   • "priya" in dictated text comes out "Priya"
//   • a name that is also an everyday word ("Will") does not change "I will go"
//   • the Settings switch off → names are not used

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

        defaults.set(false, forKey: Vocabulary.peopleNamesKey)
        if Vocabulary.terms.contains(where: { $0.text == "Priya" }) { fail.append("personal words: names still used with the switch off") }

        log("personal words: \(fail.isEmpty ? "PASS" : "FAIL \(fail)")")
        return (r, fail)
    }
}
