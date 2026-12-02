// NoiseMeter.swift (0.8)
// A simple "too loud here" signal for the live dictation capsule and the live meeting page.
// It looks at the last few seconds of the input level: the quiet moments (15th percentile) are
// the noise floor, the loud moments (95th percentile) are your voice. When the floor itself is
// loud AND your voice doesn't stand out much above it, the recognizer will struggle, and a closer
// microphone is the fix that actually helps. Numbers only; no audio is kept.

import Foundation

struct NoiseMeter {
    /// Seconds of level history looked at.
    static let windowSeconds = 6.0
    /// Nothing is said before this much history exists.
    static let minSeconds = 2.5
    /// Noise floor at or above this (dBFS) counts as loud. A quiet room is about -55 to -60.
    static let loudFloorDB: Float = -40
    /// ...unless your voice is at least this far above the floor.
    static let minVoiceOverFloorDB: Float = 15
    /// Hysteresis: the warning goes away below this floor or with a clearly louder voice.
    static let clearFloorDB: Float = -44

    private var history: [(t: Double, db: Float)] = []
    private(set) var tooLoud = false
    private(set) var floorDB: Float = -60
    private(set) var voiceDB: Float = -60

    mutating func reset() { history = []; tooLoud = false; floorDB = -60; voiceDB = -60 }

    /// `level` is the meter's 0...1 value ((dBFS + 60) / 60), `t` a time in seconds.
    /// Returns true when the warning changed.
    @discardableResult
    mutating func feed(level: Float, at t: Double) -> Bool {
        guard level.isFinite else { return false }
        let db = max(-60, min(0, level * 60 - 60))
        history.append((t, db))
        while let first = history.first, t - first.t > Self.windowSeconds { history.removeFirst() }
        guard let first = history.first, t - first.t >= Self.minSeconds, history.count >= 8 else { return false }
        let sorted = history.map { $0.db }.sorted()
        func pct(_ p: Double) -> Float { sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))] }
        floorDB = pct(0.15)
        voiceDB = pct(0.95)
        let was = tooLoud
        if tooLoud {
            if floorDB < Self.clearFloorDB || voiceDB - floorDB > Self.minVoiceOverFloorDB + 3 { tooLoud = false }
        } else if floorDB >= Self.loudFloorDB && voiceDB - floorDB < Self.minVoiceOverFloorDB {
            tooLoud = true
        }
        return was != tooLoud
    }

    static let title = "Too loud here"
    static let tip = "A closer mic helps Scribe hear you"
}

// MARK: - 0.8.1 how noisy a whole recording is

/// The noise of a finished recording, for "Catch more speech in noisy rooms" on Auto.
/// 100 ms frames; the quiet frames (10th percentile) are the room, the loud ones (90th) the
/// talkers. Their gap is a rough signal-to-noise ratio that doesn't depend on the mic's gain.
/// Measured on the noisy suite (BENCHMARKS §N): clean AMI ≈ 34 dB, the recorded NOTSOFAR rooms
/// ≈ 18–19 dB, AMI + crowd noise at 10 / 5 / 0 dB ≈ 12 / 8.5 / 6 dB.
struct RoomNoise: Equatable, Sendable {
    var floorDB: Float
    var speechDB: Float
    var spreadDB: Float { speechDB - floorDB }

    /// Below this spread the room counts as loud.
    static let loudSpreadDB: Float = 25

    var isLoud: Bool { spreadDB < Self.loudSpreadDB }

    /// nil when there's too little audio to judge (under 3 s of non-silent frames).
    static func estimate(_ samples: [Float], sampleRate: Int = 16_000) -> RoomNoise? {
        let frame = sampleRate / 10
        guard frame > 0, samples.count >= frame else { return nil }
        var dbs: [Float] = []
        dbs.reserveCapacity(samples.count / frame)
        var i = 0
        while i + frame <= samples.count {
            var s: Float = 0
            for k in i..<(i + frame) { s += samples[k] * samples[k] }
            let db = 10 * log10(max(s / Float(frame), 1e-12))
            if db > -80 { dbs.append(db) }          // digital silence (a muted stretch) isn't the room
            i += frame
        }
        guard dbs.count >= 30 else { return nil }
        dbs.sort()
        func pct(_ p: Double) -> Float { dbs[min(dbs.count - 1, max(0, Int((Double(dbs.count - 1) * p).rounded())))] }
        return RoomNoise(floorDB: pct(0.10), speechDB: pct(0.90))
    }
}
