// Chorus.swift
// The Chorus family at work. For each dictation:
//   while you talk   the head model listens (SceneHead). If the member for what it hears cleans the
//                    sound, cleaning runs right away, a little behind your voice (SoundCleaner).
//   when you let go  the last bit is cleaned, stretches where someone else talked are silenced
//                    (MicProfile), and the speech model gets that sound. Nothing to do: nothing added.
//   afterwards       your profile for this microphone is updated, and if the take was clean, one
//                    practice run follows: the same words are mixed into a noisy scene
//                    (SceneMixer), the speech model reads it at each clean-up strength, and the
//                    member learns which strength gives YOUR voice the fewest wrong words.
// The right answer in practice is what the speech model wrote for the clean sound. The audio lives
// in memory until the run is over; only the counts are saved.

import Foundation

actor Chorus {
    struct Files: Sendable {
        var ear: ChorusNet
        var cleaner: ChorusNet
        var head: SceneHead
        var voice: VoiceRule
        /// Measured before shipping (training/README.md), by condition.
        var shipped: [String: ChorusTally]
        var cleanerState = SoundCleaner.stateSize
    }

    /// What Chorus made of one recording.
    struct Take: Sendable {
        var samples: [Float]
        /// false = exactly the recording; the normal fast path can be used.
        var changed = false
        var condition: String? = nil
        var sure: Float = 0
        var strength: Float = 0
        var others: [Range<Int>] = []
        /// Time it added after release.
        var ms: Double = 0
        /// How your voice sounded, for the mic profile. nil = not clear enough to learn from.
        var voice: [Float]? = nil
        var gapDB: Float = 0
        var summary: String {
            "\(condition ?? "?") sure=\(String(format: "%.2f", sure)) strength=\(strength) others=\(others.count) ms=\(Int(ms.rounded()))"
        }
    }

    private let files: Files
    private let file: URL?
    private(set) var state = ChorusState()

    // The recording in progress.
    private var session: UUID?
    private var audio: [Float] = []
    private var spectrum = Spectrum()
    private var heard = SceneHead.Heard()
    private var earAt = 0
    private var cleaner: SoundCleaner?
    private var cleanAt = 0
    private var pumping = false
    /// Milliseconds per 10 ms of sound, measured.
    private var cost = 2.0

    /// How sure the head must be that a member who cleans is needed.
    static let sureEnough: Float = 0.5
    /// Cleaning that is further behind than this at release is dropped: a fast answer matters more.
    static let longestWait = 350.0
    static let longest = 120 * SceneMixer.rate

    /// false = only listen and learn; the sound is handed back untouched.
    private let apply: @Sendable () -> Bool

    init(files: Files, file: URL?, apply: @escaping @Sendable () -> Bool = { ChorusSettings.apply }) {
        self.apply = apply
        self.files = files
        self.file = file
        if let file, let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(ChorusState.self, from: d) { state = s }
    }

    func strength(_ condition: String) -> Float {
        guard condition != ChorusMember.quiet.rawValue, let base = files.shipped[condition] else { return 0 }
        return ChorusTally.strengths[ChorusTally.best(shipped: base, yours: state.practice[condition] ?? ChorusTally())]
    }

    /// The member that takes this recording. The head knows noise from no noise much better than
    /// which noise, so the members that clean count together: a loud fan it calls half "Steady
    /// noise", half "Outdoors" still gets cleaned, by the likelier of the two.
    func pick(_ a: SceneHead.Answer) -> (member: String, sure: Float, strength: Float) {
        let cleaning = a.shares.filter { strength($0.key) > 0 }, sum = cleaning.values.reduce(0, +)
        guard sum >= Self.sureEnough, let m = cleaning.max(by: { $0.value < $1.value })?.key else { return (a.condition, a.sure, 0) }
        return (m, sum, strength(m))
    }

    // MARK: While you talk

    func start(_ id: UUID) {
        session = id
        audio = []; spectrum = Spectrum(); heard = SceneHead.Heard()
        earAt = 0; cleaner = nil; cleanAt = 0
    }

    func cancel() { session = nil; audio = []; cleaner = nil }

    func feed(_ x: [Float], _ id: UUID) {
        guard session == id, audio.count < Self.longest else { return }
        audio += x
        spectrum.add(x)
        guard !pumping else { return }
        pumping = true
        Task { await pump(id) }
    }

    /// Small steps with a yield in between, so new sound and the release never wait for long.
    private func pump(_ id: UUID) async {
        defer { pumping = false }
        while session == id, (try? step()) == true { await Task.yield() }
    }

    /// One piece for the ear, or 40 ms of cleaning. false = nothing left to do.
    private func step() throws -> Bool {
        if audio.count - earAt >= SceneHead.piece {
            let recent = Array(audio.suffix(5 * SceneMixer.rate))
            let g = 0.1 / max(SceneMixer.voiceLevel(recent), 1e-6)
            heard.add(try files.ear.run(["sound": audio[earAt..<earAt + SceneHead.piece].map { $0 * g }], outputs: ["ear"])[0])
            earAt += SceneHead.every
            if cleaner == nil, apply(), let a = files.head.answer(heard), pick(a).strength > 0 {
                cleaner = SoundCleaner(net: files.cleaner, stateSize: files.cleanerState)
            }
            return true
        }
        if cleaner != nil, audio.count - cleanAt >= SoundCleaner.hop {
            let n = min(4, (audio.count - cleanAt) / SoundCleaner.hop) * SoundCleaner.hop, t = Date()
            try cleaner?.add(Array(audio[cleanAt..<cleanAt + n]))
            cleanAt += n
            cost = 0.9 * cost + 0.1 * Date().timeIntervalSince(t) * 1000 / Double(n / SoundCleaner.hop)
            return true
        }
        return false
    }

    // MARK: When you let go

    /// The sound for the speech model. `samples` is the whole recording.
    func finish(_ samples: [Float], _ id: UUID, mic: String?) -> Take {
        let t = Date()
        var take = Take(samples: samples)
        guard session == id, !samples.isEmpty, samples.count <= Self.longest else { cancel(); return take }
        session = nil
        if samples.count > audio.count { spectrum.add(Array(samples[audio.count...])) }
        audio = samples
        // A short take the ear has not heard yet is left alone: there is no time to be clever.
        while samples.count - earAt >= SceneHead.piece, heard.count < 3, (try? step()) == true, cleaner == nil {}
        var s: Float = 0
        if let a = files.head.answer(heard) { (take.condition, take.sure, s) = pick(a) }
        let looks = VoiceLooks(spectrum)
        take.gapDB = looks.gapDB
        let apply = self.apply()
        if apply, ChorusSettings.others {
            take.others = looks.others(files.voice, profile: mic.flatMap { state.mics[$0] }, total: samples.count)
        }
        if apply, s > 0, var c = cleaner, cleanAt <= samples.count,
           Double((samples.count - cleanAt) / SoundCleaner.hop + 5) * cost <= Self.longestWait,
           (try? c.add(Array(samples[cleanAt...]))) != nil, let clean = try? c.finish(total: samples.count) {
            take.samples = SoundCleaner.mix(samples, clean, strength: s)
            take.strength = s
            take.changed = true
        }
        for r in take.others {
            for i in r where i < take.samples.count { take.samples[i] = 0 }
            take.changed = true
        }
        if take.others.isEmpty, take.gapDB >= 28 { take.voice = looks.here }
        cleaner = nil
        audio = []
        take.ms = Date().timeIntervalSince(t) * 1000
        return take
    }

    // MARK: Afterwards

    /// The dictation is in. `words`: something was recognised.
    func learn(_ take: Take, mic: String?, micName: String, words: Bool) {
        guard words, let c = take.condition else { return }
        state.heard[c, default: 0] += 1
        if take.strength > 0 { state.cleaned += 1 }
        state.othersSkipped += take.others.count
        state.last = .init(condition: c, sure: take.sure, strength: take.strength, date: Date())
        if let mic, let v = take.voice, v.count == 27 {
            var p = state.mics[mic] ?? MicProfile(name: micName, center: v, takes: 0)
            p.name = micName
            p.learn(v)
            state.mics[mic] = p
        }
        save()
    }

    /// A take worth practising with: clean, and one sentence or more. (35 of 40 clean test clips are
    /// over 0.6 "quiet"; no noisy or echoing one is over 0.35.)
    static func canPractise(_ take: Take) -> Bool {
        let s = Double(take.samples.count) / Double(SceneMixer.rate)
        return !take.changed && take.condition == ChorusMember.quiet.rawValue && take.sure >= 0.6 && take.gapDB >= 28 && s >= 3 && s <= 14
    }

    /// One practice run. `read` is the speech model, `free` says whether nobody is dictating.
    /// Returns the member that practised, or nil when it had to stop or the clip was no use.
    @discardableResult
    func practise(_ voice: [Float], seed: UInt64? = nil, read: @Sendable ([Float]) async throws -> String,
                  free: @Sendable () async -> Bool) async -> ChorusMember? {
        // The member with the least practice goes next.
        let m = ChorusMember.practised.min { (state.practice[$0.rawValue]?.runs ?? 0) < (state.practice[$1.rawValue]?.runs ?? 0) }
        guard let m, await free(), let truth = try? await read(voice) else { return nil }
        guard truth.split(separator: " ").count >= 6 else { return nil }
        var r = SceneRandom(seed: seed ?? UInt64.random(in: 0 ... .max))
        var x = voice
        if let s = m.sounds.randomElement(using: &r) {
            guard let sound = SceneMixer.sound(s, count: voice.count, &r) else { return nil }
            x = SceneMixer.add(sound, to: voice, voiceAboveDB: r.range(-5, 3))
        } else {
            x = SceneMixer.room(voice, seconds: r.range(0.7, 1.4), wet: r.range(0.8, 1.4))
        }
        x = SceneMixer.safe(x)
        var c = SoundCleaner(net: files.cleaner, stateSize: files.cleanerState)
        for a in stride(from: 0, to: x.count, by: 3_200) {
            guard await free(), (try? c.add(Array(x[a..<min(a + 3_200, x.count)]))) != nil else { return nil }
            await Task.yield()
        }
        guard let clean = try? c.finish(total: x.count) else { return nil }
        var wrong: [Int] = [], words = 0
        for s in ChorusTally.strengths {
            guard await free(), let text = try? await read(s == 0 ? x : SoundCleaner.mix(x, clean, strength: s)) else { return nil }
            let score = VoiceScoring.score(reference: truth, hypothesis: text)
            words = score.refWords
            // More wrong words than there are words says nothing extra.
            wrong.append(min(score.wordEdits, score.refWords))
        }
        var t = state.practice[m.rawValue] ?? ChorusTally()
        t.words += words
        t.runs += 1
        for i in wrong.indices { t.wrong[i] += wrong[i] }
        state.practice[m.rawValue] = t
        state.lastPractice = Date()
        save()
        return m
    }

    // MARK: Sound lab

    /// What Chorus would do with a mixed sound: the condition it hears and the cleaned version.
    func inspect(_ x: [Float]) async -> (member: String?, sure: Float, strength: Float, cleaned: [Float]) {
        guard let answer = try? files.head.answer(x, ear: files.ear) else { return (nil, 0, 0, x) }
        let (m, sure, s) = pick(answer)
        guard s > 0 else { return (m, sure, 0, x) }
        var c = SoundCleaner(net: files.cleaner, stateSize: files.cleanerState)
        for i in stride(from: 0, to: x.count, by: 3_200) {
            guard (try? c.add(Array(x[i..<min(i + 3_200, x.count)]))) != nil else { return (m, sure, 0, x) }
            await Task.yield()
        }
        guard let clean = try? c.finish(total: x.count) else { return (m, sure, 0, x) }
        return (m, sure, s, SoundCleaner.mix(x, clean, strength: s))
    }

    var shipped: [String: ChorusTally] { files.shipped }
    var headAccuracy: Double { files.head.test_accuracy }

    func forget() {
        state = ChorusState()
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private func save() {
        guard let file, let d = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
    }
}
