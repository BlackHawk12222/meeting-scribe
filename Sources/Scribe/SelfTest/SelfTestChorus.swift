// SelfTestChorus.swift
// `--suite targeted`: Chorus on the bundled clips, with the real files from Resources/Family.
//   • the head hears a quiet room, a crowd and a fan for what they are
//   • the cleaner brings a noisy voice closer to the clean one and keeps its length and timing
//   • live, in real time: how long the release waits, and that a clean take comes back untouched
//   • someone further away talking in a pause is left out, and nobody is cut from a clean take
//   • one practice run counts words, is saved, and "forget" removes it
// `ChorusCheck` needs no app, so it also runs on Linux while developing.

import Foundation

enum ChorusCheck {
    static func run(files: Chorus.Files, voice full: [Float], other: [Float], folder: URL,
                    read: @escaping @Sendable ([Float]) async throws -> String) async -> ([String: Any], [String]) {
        var r: [String: Any] = [:], fail: [String] = []
        let voice = Array(full.prefix(10 * SceneMixer.rate))
        var rng = SceneRandom(seed: 5)
        func scene(_ s: SceneSound, _ db: Float) -> [Float] {
            SceneMixer.safe(SceneMixer.add(SceneMixer.sound(s, count: voice.count, &rng) ?? voice, to: voice, voiceAboveDB: db))
        }
        let crowd = scene(.crowd, 0), fan = scene(.fan, 0)

        for (name, x) in [("quiet", voice), ("crowd", crowd), ("steady", fan)] {
            let a = try? files.head.answer(x, ear: files.ear)
            r["head_\(name)"] = a.map { "\($0.condition) \(String(format: "%.2f", $0.sure))" } ?? "failed"
            if a?.condition != name { fail.append("chorus: \(name) heard as \(a?.condition ?? "nothing")") }
        }

        // The cleaner gets 10 ms of sound at a time: it has to be faster than that.
        let t0 = Date(), idle = [Float](repeating: 0, count: 320), rest = [Float](repeating: 0, count: files.cleanerState)
        for _ in 0..<100 { _ = try? files.cleaner.run(["sound": idle, "state": rest], outputs: ["clean", "next"]) }
        let per = Date().timeIntervalSince(t0) * 10
        r["cleaner_ms_per_10ms"] = per
        if per > 9 { fail.append("chorus: cleaning 10 ms of sound takes \(per) ms") }

        // Closer to the clean voice, by how much of the sound is not the voice.
        func off(_ x: [Float]) -> Float {
            let vv = voice.reduce(0) { $0 + $1 * $1 }, g = zip(voice, x).reduce(0) { $0 + $1.0 * $1.1 } / vv
            return 10 * log10(vv * g * g / zip(voice, x).reduce(0) { $0 + ($1.1 - g * $1.0) * ($1.1 - g * $1.0) })
        }
        var c = SoundCleaner(net: files.cleaner, stateSize: files.cleanerState)
        if (try? c.add(fan)) != nil, let y = try? c.finish(total: fan.count) {
            r["clean_db"] = ["before": off(fan), "after": off(y)]
            if y.count != fan.count || off(y) < off(fan) + 3 { fail.append("chorus: cleaning a fan gave \(off(fan)) → \(off(y)) dB") }
        } else { fail.append("chorus: the cleaner did not run") }

        let file = folder.appendingPathComponent("chorus.json")
        let chorus = Chorus(files: files, file: file, apply: { true })
        func live(_ x: [Float], _ chorus: Chorus) async -> Chorus.Take {
            let id = UUID()
            await chorus.start(id)
            for a in stride(from: 0, to: x.count, by: 1_600) {
                await chorus.feed(Array(x[a..<min(a + 1_600, x.count)]), id)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return await chorus.finish(x, id, mic: "test")
        }
        let quietTake = await live(voice, chorus), crowdTake = await live(crowd, chorus)
        r["live_quiet"] = quietTake.summary
        r["live_crowd"] = crowdTake.summary
        if quietTake.changed || quietTake.samples != voice { fail.append("chorus: a clean take was changed (\(quietTake.summary))") }
        if crowdTake.samples.count != crowd.count { fail.append("chorus: the crowd take changed length") }
        if crowdTake.strength == 0 { fail.append("chorus: the crowd take was not cleaned (\(crowdTake.summary))") }

        // The other voice, further away, in the middle of a pause.
        let far = SceneMixer.room(Array(other.prefix(3 * SceneMixer.rate)), seconds: 0.6, wet: 1)
        let g = SceneMixer.voiceLevel(voice) / max(SceneMixer.voiceLevel(far), 1e-6) * pow(10, -12 / 20)
        let half = voice.count / 2, talk = Array(voice[..<half]) + far.map { $0 * g } + Array(voice[half...])
        // It has to know you first: nothing is left out before the third clear take.
        for _ in 0..<2 { await chorus.learn(quietTake, mic: "test", micName: "Test mic", words: true) }
        let looks = VoiceLooks(Spectrum(talk)), early = await chorus.state.mics["test"]
        if early?.takes != 2 { fail.append("chorus: \(early?.takes ?? 0) takes learned on the mic, wanted 2") }
        if !looks.others(files.voice, profile: early, total: talk.count).isEmpty { fail.append("chorus: left someone out before knowing you") }
        await chorus.learn(quietTake, mic: "test", micName: "Test mic", words: true)
        let mine = await chorus.state.mics["test"]
        if !VoiceLooks(Spectrum(voice)).others(files.voice, profile: mine, total: voice.count).isEmpty { fail.append("chorus: you were left out of your own take") }
        let cut = looks.others(files.voice, profile: mine, total: talk.count)
        let inFar = cut.reduce(0) { $0 + $1.clamped(to: half..<(half + far.count)).count }, total = cut.reduce(0) { $0 + $1.count }
        r["other_voice"] = ["left_out_seconds": Double(inFar) / 16_000, "of": Double(far.count) / 16_000, "yours_lost_seconds": Double(total - inFar) / 16_000]
        if inFar * 2 < far.count { fail.append("chorus: only \(inFar / 16) of \(far.count / 16) ms of another voice left out") }
        if total - inFar > 16_000 { fail.append("chorus: \((total - inFar) / 16) ms of your own voice left out") }

        // Only training (how it ships): it knows you by now, and still hands every sound back untouched.
        let trainer = Chorus(files: files, file: file, apply: { false })
        for (name, x) in [("crowd", crowd), ("other voice", talk)] {
            let take = await live(x, trainer)
            if take.changed || take.samples != x || take.condition == nil { fail.append("chorus: while only training it changed the \(name) take (\(take.summary))") }
        }

        let t = Date()
        let m = await chorus.practise(voice, seed: 11, read: read, free: { true })
        let s = await chorus.state
        r["practice"] = ["member": m?.rawValue ?? "none", "seconds": Date().timeIntervalSince(t),
                         "words": s.practice[m?.rawValue ?? ""]?.words ?? 0, "wrong": s.practice[m?.rawValue ?? ""]?.wrong ?? []]
        if m == nil { fail.append("chorus: the practice run stopped") }
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(ChorusState.self, from: $0) }
        if saved != s || s.mics["test"]?.takes != 3 { fail.append("chorus: what it learned was not saved") }
        await chorus.forget()
        if FileManager.default.fileExists(atPath: file.path) { fail.append("chorus: forget left chorus.json behind") }
        return (r, fail)
    }
}
