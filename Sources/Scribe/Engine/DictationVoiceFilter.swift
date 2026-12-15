import Foundation

enum DictationVoiceFilter {
    typealias Chunk = (start: Int, audio: [Float])

    static func enrollment(enabled: Bool, person: Person?) -> [[Float]]? {
        guard enabled, let person else { return nil }
        let vectors = person.samples.filter(\.isEnrollment).map(\.vector).filter { !$0.isEmpty }
        return vectors.isEmpty ? nil : vectors
    }

    static func rejects(_ embedding: [Float], enrolled: [[Float]]) -> Bool {
        guard let score = similarity(embedding, enrolled: enrolled) else { return false }
        // The naming threshold is 0.40. Leave a margin so ambiguous chunks still reach ASR.
        return score < 0.25
    }

    private static func similarity(_ embedding: [Float], enrolled: [[Float]]) -> Float? {
        guard !embedding.isEmpty, embedding.allSatisfy(\.isFinite),
              embedding.contains(where: { $0 != 0 }),
              !enrolled.isEmpty, enrolled.allSatisfy({ $0.count == embedding.count }) else { return nil }
        let score = VoiceMatcher.score(VoiceMath.normalize(embedding), samples: enrolled, mode: .topK)
        return score.isFinite ? score : nil
    }

    static func filter(_ chunks: [Chunk], samples: [Float], enrolled: [[Float]],
                       crowdFocus: Bool = false,
                       embed: ([Float], [Range<Double>]) async throws -> [[Float]]) async -> [Chunk] {
        if crowdFocus {
            var indices: [Int] = []
            var spans: [Range<Double>] = []
            for i in chunks.indices {
                let p = CrowdFocus.probeSpans(start: chunks[i].start, count: chunks[i].audio.count)
                if p.count == 2 { indices.append(i); spans += p }
                if spans.count >= 24 { break } // bounded latency; later unscored chunks are kept
            }
            guard !spans.isEmpty, let vectors = try? await embed(samples, spans),
                  vectors.count == spans.count else { return chunks }
            var rejected = Set<Int>()
            for (n, i) in indices.enumerated() {
                if CrowdFocus.rejectEvidence([
                    similarity(vectors[n * 2], enrolled: enrolled),
                    similarity(vectors[n * 2 + 1], enrolled: enrolled)
                ]) { rejected.insert(i) }
            }
            return chunks.indices.filter { !rejected.contains($0) }.map { chunks[$0] }
        }
        let candidates = chunks.indices.filter { chunks[$0].audio.count >= 24_000 }
        guard !candidates.isEmpty else { return chunks }
        let spans = candidates.map { i in
            let chunk = chunks[i]
            return Double(chunk.start) / 16_000..<Double(chunk.start + chunk.audio.count) / 16_000
        }
        guard let embeddings = try? await embed(samples, spans),
              embeddings.count == candidates.count else { return chunks }
        let rejected = Set(zip(candidates, embeddings).compactMap { index, vector in
            rejects(vector, enrolled: enrolled) ? index : nil
        })
        return chunks.indices.filter { !rejected.contains($0) }.map { chunks[$0] }
    }
}
