// WordsFirst.swift (0.8)
// "Words first" for meetings: the speech model hears the whole recording, so its word timestamps
// are a second speech detector. In noise the diarizer's own speech detection misses a lot of
// speech (BENCHMARKS.md §I: missed speech was the largest part of DER everywhere). Words that
// fall outside every diarizer turn become new short turns, given to the nearest speaker in time,
// or to the speaker whose voice they clearly match when the run is long enough to embed.
//
// Pure functions + one async helper; no state. Measured in the noisy suite (variant "words_first").

import Foundation
import FluidAudio

enum WordsFirst {
    struct Options: Sendable {
        /// Words closer than this (seconds) form one run.
        var maxGap = 0.40
        /// Added on each side of a run (word timestamps are tight).
        var pad = 0.12
        /// Runs shorter than this after padding are ignored.
        var minRun = 0.20
        /// Runs this long (seconds) are embedded and may go to the best-matching voice.
        var embedMin = 1.0
        /// The best voice must beat the nearest-in-time speaker by this much (cosine).
        var embedMargin: Float = 0.08
        /// Skip runs whose words are all less sure than this (likely noise heard as words). 0 = keep all.
        var minConfidence: Float = 0
        /// A run needs at least this many words.
        var minWords = 1
        /// A word counts for at most this long (a last piece can stretch over a pause).
        var maxWordSeconds = Double.infinity
        static let standard = Options()
        /// Fewer false alarms: no padding, tighter gaps, 2+ words, words capped at 0.6 s.
        static let tight = Options(maxGap: 0.25, pad: 0, minRun: 0.2, minWords: 2, maxWordSeconds: 0.6)
        /// What the app uses when the setting is on: tight + voice embeddings (best of the measured
        /// variants on the recorded noisy clips, BENCHMARKS.md §L).
        static let app = tight
    }

    /// 0.8.0 Settings switch (on/off). Read once to carry an "on" over to the 0.8.1 mode.
    static let enabledKey = "meetingWordsFirst"
    static let enabledByDefault = false

    /// 0.8.1 Settings › Meetings › "Catch more speech in noisy rooms": Auto / On / Off.
    /// Auto = only when the recording itself measures loud (RoomNoise, BENCHMARKS §N).
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case auto, on, off
        var id: String { rawValue }
        var title: String {
            switch self { case .auto: return "Auto"; case .on: return "On"; case .off: return "Off" }
        }
    }
    static let modeKey = "meetingWordsFirstMode"
    static let defaultMode = Mode.auto
    static func mode(_ d: UserDefaults = .standard) -> Mode {
        if let raw = d.string(forKey: modeKey), let m = Mode(rawValue: raw) { return m }
        // 0.8.0 had an on/off switch, off by default: "on" stays on; everything else becomes Auto.
        if d.object(forKey: enabledKey) as? Bool == true { return .on }
        return defaultMode
    }

    /// Whether to fill words in for this recording, and why (for scribe.log).
    static func decide(mode: Mode, noise: RoomNoise?) -> (on: Bool, why: String) {
        switch mode {
        case .on: return (true, "on")
        case .off: return (false, "off")
        case .auto:
            guard let n = noise else { return (false, "auto: too little audio to measure") }
            let detail = String(format: "floor %.0f dBFS, speech %.0f dBFS, spread %.1f dB (loud below %.0f)",
                                Double(n.floorDB), Double(n.speechDB), Double(n.spreadDB), Double(RoomNoise.loudSpreadDB))
            return (n.isLoud, "auto: \(n.isLoud ? "loud" : "not loud"), \(detail)")
        }
    }

    /// The app's decision for one recording (samples = the meeting audio, 16 kHz).
    static func enabled(for samples: [Float], defaults: UserDefaults = .standard) -> Bool {
        let m = mode(defaults)
        let d = decide(mode: m, noise: m == .auto ? RoomNoise.estimate(samples) : nil)
        AppLog.log("meeting: words first \(d.on ? "used" : "not used") (\(d.why))")
        return d.on
    }

    /// A run of words the diarizer did not cover: where it is (before trimming against turns) and
    /// how sure the recognizer was about its words.
    struct Run: Equatable, Sendable {
        var start: Double
        var end: Double
        var words: Int
        var bestConfidence: Float
    }

    static func covered(_ t: Double, _ segments: [(Double, Double)]) -> Bool {
        segments.contains { $0.0 - 0.02 <= t && t <= $0.1 + 0.02 }
    }

    /// Runs of words whose middle lies outside every turn.
    static func uncoveredRuns(words: [Word], turns: [(Double, Double)], audioSeconds: Double,
                              options: Options = .standard) -> [Run] {
        var runs: [Run] = []
        var current: Run?
        var lastEnd = -Double.infinity
        for raw in words.sorted(by: { $0.start < $1.start }) where raw.end >= raw.start {
            var w = raw
            w.end = min(w.end, w.start + options.maxWordSeconds)
            let mid = (w.start + w.end) / 2
            if covered(mid, turns) {
                if let c = current { runs.append(c); current = nil }
                continue
            }
            let conf = w.confidence ?? 1
            if var c = current, w.start - lastEnd <= options.maxGap {
                c.end = w.end; c.words += 1; c.bestConfidence = max(c.bestConfidence, conf)
                current = c
            } else {
                if let c = current { runs.append(c) }
                current = Run(start: w.start, end: w.end, words: 1, bestConfidence: conf)
            }
            lastEnd = w.end
        }
        if let c = current { runs.append(c) }
        return runs.compactMap { r in
            guard r.bestConfidence >= options.minConfidence, r.words >= options.minWords else { return nil }
            let a = max(0, r.start - options.pad), b = min(audioSeconds, r.end + options.pad)
            return b - a >= options.minRun ? Run(start: a, end: b, words: r.words, bestConfidence: r.bestConfidence) : nil
        }
    }

    /// `range` minus every turn: the pieces no one is speaking in yet.
    static func subtract(_ range: (Double, Double), _ turns: [(Double, Double)]) -> [(Double, Double)] {
        var pieces = [range]
        for t in turns {
            pieces = pieces.flatMap { p -> [(Double, Double)] in
                if t.1 <= p.0 || t.0 >= p.1 { return [p] }
                var out: [(Double, Double)] = []
                if t.0 > p.0 { out.append((p.0, t.0)) }
                if t.1 < p.1 { out.append((t.1, p.1)) }
                return out
            }
        }
        return pieces.filter { $0.1 - $0.0 >= 0.05 }
    }

    /// The speaker of the closest turn in time (ties: the earlier turn).
    static func nearestSpeaker(_ a: Double, _ b: Double, segments: [(start: Double, end: Double, label: String)]) -> String? {
        func gap(_ s: (start: Double, end: Double, label: String)) -> Double { max(s.start - b, a - s.end, 0) }
        return segments.min { gap($0) < gap($1) }?.label
    }

    /// The extra turns, labeled. `runEmbeddings` (optional): normalized voice embeddings of the
    /// long runs, by run index; `centroids` are the speakers' average voices.
    static func extraTurns(words: [Word], segments: [(start: Double, end: Double, label: String)],
                           audioSeconds: Double, centroids: [String: [Float]] = [:],
                           runEmbeddings: [Int: [Float]] = [:],
                           options: Options = .standard) -> [(start: Double, end: Double, label: String)] {
        guard !segments.isEmpty else { return [] }
        let turns = segments.map { ($0.start, $0.end) }
        let runs = uncoveredRuns(words: words, turns: turns, audioSeconds: audioSeconds, options: options)
        var out: [(start: Double, end: Double, label: String)] = []
        for (i, r) in runs.enumerated() {
            guard var who = nearestSpeaker(r.start, r.end, segments: segments) else { continue }
            if let e = runEmbeddings[i], !e.isEmpty, let near = centroids[who] {
                let nearScore = VoiceMath.cosine(e, near)
                if let best = centroids.max(by: { VoiceMath.cosine(e, $0.value) < VoiceMath.cosine(e, $1.value) }),
                   best.key != who, VoiceMath.cosine(e, best.value) - nearScore >= options.embedMargin {
                    who = best.key
                }
            }
            for p in subtract((r.start, r.end), turns) { out.append((p.0, p.1, who)) }
        }
        return out
    }

    /// The runs that are long enough to embed (indices into `uncoveredRuns`).
    static func embeddableRuns(words: [Word], segments: [(start: Double, end: Double, label: String)],
                               audioSeconds: Double, options: Options = .standard) -> [(Int, Range<Double>)] {
        let runs = uncoveredRuns(words: words, turns: segments.map { ($0.start, $0.end) },
                                 audioSeconds: audioSeconds, options: options)
        return runs.enumerated().compactMap { i, r in
            r.end - r.start >= options.embedMin ? (i, r.start..<r.end) : nil
        }
    }

    /// Diarizer turns + word-found turns, sorted. Voice embeddings only when `embed` is given.
    static func fill(segments: [TimedSpeakerSegment], words: [Word], clusters: [SpeakerCluster],
                     audioSeconds: Double, options: Options = .standard,
                     embed: (([Range<Double>]) async throws -> [[Float]])? = nil) async -> [TimedSpeakerSegment] {
        let segs = segments.map { (start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), label: $0.speakerId) }
        var runEmbeddings: [Int: [Float]] = [:]
        var centroids: [String: [Float]] = [:]
        for c in clusters where !c.centroid.isEmpty { centroids[c.key] = c.centroid }
        if let embed, centroids.count > 1 {
            let long = embeddableRuns(words: words, segments: segs, audioSeconds: audioSeconds, options: options)
            if !long.isEmpty, let vs = try? await embed(long.map { $0.1 }), vs.count == long.count {
                for (k, v) in zip(long.map { $0.0 }, vs) where !v.isEmpty && v.allSatisfy(\.isFinite) {
                    runEmbeddings[k] = VoiceMath.normalize(v)
                }
            }
        }
        let extra = extraTurns(words: words, segments: segs, audioSeconds: audioSeconds,
                               centroids: centroids, runEmbeddings: runEmbeddings, options: options)
        let added = extra.map {
            TimedSpeakerSegment(speakerId: $0.label, embedding: [], startTimeSeconds: Float($0.start),
                                endTimeSeconds: Float($0.end), qualityScore: 0)
        }
        return (segments + added).sorted { $0.startTimeSeconds < $1.startTimeSeconds }
    }
}
