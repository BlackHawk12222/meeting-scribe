import Foundation

enum SelfTest093 {
    static func run() -> ([String: Bool], [String]) {
        // Deterministic fake device timeline. No Core Audio or personally enrolled voices needed.
        var checks: [String: Bool] = [:]
        struct FakeMicBackend {
            var devices: Set<String>
            var active: Set<String>
            var retry = MeetingMicRetry()
            mutating func reconcile(_ now: Double, changed: Bool = false) {
                active = Set(active.filter { name in
                    MeetingMicRoutePlanner.available([0], count: devices.contains(name) ? 1 : 0,
                                                     toleratesMissing: true).contains(0)
                })
                if changed { active.remove("wireless") }
                if devices.contains("wireless"), !active.contains("wireless"), retry.consume(at: now) {
                    active.insert("wireless")
                }
            }
        }
        var fake = FakeMicBackend(devices: ["room"], active: ["room", "wireless"])
        fake.reconcile(0)
        checks["missing_mic_start"] = fake.active == ["room"] && fake.retry.attempts == 0
        checks["use_available_stereo_channel_in_mono_mode"] =
            MeetingMicRoutePlanner.available([0, 1], count: 1, toleratesMissing: true) == [0] &&
            MeetingMicRoutePlanner.available([0, 1], count: 1, toleratesMissing: false).isEmpty
        fake.devices.insert("wireless")
        fake.reconcile(1)
        checks["disconnect_reconnect"] = fake.active == ["room", "wireless"] && fake.retry.attempts == 1
        fake.reconcile(2, changed: true)
        fake.reconcile(4, changed: true)
        fake.reconcile(8, changed: true)
        checks["format_change_retry_cap"] = fake.active == ["room"] && fake.retry.attempts == 3
        let gap = MeetingMicTimeline.adjustment(cursor: 32_000, hostStart: 80_000, frameCount: 1_600, resumed: true)
        checks["host_clock_gap"] = gap.gap == 48_000 && gap.frames == 1_600
        func drift(_ ppm: Double) -> Int64 {
            var cursor: Int64 = 0, start: Int64 = 0
            for tick in 0..<36_000 {
                start = Int64((Double(tick * 1_600) * (1 + ppm / 1_000_000)).rounded())
                let a = MeetingMicTimeline.adjustment(cursor: cursor, hostStart: start, frameCount: 1_600, resumed: false)
                cursor += Int64(a.frames) + a.gap
            }
            return abs(cursor - 1_600 - start)
        }
        checks["one_hour_drift_under_50ms"] = drift(250) < 800 && drift(-250) < 800
        let words: [MeetingMicWords.Candidate] = [
            .init(start: 1, end: 1.3, text: "Build", route: 0, strength: 0.8, fromRoom: false),
            .init(start: 1.02, end: 1.27, text: "build!", route: 1, strength: 0.2, fromRoom: false),
            .init(start: 1.04, end: 1.31, text: "Build", route: 2, strength: 0.9, fromRoom: true),
            .init(start: 1.06, end: 1.35, text: "Friday", route: 1, strength: 0.8, fromRoom: false),
            .init(start: 4, end: 4.4, text: "Build", route: 2, strength: 0.9, fromRoom: true),
        ]
        checks["bleed_preserves_distinct_speech"] = MeetingMicWords.keep(words) == [0, 3, 4]
        let failures = checks.keys.sorted().filter { checks[$0] != true }.map { "v093 \($0)" }
        for key in checks.keys.sorted() { print("v093 \(key): \(checks[key] == true ? "PASS" : "FAIL")") }
        return (checks, failures)
    }

    @MainActor static func checkSwappedVoices() -> Bool {
        var a = Person(name: "Speaker A")
        var b = Person(name: "Speaker B")
        a.samples = [.init(vector: [1, 0], meetingID: nil, clusterKey: nil, addedAt: Date())]
        b.samples = [.init(vector: [0, 1], meetingID: nil, clusterKey: nil, addedAt: Date())]
        return MeetingMicVoiceMap.best([0, 1], people: [a, b])?.0.id == b.id &&
            MeetingMicVoiceMap.best([1, 0], people: [a, b])?.0.id == a.id &&
            MeetingMicVoiceMap.best([0.707, 0.707], people: [a, b]) == nil
    }
}
