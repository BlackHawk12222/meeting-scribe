// ChorusState.swift
// The Chorus family and what it has learned on this Mac (chorus.json: numbers only, no audio, no words).

import Foundation

/// One member per condition. The head model (SceneHead) picks which one handles a dictation.
/// Today every member is the same speech model with its own sound clean-up; a member with its own
/// trained speech model (training/README.md) would slot in here.
enum ChorusMember: String, CaseIterable, Identifiable, Codable, Sendable {
    case quiet, wind, outdoors, crowd, steady, echo
    var id: String { rawValue }

    var title: String {
        switch self {
        case .quiet: return "Quiet"
        case .wind: return "Wind"
        case .outdoors: return "Outdoors"
        case .crowd: return "Crowd"
        case .steady: return "Steady noise"
        case .echo: return "Echo"
        }
    }
    var detail: String {
        switch self {
        case .quiet: return "A calm room"
        case .wind: return "Wind on the microphone"
        case .outdoors: return "Birds, traffic, the street"
        case .crowd: return "Other people talking"
        case .steady: return "Fans, rain, engines"
        case .echo: return "Big or empty rooms"
        }
    }
    var icon: String {
        switch self {
        case .quiet: return "moon.stars"
        case .wind: return "wind"
        case .outdoors: return "tree"
        case .crowd: return "person.3"
        case .steady: return "fan"
        case .echo: return "building.columns"
        }
    }
    /// What a practice run mixes in.
    var sounds: [SceneSound] {
        switch self {
        case .quiet, .echo: return []
        case .wind: return [.wind]
        case .outdoors: return [.birds, .traffic]
        case .crowd: return [.crowd]
        case .steady: return [.fan, .rain]
        }
    }
    static let practised: [ChorusMember] = [.crowd, .steady, .outdoors, .wind, .echo]
}

/// Wrong words at each clean-up strength.
struct ChorusTally: Codable, Sendable, Equatable {
    /// How much of the cleaned sound is mixed in.
    static let strengths: [Float] = [0, 0.6, 0.8]
    var words = 0
    var wrong = [Int](repeating: 0, count: strengths.count)
    var runs = 0

    /// The strength with the fewest wrong words, counting the shipped measurements as
    /// `trust` words of practice so one odd run can't flip it. Cleaning has to win clearly: the
    /// same clips saved twice, with a rounding difference nobody can hear, scored 0.7 points apart.
    static let clearWin = 0.015
    static func best(shipped: ChorusTally, yours: ChorusTally, trust: Double = 300) -> Int {
        let k = shipped.words > 0 ? trust / Double(shipped.words) : 0
        let score = strengths.indices.map { (Double(shipped.wrong[$0]) * k + Double(yours.wrong[$0])) / (trust + Double(yours.words)) }
        let k0 = score.indices.min { score[$0] + 1e-9 < score[$1] } ?? 0
        return score[k0] < score[0] - clearWin ? k0 : 0
    }
    func rate(_ i: Int) -> Double { words == 0 ? 0 : Double(wrong[i]) / Double(words) }
}

struct ChorusState: Codable, Sendable, Equatable {
    var version = 1
    /// Dictations by condition.
    var heard: [String: Int] = [:]
    var practice: [String: ChorusTally] = [:]
    /// By microphone UID.
    var mics: [String: MicProfile] = [:]
    /// Dictations whose sound was cleaned, and stretches of other people left out.
    var cleaned = 0
    var othersSkipped = 0
    var last: Last? = nil
    var lastPractice: Date? = nil

    struct Last: Codable, Sendable, Equatable {
        var condition: String
        var sure: Float
        var strength: Float
        var date: Date
    }
    var practiceRuns: Int { practice.values.reduce(0) { $0 + $1.runs } }
    /// All practice in noise together: wrong words without and with the member's clean-up.
    func overall(shipped: [String: ChorusTally]) -> (before: Double, after: Double, words: Int)? {
        var words = 0, before = 0, after = 0
        for (k, t) in practice {
            words += t.words
            before += t.wrong[0]
            after += t.wrong[ChorusTally.best(shipped: shipped[k] ?? ChorusTally(), yours: t)]
        }
        guard words > 0 else { return nil }
        return (Double(before) / Double(words), Double(after) / Double(words), words)
    }
}

enum ChorusSettings {
    /// Off until you turn it on: Chorus trains, and dictation gets the sound exactly as recorded.
    static let applyKey = "chorusApply"
    static var apply: Bool { UserDefaults.standard.bool(forKey: applyKey) }
    /// The old "Use Chorus" switch (0.9.5.0). Someone who turned it off gets no training either.
    static let onKey = "chorusOn", practiceKey = "chorusPractice", othersKey = "chorusOthers"
    static var on: Bool { UserDefaults.standard.object(forKey: onKey) as? Bool ?? true }
    static var practice: Bool { UserDefaults.standard.object(forKey: practiceKey) as? Bool ?? on }
    static var others: Bool { UserDefaults.standard.object(forKey: othersKey) as? Bool ?? true }
}
