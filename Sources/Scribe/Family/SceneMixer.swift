// SceneMixer.swift
// One main voice plus whatever is going on around it: wind, birds, rain, traffic, a crowd, a fan,
// an echoey room. Used twice:
//  • Settings › Learning › Sound lab: you set the levels and hear (and read) what happens;
//  • Chorus practice (Chorus.swift): your own clean dictation is mixed into every condition,
//    so the head model gets examples of YOUR voice with an answer that is known to be right.
// Made-up sounds are drawn here; "crowd" and "fan" are short CC0 recordings (Resources/Family).
// training/scenes.py is the same idea for training on a big machine; the sounds needn't match.
// Plain Swift on purpose (no Accelerate): it is small, and it can be tested anywhere.

import Foundation

/// Repeatable random numbers (SplitMix64), so a test can make the same scene twice.
struct SceneRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func range(_ a: Float, _ b: Float) -> Float { Float.random(in: a...b, using: &self) }
    /// Roughly normal (sum of uniforms): plenty for noise.
    mutating func normal() -> Float {
        var s: Float = 0
        for _ in 0..<6 { s += Float.random(in: -1...1, using: &self) }
        return s * 0.7071
    }
}

enum SceneSound: String, CaseIterable, Identifiable, Codable, Sendable {
    case wind, birds, rain, traffic, crowd, fan
    var id: String { rawValue }

    var title: String {
        switch self {
        case .wind: return "Wind"
        case .birds: return "Birds"
        case .rain: return "Rain"
        case .traffic: return "Traffic"
        case .crowd: return "People talking"
        case .fan: return "Fan"
        }
    }
    var icon: String {
        switch self {
        case .wind: return "wind"
        case .birds: return "bird"
        case .rain: return "cloud.rain"
        case .traffic: return "car"
        case .crowd: return "person.3"
        case .fan: return "fan"
        }
    }
}

enum SceneMixer {
    static let rate = 16_000

    /// The recorded sounds (16 kHz mono), loaded once by the app. Empty in tools without the files.
    nonisolated(unsafe) static var recordings: [SceneSound: [Float]] = [:]

    // MARK: Filters

    /// Second-order low- or high-pass (RBJ cookbook, Q = 0.707).
    static func pass(_ x: [Float], hz: Float, high: Bool) -> [Float] {
        let w = 2 * Float.pi * hz / Float(rate), c = cos(w), alpha = sin(w) / 1.4142
        let a0 = 1 + alpha
        let b1 = (high ? -(1 + c) : 1 - c) / a0
        let b0 = (high ? (1 + c) / 2 : (1 - c) / 2) / a0
        let a1 = -2 * c / a0, a2 = (1 - alpha) / a0
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        return x.map { v in
            let y = b0 * v + b1 * x1 + b0 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = v; y2 = y1; y1 = y
            return y
        }
    }

    // MARK: Made-up sounds

    /// A smooth random curve around 0 that changes about every `seconds`.
    static func slow(_ n: Int, seconds: Float, _ r: inout SceneRandom) -> [Float] {
        let step = max(1, Int(seconds * Float(rate)))
        let points = (0..<(n / step + 2)).map { _ in r.normal() }
        return (0..<n).map { i in
            let k = i / step, f = Float(i % step) / Float(step)
            return points[k] * (1 - f) + points[k + 1] * f
        }
    }

    static func noise(_ n: Int, _ r: inout SceneRandom) -> [Float] { (0..<n).map { _ in r.normal() } }

    /// `n` samples of a sound, or nil when it needs a recording that isn't there.
    static func sound(_ s: SceneSound, count n: Int, _ r: inout SceneRandom) -> [Float]? {
        guard n > 0 else { return [] }
        switch s {
        case .wind:
            let low = pass(noise(n, &r), hz: r.range(90, 260), high: false)
            let air = pass(pass(noise(n, &r), hz: 200, high: true), hz: r.range(500, 1200), high: false)
            let gust = slow(n, seconds: r.range(0.3, 1.2), &r), g = r.range(0.5, 1.1), a = 0.25 * r.range(0.2, 1)
            return (0..<n).map { (low[$0] + a * air[$0]) * exp(g * gust[$0]) }
        case .birds:
            var out = pass(noise(n, &r), hz: 1500, high: false).map { $0 * 0.01 }
            var t = 0
            while t < n {
                t += Int(Float(rate) * r.range(0.1, 1.2))
                let f0 = r.range(2200, 6000), gap = Int(Float(rate) * r.range(0.06, 0.2))
                for _ in 0..<Int.random(in: 2...8, using: &r) {
                    let m = Int(Float(rate) * r.range(0.03, 0.14)), bend = r.range(-0.35, 0.35), a = r.range(0.3, 1)
                    guard t + m < n else { t = n; break }
                    var phase: Float = 0
                    for i in 0..<m {
                        let u = Float(i) / Float(m)
                        phase += 2 * .pi * min(f0 * (1 + bend * u), 7600) / Float(rate)
                        if phase > 2 * .pi { phase -= 2 * .pi }
                        out[t + i] += sin(phase) * a * (0.5 - 0.5 * cos(2 * .pi * u))
                    }
                    t += m + gap
                }
            }
            return out
        case .rain:
            var x = pass(noise(n, &r), hz: 700, high: true)
            let p = r.range(0.0005, 0.004)
            var tail: Float = 0
            for i in 0..<n {
                if r.range(0, 1) < p { tail += -log(max(r.range(0, 1), 1e-4)) * 12 * (r.next() & 1 == 0 ? 1 : -1) }
                x[i] += tail
                tail *= 0.85
            }
            return x
        case .traffic:
            let road = pass(pass(noise(n, &r), hz: 30, high: true), hz: r.range(300, 1200), high: false)
            let swell = slow(n, seconds: r.range(1, 3), &r), drift = slow(n, seconds: 1.5, &r)
            let level = max(rms(road), 1e-6), f = r.range(40, 120), tone = r.range(0, 1)
            var phase: Float = 0
            return (0..<n).map { i in
                phase += f * (1 + 0.05 * drift[i]) / Float(rate)
                if phase > 1 { phase -= 1 }
                return (road[i] / level + tone * (phase < 0.5 ? 1 : -1)) * exp(0.6 * swell[i])
            }
        case .crowd, .fan:
            guard let rec = recordings[s], !rec.isEmpty else { return nil }
            let a = Int.random(in: 0..<rec.count, using: &r)
            return (0..<n).map { rec[(a + $0) % rec.count] }
        }
    }

    // MARK: Levels

    static func rms(_ x: [Float]) -> Float {
        x.isEmpty ? 0 : sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count))
    }

    /// Loudness of the talking parts only (20 ms frames within 30 dB of the loudest).
    static func voiceLevel(_ x: [Float]) -> Float {
        let f = rate / 50
        var p: [Float] = []
        var i = 0
        while i + f <= x.count {
            var s: Float = 0
            for k in i..<(i + f) { s += x[k] * x[k] }
            p.append(s / Float(f))
            i += f
        }
        guard let top = p.max(), top > 0 else { return rms(x) }
        let loud = p.filter { $0 > top * 1e-3 }
        return sqrt(loud.reduce(0, +) / Float(loud.count))
    }

    /// Adds `sound` so the voice sits `db` dB above it (20 = faint, 0 = as loud as the voice).
    static func add(_ sound: [Float], to voice: [Float], voiceAboveDB db: Float) -> [Float] {
        let g = voiceLevel(voice) / max(rms(sound), 1e-7) / pow(10, db / 20)
        return zip(voice, sound).map { $0 + g * $1 }
    }

    /// Echo that dies away in `seconds` (comb + all-pass filters). `wet` = echo against direct voice.
    static func room(_ x: [Float], seconds: Float, wet: Float) -> [Float] {
        guard seconds > 0, wet > 0 else { return x }
        var sum = [Float](repeating: 0, count: x.count)
        for d in [467, 593, 661, 709, 811, 887] {          // delays in samples, no common factors
            let g = pow(10, -3 * Float(d) / Float(rate) / seconds)
            var buf = [Float](repeating: 0, count: d), damp: Float = 0
            for i in 0..<x.count {
                let k = i % d, y = buf[k]
                damp = 0.8 * y + 0.2 * damp
                buf[k] = x[i] + g * damp
                sum[i] += y
            }
        }
        for d in [83, 29] {
            var buf = [Float](repeating: 0, count: d)
            for i in 0..<sum.count {
                let k = i % d, b = buf[k], v = sum[i] + 0.7 * b
                sum[i] = b - 0.7 * v
                buf[k] = v
            }
        }
        let g = wet * voiceLevel(x) / max(voiceLevel(sum), 1e-7)
        return zip(x, sum).map { $0 + g * $1 }
    }

    /// Scale down if it would clip.
    static func safe(_ x: [Float]) -> [Float] {
        let peak = x.reduce(0) { max($0, abs($1)) }
        return peak > 0.98 ? x.map { $0 * 0.98 / peak } : x
    }

    // MARK: Sound lab

    /// What the sliders say. A sound at nil is off.
    struct Recipe: Equatable, Sendable {
        var voiceAboveDB: [SceneSound: Float] = [:]
        /// Echo time in seconds (0 = off).
        var echo: Float = 0
        var isClean: Bool { voiceAboveDB.isEmpty && echo == 0 }
    }

    static func mix(_ voice: [Float], _ recipe: Recipe, seed: UInt64) -> [Float] {
        var r = SceneRandom(seed: seed)
        let base = room(voice, seconds: recipe.echo, wet: recipe.echo > 0 ? 0.9 : 0)
        var out = base
        for s in SceneSound.allCases {
            guard let db = recipe.voiceAboveDB[s], let n = sound(s, count: voice.count, &r) else { continue }
            let one = add(n, to: base, voiceAboveDB: db)
            for i in out.indices { out[i] += one[i] - base[i] }
        }
        return safe(out)
    }
}
