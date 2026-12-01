import Foundation

enum SelfTest080 {
    static func run() -> ([String: Any], [String]) {
        guard let directory = RealNoiseBench.fixtureDirectory() else {
            return (["real_noise_fixtures": "skipped (pass --real-noise-dir)"], [])
        }
        var checks: [String: Bool] = [:]
        var failures: [String] = []
        let expectedSpeakers = ["MTG_30884": 6, "MTG_30921": 5]
        for meeting in RealNoiseBench.meetings {
            do {
                let clip = try RealNoiseBench.load(meeting, from: directory)
                let speakers = Set(clip.reference.map(\.speaker))
                let valid = clip.samples.count == 60 * NoisyBench.sr
                    && speakers.count == expectedSpeakers[meeting]
                    && speakers.allSatisfy { $0.range(of: "^speaker[0-9]{2}$", options: .regularExpression) != nil }
                checks[meeting] = valid
                if !valid { failures.append("Unexpected audio length or reference labels for \(meeting)") }
            } catch {
                checks[meeting] = false
                failures.append("Cannot load real-noise fixture \(meeting): \(error.localizedDescription)")
            }
        }
        return (["real_noise_fixtures": checks], failures)
    }
}
