// BackgroundSpeakers.swift
// 0.9.2 "ignore unimportant speakers": announcers, PA systems, a TV in the corner.
//
//  • "Not important" on any speaker: their lines fold into a grey "Background" row in the
//    transcript and are left out of notes, summary, decisions, search and export. Nothing is
//    deleted; "Bring back" (or Undo) unfolds them.
//  • "Always ignore this voice": the speaker's voice vectors are saved as an ignored voice; later
//    meetings fold a speaker that matches it (same rule and threshold as naming a voice:
//    VoiceMatcher.score ≥ VoiceMatcher.autoMatchThreshold). Settings › Meetings lists them to un-ignore.
//  • "Only people I named" (Settings › Meetings): speakers without a name fold into Background,
//    once a meeting has at least one named person (so a new meeting is never folded away whole).
//  • Announcer guess (Preview): cheap signs that a speaker is a loudspeaker voice. Long one-way
//    turns, nobody answering, a thin (phone/PA-like) sound. It only SUGGESTS; it never folds.
//
// Pure logic here (SelfTest092+Background checks it); Store+Background.swift does the saving.

import Foundation

/// Why a speaker is in Background (stored on the speaker; nil = not folded by a rule).
enum BackgroundMark: String, Codable, Hashable, Sendable {
    case notImportant      // you chose "Not important"
    case ignoredVoice      // matched a voice on your ignore list
}

/// A voice you asked Scribe to always ignore (Settings › Meetings › Ignored voices).
struct IgnoredVoice: Codable, Identifiable, Hashable {
    var id = UUID()
    /// What it was called when you ignored it ("Speaker 3 · Practice, Dec 12").
    var label: String
    var samples: [[Float]]
    /// Which speaker-embedding model made `samples` (SpeakerEmbeddingModel.rawValue).
    var embeddingModel: String
    var addedAt: Date
}

/// The preview guess that a speaker is an announcer / PA / TV.
struct AnnouncerGuess: Codable, Hashable, Sendable {
    var reasons: [String]
    var dismissed: Bool = false
}

enum BackgroundSpeakers {
    static let onlyNamedKey = "onlyNamedSpeakers"
    static var onlyNamed: Bool { UserDefaults.standard.bool(forKey: onlyNamedKey) }

    // MARK: Who is in Background

    static func isNamed(_ c: SpeakerCluster, in m: Meeting) -> Bool {
        if c.personID != nil { return true }
        let mic = m.microphoneSpeakerNames?[c.key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !mic.isEmpty
    }

    /// "Only people I named" applies once someone in the meeting has a name.
    static func onlyNamedApplies(_ m: Meeting, onlyNamed: Bool) -> Bool {
        onlyNamed && m.clusters.contains { isNamed($0, in: m) }
    }

    static func isBackground(_ c: SpeakerCluster, in m: Meeting, onlyNamed: Bool) -> Bool {
        if c.keepInForeground == true { return false }
        if c.background != nil { return true }
        return onlyNamedApplies(m, onlyNamed: onlyNamed) && !isNamed(c, in: m)
    }

    static func keys(_ m: Meeting, onlyNamed: Bool) -> Set<String> {
        Set(m.clusters.filter { isBackground($0, in: m, onlyNamed: onlyNamed) }.map(\.key))
    }

    /// Why a speaker is folded, for the Background row ("Not important", "Ignored voice", "No name").
    static func reason(_ c: SpeakerCluster, in m: Meeting, onlyNamed: Bool) -> String? {
        guard isBackground(c, in: m, onlyNamed: onlyNamed) else { return nil }
        switch c.background {
        case .notImportant: return "Not important"
        case .ignoredVoice: return "Ignored voice"
        case nil: return "No name"
        }
    }

    // MARK: Transcript rows

    enum Row: Identifiable, Hashable {
        case line(Utterance)
        /// Consecutive Background lines, folded into one grey row.
        case background([Utterance])

        var id: UUID {
            switch self {
            case .line(let u): return u.id
            case .background(let us): return us.first?.id ?? UUID()
            }
        }
    }

    static func rows(_ m: Meeting, onlyNamed: Bool) -> [Row] {
        let bg = keys(m, onlyNamed: onlyNamed)
        var rows: [Row] = []
        var run: [Utterance] = []
        for u in m.utterances {
            if bg.contains(u.speakerKey) { run.append(u); continue }
            if !run.isEmpty { rows.append(.background(run)); run = [] }
            rows.append(.line(u))
        }
        if !run.isEmpty { rows.append(.background(run)) }
        return rows
    }

    // MARK: Ignored voices

    /// Speakers in `clusters` that sound like an ignored voice: [speaker key: ignored voice id].
    /// Speakers you confirmed by name are never matched (your naming wins).
    static func matchIgnored(_ clusters: [SpeakerCluster], ignored: [IgnoredVoice],
                             model: String = SpeakerEmbeddingModel.active.rawValue) -> [String: UUID] {
        var out: [String: UUID] = [:]
        for c in clusters where !c.confirmed && !c.centroid.isEmpty {
            var best: (UUID, Float)?
            for v in ignored where v.embeddingModel == model && !v.samples.isEmpty {
                let s = VoiceMatcher.score(c.centroid, samples: v.samples, mode: .topK)
                if s >= VoiceMatcher.autoMatchThreshold, best == nil || s > best!.1 { best = (v.id, s) }
            }
            if let best { out[c.key] = best.0 }
        }
        return out
    }

    /// Fold the speakers of `m` that match an ignored voice (not ones you brought back).
    @discardableResult
    static func applyIgnored(_ m: inout Meeting, ignored: [IgnoredVoice]) -> Int {
        let matches = matchIgnored(m.clusters, ignored: ignored)
        var n = 0
        for k in m.clusters.indices {
            guard let id = matches[m.clusters[k].key], m.clusters[k].keepInForeground != true,
                  m.clusters[k].background == nil else { continue }
            m.clusters[k].background = .ignoredVoice
            m.clusters[k].ignoredVoiceID = id
            n += 1
        }
        return n
    }

    // MARK: Announcer guess (Preview)

    struct TurnSigns: Equatable {
        var turns: Int
        var meanTurn: Double
        var longestTurn: Double
        /// Share of this speaker's turns that someone else answered within `replyWindow` seconds.
        var replyRate: Double
        var share: Double
    }

    static let replyWindow = 2.0
    static let longMeanTurn = 8.0
    static let longTurn = 12.0
    static let maxReplyRate = 0.34
    /// Energy below 250 Hz + above 3.8 kHz, as a share of all energy, under which a voice is "thin"
    /// (picked on LibriSpeech offline: plain speech 0.036 minimum over 40 clips; the same clips
    /// through a 400–3000 Hz loudspeaker band + echo 0.016 maximum).
    static let thinBandRatio = 0.02
    /// …or this fraction of the other speakers' median.
    static let thinVsOthers = 0.3

    static func turnSigns(_ m: Meeting) -> [String: TurnSigns] {
        let us = m.utterances.sorted { $0.start < $1.start }
        let total = max(0.1, us.reduce(0) { $0 + max(0, $1.end - $1.start) })
        var out: [String: TurnSigns] = [:]
        for key in Set(us.map(\.speakerKey)) {
            let mine = us.enumerated().filter { $0.element.speakerKey == key }
            guard !mine.isEmpty else { continue }
            var answered = 0
            for (i, u) in mine {
                // Someone else starts talking soon after this turn ends (not talking over it).
                if us[(i + 1)...].first(where: { $0.speakerKey != key && $0.start >= u.end - 0.3 && $0.start <= u.end + replyWindow }) != nil {
                    answered += 1
                }
            }
            let lens = mine.map { max(0, $0.element.end - $0.element.start) }
            out[key] = TurnSigns(turns: mine.count, meanTurn: lens.reduce(0, +) / Double(lens.count),
                                 longestTurn: lens.max() ?? 0, replyRate: Double(answered) / Double(mine.count),
                                 share: lens.reduce(0, +) / total)
        }
        return out
    }

    /// Out-of-band energy share (below 250 Hz + above 3.8 kHz) of `samples` inside `spans`
    /// (16 kHz). Two cascaded 2nd-order Butterworth sections each way (RBJ cookbook).
    static func outOfBandRatio(_ samples: [Float], spans: [Range<Double>]) -> Double? {
        var x: [Float] = []
        for s in spans {
            let a = max(0, min(samples.count, Int(s.lowerBound * 16_000)))
            let b = max(a, min(samples.count, Int(s.upperBound * 16_000)))
            x += samples[a..<b]
            if x.count > 16_000 * 120 { break }       // 2 minutes is plenty
        }
        guard x.count >= 16_000 else { return nil }
        let lo = Biquad.run(Biquad.run(x, .lowpass(250)), .lowpass(250))
        let hi = Biquad.run(Biquad.run(x, .highpass(3_800)), .highpass(3_800))
        func energy(_ v: [Float]) -> Double { v.reduce(0) { $0 + Double($1 * $1) } }
        let all = energy(x)
        guard all > 1e-9 else { return nil }
        return (energy(lo) + energy(hi)) / all
    }

    /// "long one-way turns · nobody answers" → "Long one-way turns, nobody answers."
    static func sentence(_ reasons: [String]) -> String {
        let t = reasons.joined(separator: ", ")
        guard let f = t.first else { return "" }
        return f.uppercased() + String(t.dropFirst()) + "."
    }

    /// The preview guess for every speaker. `band` = outOfBandRatio per speaker key (nil = unknown).
    static func guess(_ m: Meeting, band: [String: Double] = [:]) -> [String: AnnouncerGuess] {
        guard m.clusters.count >= 2 else { return [:] }
        let signs = turnSigns(m)
        var out: [String: AnnouncerGuess] = [:]
        for c in m.clusters {
            guard let s = signs[c.key] else { continue }
            let oneWay = (s.meanTurn >= longMeanTurn && s.longestTurn >= longTurn) || s.longestTurn >= 20
            let noReply = (s.turns >= 2 && s.replyRate <= maxReplyRate) || (s.turns == 1 && s.replyRate == 0 && s.longestTurn >= 15)
            var thin = false
            if let r = band[c.key] {
                let others = band.filter { $0.key != c.key }.map(\.value).sorted()
                let median = others.isEmpty ? nil : others[others.count / 2]
                thin = r < thinBandRatio || (median.map { r < $0 * thinVsOthers } ?? false)
            }
            // Never the main speaker of the meeting.
            guard s.share <= 0.6 else { continue }
            guard (oneWay && noReply) || (thin && (oneWay || noReply)) else { continue }
            var reasons: [String] = []
            if oneWay { reasons.append("long one-way turns") }
            if noReply { reasons.append("nobody answers") }
            if thin { reasons.append("sounds like a loudspeaker") }
            out[c.key] = AnnouncerGuess(reasons: reasons)
        }
        return out
    }
}

/// A 2nd-order IIR section (RBJ Audio EQ Cookbook, Q = 1/√2, 16 kHz).
enum Biquad {
    enum Kind { case lowpass(Double), highpass(Double) }

    static func coefficients(_ k: Kind, rate: Double = 16_000) -> (b: [Double], a: [Double]) {
        let fc: Double
        switch k { case .lowpass(let f), .highpass(let f): fc = f }
        let w0 = 2 * Double.pi * fc / rate, c = cos(w0), alpha = sin(w0) / (2 * 0.70710678)
        let a0 = 1 + alpha
        let b: [Double]
        switch k {
        case .lowpass: b = [(1 - c) / 2, 1 - c, (1 - c) / 2]
        case .highpass: b = [(1 + c) / 2, -(1 + c), (1 + c) / 2]
        }
        return (b.map { $0 / a0 }, [1, -2 * c / a0, (1 - alpha) / a0])
    }

    static func run(_ x: [Float], _ k: Kind) -> [Float] {
        let (b, a) = coefficients(k)
        var y = [Float](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let xi = Double(x[i])
            let yi = b[0] * xi + b[1] * x1 + b[2] * x2 - a[1] * y1 - a[2] * y2
            x2 = x1; x1 = xi; y2 = y1; y1 = yi
            y[i] = Float(yi)
        }
        return y
    }
}

extension Meeting {
    /// This meeting without its Background speakers: what notes, search and export see.
    func foreground(onlyNamed: Bool = BackgroundSpeakers.onlyNamed) -> Meeting {
        let bg = BackgroundSpeakers.keys(self, onlyNamed: onlyNamed)
        guard !bg.isEmpty else { return self }
        var m = self
        m.utterances = utterances.filter { !bg.contains($0.speakerKey) }
        m.clusters = clusters.filter { !bg.contains($0.key) }
        return m
    }
}
