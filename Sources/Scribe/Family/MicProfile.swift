// MicProfile.swift
// Learns how YOU sound on each microphone (how loud, which tone, how close) and uses that to spot
// someone else talking while you pause: they are quieter, duller and more echoey than you, because
// they sit further from the mic.
//
// The sound is judged one second at a time against (a) your profile for this mic, learned from
// your past dictations, and (b) how you sound in this very recording, so a new room or a different
// distance doesn't make you look like a stranger. A small network (Resources/Family/voice.json,
// trained by training/mic_rule.py) turns the differences into "is this someone else?".
// Only used when the room is quiet enough to tell. A Mac hands apps one finished mic signal, not
// its separate microphones, so there is no direction to go by: distance is what can be heard.
// Kept per mic: 27 averages. No audio.

import Foundation

/// One microphone's profile of you.
struct MicProfile: Codable, Sendable, Equatable {
    var name: String
    /// The usual value of each measurement of a second of your voice.
    var center: [Float]
    var takes: Int

    /// A new take counts fully at first, then for at least 1/20.
    mutating func learn(_ new: [Float]) {
        takes += 1
        let w = 1 / Float(min(takes, 20))
        for i in center.indices where i < new.count { center[i] += w * (new[i] - center[i]) }
    }
}

struct VoiceRule: Codable, Sendable {
    var mean: [Float], std: [Float]
    var w1: [[Float]], b1: [Float]
    var w2: [Float], b2: Float
    /// How sure a stretch must be, on average, before it is left out.
    var sure: Float

    /// 0...1: how much this second sounds like someone other than you.
    func other(_ f: [Float]) -> Float {
        var h = b1
        for i in f.indices {
            let v = (f[i] - mean[i]) / std[i]
            for j in h.indices { h[j] += v * w1[i][j] }
        }
        var z = b2
        for j in h.indices where h[j] > 0 { z += h[j] * w2[j] }
        return 1 / (1 + exp(-z))
    }
}

/// A recording cut into one-second looks, four per second.
struct VoiceLooks: Sendable {
    static let frames = 62, step = 15
    /// Per look: loudness, 23 bands (relative to their average), how deep the gaps are, how fast sound drops.
    private(set) var rows: [[Float]] = []
    /// How far the quiet moments are below the voice, in dB.
    let gapDB: Float

    init(_ s: Spectrum) {
        let n = s.loudness.count
        gapDB = Spectrum.percentile(s.loudness, 0.95) - Spectrum.percentile(s.loudness, 0.08)
        var at = 0
        repeat {
            let r = at..<min(at + Self.frames, n), t = Array(s.loudness[r]), top = t.max() ?? 0
            var sum = [Float](repeating: 0, count: Spectrum.bands.count), all: Float = 0, count: Float = 0
            for i in r where s.loudness[i] > top - 25 {
                for b in sum.indices { sum[b] += s.power[i][b] }
                all += pow(10, s.loudness[i] / 10)
                count += 1
            }
            let db = sum.map { 10 * log10($0 / max(count, 1) + 1e-10) }, avg = db.reduce(0, +) / Float(db.count)
            let drop = t.count > 4 ? (4..<t.count).map { t[$0] - t[$0 - 4] }.sorted() : [0]
            rows.append([10 * log10(all / max(count, 1) + 1e-12)] + db.map { $0 - avg }
                + [Spectrum.percentile(t, 0.95) - Spectrum.percentile(t, 0.10),
                   drop[Int(0.05 * Float(drop.count))], drop[Int(0.15 * Float(drop.count))]])
            at += Self.step
        } while at + Self.frames <= n
    }

    private static func median(_ rows: [[Float]]) -> [Float] {
        guard let first = rows.first else { return [] }
        return first.indices.map { i in Spectrum.percentile(rows.map { $0[i] }, 0.5) }
    }

    var top: Float { Spectrum.percentile(rows.map { $0[0] }, 0.9) }
    /// How the main voice sounds in this recording: the middle of its loud looks.
    var here: [Float] { let t = top; return Self.median(rows.filter { $0[0] > t - 5 }) }

    /// What the rule looks at: each look against you-as-usual mixed with you-right-now, and
    /// against you-right-now alone.
    func inputs(profile: MicProfile?) -> [[Float]] {
        let here = self.here
        guard !here.isEmpty else { return [] }
        var mix = here
        if let p = profile?.center, p.count == here.count {
            mix = here[0] > p[0] - 12 ? zip(here, p).map { 0.6 * $0 + 0.4 * $1 } : p
        }
        return rows.map { w in
            [mix, here].flatMap { c -> [Float] in
                let d = zip(w, c).map { $0 - $1 }
                func avg(_ r: Range<Int>) -> Float { d[r].reduce(0, +) / Float(r.count) }
                return [d[0], sqrt(d[1..<24].reduce(0) { $0 + $1 * $1 } / 23), avg(18..<24), avg(1..<5), avg(8..<14),
                        d[24], d[25], d[26]]
            }
        }
    }

    /// Clear dictations on a microphone before anything is left out there: first know you, then judge.
    static let takesBeforeJudging = 3

    /// Stretches (in samples) where someone else is talking. Empty when the room is too noisy to
    /// tell, or when Scribe doesn't know your voice on this microphone yet.
    func others(_ rule: VoiceRule, profile: MicProfile?, total: Int) -> [Range<Int>] {
        guard rows.count > 4, gapDB >= 26, let profile, profile.takes >= Self.takesBeforeJudging else { return [] }
        let top = self.top, inputs = self.inputs(profile: profile)
        // nil = a pause: nothing to judge.
        let p: [Float?] = rows.indices.map { rows[$0][0] - top < -24 ? nil : rule.other(inputs[$0]) }
        let middle = { (i: Int) in i * Self.step * Spectrum.hop + 8_000 }
        var out: [Range<Int>] = [], i = 0, spoken = 0, cut = 0
        spoken = p.filter { $0 != nil }.count
        while i < p.count {
            guard (p[i] ?? 0.5) >= 0.5 else { i += 1; continue }
            var j = i
            while j < p.count, (p[j] ?? 0.5) >= 0.5 { j += 1 }
            let v = p[i..<j].compactMap { $0 }
            if v.count >= 5, v.reduce(0, +) / Float(v.count) > rule.sure {
                let a = i == 0 ? 0 : middle(i) - 2_000, b = j == p.count ? total : min(total, middle(j - 1) + 2_000)
                if b - a >= 16_000 { out.append(a..<b); cut += v.count }
            }
            i = j
        }
        // More than half gone means the rule is confused about who you are: leave everything in.
        return cut * 2 > spoken ? [] : out
    }
}
