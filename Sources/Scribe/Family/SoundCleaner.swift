// SoundCleaner.swift
// Rebuilds your voice out of noise while you talk: DPDFNet (Resources/Family/cleaner.onnx) gets
// 20 ms of sound every 10 ms and gives it back with the noise taken out, 40 ms late.
// A fully cleaned voice sounds nice but confuses the speech model, so a member mixes it with the
// original ("strength"): crowd, 18.2 % wrong words as recorded, 17.9 % fully cleaned, 10.5 % at 0.6
// (docs/CHORUS.md).

import Foundation

struct SoundCleaner {
    static let frame = 320, hop = 160, delay = 640
    private let net: ChorusNet
    private var state: [Float]
    /// The last 160 samples of the input, and the half-finished end of the output.
    private var before = [Float](repeating: 0, count: hop), tail = [Float](repeating: 0, count: hop)
    private var pending: [Float] = []
    /// Samples still to throw away so the output lines up with the input.
    private var skip = delay + hop
    private(set) var output: [Float] = []

    static let stateSize = 66_928

    init(net: ChorusNet, stateSize: Int = SoundCleaner.stateSize) {
        self.net = net
        state = [Float](repeating: 0, count: stateSize)
    }

    mutating func add(_ x: [Float]) throws {
        pending += x
        var at = 0
        while pending.count - at >= Self.hop {
            let new = Array(pending[at..<at + Self.hop])
            let r = try net.run(["sound": before + new, "state": state], outputs: ["clean", "next"])
            before = new
            state = r[1]
            var out = [Float](repeating: 0, count: Self.hop)
            for i in out.indices { out[i] = tail[i] + r[0][i]; tail[i] = r[0][Self.hop + i] }
            if skip > 0 { skip -= Self.hop } else { output += out }
            at += Self.hop
        }
        pending.removeFirst(at)
    }

    /// Everything, exactly as long as the input.
    mutating func finish(total: Int) throws -> [Float] {
        while output.count < total { try add([Float](repeating: 0, count: Self.hop)) }
        return Array(output.prefix(total))
    }

    static func mix(_ x: [Float], _ clean: [Float], strength: Float) -> [Float] {
        zip(x, clean).map { (1 - strength) * $0 + strength * $1 }
    }
}
