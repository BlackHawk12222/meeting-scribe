import Foundation

@MainActor
enum MeetingMicVoiceMap {
    static func resolve(_ tracks: [(MeetingMicAssignment, [Float])], people: [Person]) async -> [String: String] {
        guard !people.isEmpty else { return [:] }
        var candidates: [(String, Person, Float)] = []
        for (route, samples) in tracks where !Task.isCancelled {
            guard let p = await confidentSpeaker(samples, people: people) else { continue }
            candidates.append((route.id, p.0, p.1))
        }
        return uniqueLabels(candidates)
    }

    static func uniqueLabels(_ candidates: [(String, Person, Float)]) -> [String: String] {
        var result: [String: String] = [:], used = Set<UUID>()
        for (id, person, _) in candidates.sorted(by: { $0.2 > $1.2 }) where !used.contains(person.id) {
            used.insert(person.id)
            result[id] = person.name
        }
        return result
    }

    static func confidentSpeaker(_ samples: [Float], people: [Person]) async -> (Person, Float)? {
        guard samples.count >= 24_000, !people.isEmpty, !Task.isCancelled else { return nil }
        guard let ranges = try? await SpeechEngine.shared.speechRanges(samples) else { return nil }
        let spans = ranges.filter { $0.count >= 24_000 }.sorted { $0.count > $1.count }.prefix(3).map {
            let a = Double($0.lowerBound) / 16_000
            return a..<min(a + 6, Double($0.upperBound) / 16_000)
        }
        guard !spans.isEmpty, let vectors = try? await SpeechEngine.shared.embedSpans(samples: samples, spans: spans),
              !vectors.isEmpty else { return nil }
        return best(VoiceMath.mean(vectors), people: people)
    }

    static func best(_ vector: [Float], people: [Person]) -> (Person, Float)? {
        let ranked = people.filter { !$0.samples.isEmpty }.map { ($0, VoiceMatcher.score(vector, person: $0)) }
            .sorted { $0.1 > $1.1 }
        guard let first = ranked.first, first.1 >= max(0.65, VoiceMatcher.autoMatchThreshold),
              ranked.count == 1 || first.1 - ranked[1].1 >= 0.12 else { return nil }
        return first
    }
}
