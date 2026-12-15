import Foundation

struct MeetingMicGap: Codable, Hashable, Sendable {
    let start: Double
    let end: Double

    func contains(_ time: Double) -> Bool { start <= time && time < end }
}

struct MeetingMicRetry {
    private(set) var attempts = 0
    private var next = -Double.infinity

    mutating func consume(at instant: Double) -> Bool {
        guard instant >= next, attempts < 3 else { return false }
        attempts += 1
        next = instant + Double(1 << (attempts - 1))
        return true
    }
}

enum MeetingMicRoutePlanner {
    static func available(_ selected: [Int], count: Int, toleratesMissing: Bool) -> Set<Int> {
        let valid = Set(selected.filter { $0 >= 0 && $0 < count })
        return toleratesMissing || valid.count == selected.count ? valid : []
    }
}

enum MeetingMicTimeline {
    static func adjustment(cursor: Int64, hostStart: Int64, frameCount: Int,
                           resumed: Bool) -> (gap: Int64, frames: Int) {
        let difference = hostStart - cursor
        if difference > (cursor == 0 || resumed ? 0 : 1_600) {
            return (difference, frameCount)
        }
        // Nudge length at every buffer, not by dropping chunks or adding silence for clock drift.
        // Slow feedback rejects timestamp/converter jitter. Limit any change to 0.5% of a buffer.
        let limit = Int64(max(1, frameCount / 200))
        let correction = min(limit, max(-limit, difference / 16))
        return (0, max(1, frameCount + Int(correction)))
    }
}

enum MeetingMicWords {
    // Punctuation/case is not evidence that two captures are different.
    static func token(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    struct Candidate {
        let start: Double
        let end: Double
        let text: String
        let route: Int
        let strength: Float
        let fromRoom: Bool
    }

    private struct Bucket: Hashable { let token: String; let time: Int }

    static func keep(_ words: [Candidate]) -> Set<Int> {
        let ordered = words.indices.sorted {
            let a = words[$0], b = words[$1]
            if a.fromRoom != b.fromRoom { return !a.fromRoom }
            if a.strength != b.strength { return a.strength > b.strength }
            return $0 < $1
        }
        var bins: [Bucket: [Int]] = [:], kept = Set<Int>()
        for i in ordered {
            let a = words[i], token = token(a.text), time = Int((a.start * 4).rounded(.down))
            let duplicate = !token.isEmpty && ((time - 1)...(time + 1)).contains { slot in
                bins[Bucket(token: token, time: slot), default: []].contains { j in
                    let b = words[j]
                    return a.route != b.route && abs(a.start - b.start) <= 0.18 &&
                        min(a.end, b.end) - max(a.start, b.start) >= 0.025
                }
            }
            guard !duplicate else { continue }
            kept.insert(i)
            bins[Bucket(token: token, time: time), default: []].append(i)
        }
        return kept
    }
}

enum MeetingMicRoomCoverage {
    /// Nil means no usable dedicated track: retain the room word.
    /// An empty array means the named dedicated track is continuous.
    static func keepsWord(at time: Double, assignedTrackGaps: [MeetingMicGap]?) -> Bool {
        guard let assignedTrackGaps else { return true }
        return assignedTrackGaps.contains { $0.contains(time) }
    }
}

struct MeetingMicLabels {
    private(set) var current: [String: String] = [:]
    private var beforeUpdate: [String: String] = [:]

    mutating func apply(original: [String: String], matches: [String: String]) {
        beforeUpdate = original
        current = matches
    }

    mutating func undo() { current = beforeUpdate }
}
