import Foundation

enum RealNoiseBench {
    static let meetings = ["MTG_30884", "MTG_30921"]

    struct Clip {
        let samples: [Float]
        let duration: Double
        let reference: [SelfTest.RefSeg]
    }

    static func fixtureDirectory() -> URL? {
        if let path = SelfTest.argValue("--real-noise-dir") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        guard let path = SelfTest.argValue("--meeting-wav") else { return nil }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            .appendingPathComponent("real-noise", isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    static func load(_ meeting: String, from directory: URL) throws -> Clip {
        let stem = directory.appendingPathComponent(meeting)
        let samples = try SpeechEngine.loadSamples(stem.appendingPathExtension("wav"))
        let duration = Double(samples.count) / Double(NoisyBench.sr)
        let rttm = try String(contentsOf: stem.appendingPathExtension("rttm"), encoding: .utf8)
        let reference = SelfTest.parseRTTM(rttm, limit: duration)
        guard duration > 2, !reference.isEmpty,
              reference.allSatisfy({ $0.start >= 0 && $0.end > $0.start }) else {
            throw NSError(domain: "RealNoiseBench", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unusable audio or reference for \(meeting)",
            ])
        }
        return Clip(samples: samples, duration: duration, reference: reference)
    }

    static func run(directory: URL) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for meeting in meetings {
            let clip = try load(meeting, from: directory)
            let diarized = try await SpeechEngine.shared.diarize(samples: clip.samples)
            let segments = NoisyBench.segs(diarized).compactMap { segment -> NoisyBench.Seg? in
                let start = max(0, segment.start)
                let end = min(clip.duration, segment.end)
                return end > start ? (start, end, segment.label) : nil
            }
            var baseline = NoisyBench.score(ref: clip.reference, hyp: segments, limit: clip.duration)
            baseline["seconds"] = diarized.seconds
            baseline["rtf"] = diarized.seconds / clip.duration
            baseline["clusters"] = diarized.clusters.count
            rows.append([
                "meeting": meeting, "condition": "recorded_room_noise",
                "audio_seconds": clip.duration, "variants": ["baseline": baseline],
            ])
            SelfTest.log("noisy: \(meeting) recorded room noise baseline scored")
        }
        return rows
    }
}
