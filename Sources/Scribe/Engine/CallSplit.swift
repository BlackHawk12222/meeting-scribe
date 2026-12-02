// CallSplit.swift (0.8)
// Room vs call. A meeting records the Mac's microphone (the room) and the Mac's sound (the people
// on a call) separately; Recorder mixes them for playback and also keeps the call track, aligned
// to the meeting file, as "<name>.call.wav". The two are diarized SEPARATELY, so a voice on the
// call can never be merged with someone in the room, then the timelines are merged:
//   • room audio = the meeting mix minus the call track (the mix is their plain sum), so the room
//     diarizer hears only the microphone;
//   • call speakers get keys starting with "call:" and SpeakerCluster.isCall = true (the UI shows a
//     small "call" label);
//   • where a call speaker talks, the call wins: the mic often hears the call through the Mac's
//     speakers, and that echo must not become a second "room" person. Room speech at exactly the
//     same moment as call speech is therefore credited to the call speaker.

import Foundation
import FluidAudio

enum CallSplit {
    static let keyPrefix = "call:"
    static func isCallKey(_ key: String) -> Bool { key.hasPrefix(keyPrefix) }
    static func callKey(_ key: String) -> String { isCallKey(key) ? key : keyPrefix + key }

    /// The aligned call track next to a meeting file.
    static func sidecarURL(for meetingURL: URL) -> URL {
        meetingURL.deletingPathExtension().appendingPathExtension("call.wav")
    }

    /// The call track carries speech worth diarizing (not just silence or a notification ding):
    /// at least `minSeconds` of 100 ms frames above -45 dBFS RMS.
    static func hasSpeech(_ call: [Float], minSeconds: Double = 2) -> Bool {
        let frame = 1_600
        var loud = 0
        var i = 0
        while i + frame <= call.count {
            var s: Float = 0
            for k in i..<(i + frame) { s += call[k] * call[k] }
            if (s / Float(frame)).squareRoot() > 0.0056 { loud += 1 }      // -45 dBFS
            i += frame
        }
        return Double(loud) * 0.1 >= minSeconds
    }

    /// Microphone only: the mix minus the call (same length as the mix).
    static func roomAudio(mix: [Float], call: [Float]) -> [Float] {
        var out = mix
        for i in 0..<min(mix.count, call.count) { out[i] -= call[i] }
        return out
    }

    typealias Seg = (start: Double, end: Double, label: String)

    /// Room turns minus the call turns' time, plus the call turns (keys prefixed), sorted.
    static func merge(room: [Seg], call: [Seg], minPiece: Double = 0.3) -> [Seg] {
        let callTimes = call.map { ($0.start, $0.end) }
        var out: [Seg] = []
        for r in room {
            for p in WordsFirst.subtract((r.start, r.end), callTimes) where p.1 - p.0 >= minPiece {
                out.append((p.0, p.1, r.label))
            }
        }
        out += call.map { (start: $0.start, end: $0.end, label: callKey($0.label)) }
        return out.sorted { $0.start < $1.start }
    }

    static func merge(room: [TimedSpeakerSegment], call: [TimedSpeakerSegment]) -> [TimedSpeakerSegment] {
        let a = room.map { (start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), label: $0.speakerId) }
        let b = call.map { (start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), label: $0.speakerId) }
        return merge(room: a, call: b).map {
            TimedSpeakerSegment(speakerId: $0.label, embedding: [], startTimeSeconds: Float($0.start),
                                endTimeSeconds: Float($0.end), qualityScore: 1)
        }
    }

    /// Call clusters with "call:" keys and the call mark.
    static func markCall(_ clusters: [SpeakerCluster]) -> [SpeakerCluster] {
        clusters.map { c in
            var c = c
            c.key = callKey(c.key)
            c.isCall = true
            return c
        }
    }
}
