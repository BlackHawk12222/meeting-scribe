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
