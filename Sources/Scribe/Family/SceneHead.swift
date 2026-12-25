// SceneHead.swift
// Chorus's head model: hears what conditions you are in, so the right member can take over.
//   sound → ear (YAMNet, Resources/Family/ear.onnx: 0.975 s → 1,024 numbers) → average and
//   highest value of each → one score per condition (head.json, trained by training/head.py).
// It never sees words.

import Foundation

/// Runs one of the small networks in Resources/Family. A protocol, so everything around it can be
/// tested without the real runtime.
protocol ChorusNet: Sendable {
    func run(_ inputs: [String: [Float]], outputs: [String]) throws -> [[Float]]
}

struct SceneHead: Codable, Sendable {
    var conditions: [String]
    /// Share right on people and recordings it was not trained on.
    var test_accuracy: Double
    var w: [[Float]], b: [Float]

    struct Answer: Sendable, Equatable {
        var condition: String
        /// 0...1: how sure it is.
        var sure: Float
        /// The same for every condition; together 1.
        var shares: [String: Float] = [:]
    }

    static let piece = 15_600, every = 12_000

    /// What the ear has heard so far in one recording.
    struct Heard: Sendable {
        var sum = [Float](repeating: 0, count: 1024), top = [Float](repeating: -.infinity, count: 1024)
        var count = 0
        mutating func add(_ e: [Float]) {
            for i in sum.indices { sum[i] += e[i]; top[i] = max(top[i], e[i]) }
            count += 1
        }
    }

    func answer(_ h: Heard) -> Answer? {
        guard h.count > 0 else { return nil }
        let x = h.sum.map { $0 / Float(h.count) } + h.top
        let z = zip(w, b).map { row, bias in zip(row, x).reduce(bias) { $0 + $1.0 * $1.1 } }
        guard let k = z.indices.max(by: { z[$0] < z[$1] }) else { return nil }
        let e = z.map { exp($0 - z[k]) }, all = e.reduce(0, +)
        return Answer(condition: conditions[k], sure: 1 / all,
                      shares: Dictionary(zip(conditions, e.map { $0 / all }), uniquingKeysWith: +))
    }

    /// A whole recording at once.
    func answer(_ x: [Float], ear: ChorusNet) throws -> Answer? {
        var h = Heard()
        let g = 0.1 / max(SceneMixer.voiceLevel(x), 1e-6)
        let y = x.map { $0 * g } + [Float](repeating: 0, count: max(0, Self.piece - x.count))
        for s in stride(from: 0, through: y.count - Self.piece, by: Self.every) {
            h.add(try ear.run(["sound": Array(y[s..<s + Self.piece])], outputs: ["ear"])[0])
        }
        return answer(h)
    }
}
