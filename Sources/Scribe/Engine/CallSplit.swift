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

    // MARK: 0.8.1 call voices: merge a split voice back together

    /// Two call voices this alike (cosine of their mean embeddings) are one person. The call track
    /// is clean, close-mic audio, so a split there is the clusterer cutting one voice in two
    /// (0.8.0: 2 real call voices came out as 3, BENCHMARKS §M). Same person scored 0.59–0.86 and
    /// different people ≤ 0.35 on AMI (BENCHMARKS §A).
    static let sameVoiceCosine: Float = 0.5
    /// A call voice with less talk than this (seconds) is too small to be a person of its own when
    /// a bigger call voice exists: it joins the closest one.
    static let minVoiceSeconds = 3.0

    /// Merge call clusters that are the same voice (and fold tiny ones into the closest voice).
    /// Segments are re-keyed; the kept cluster gets the talk time and turn embeddings of both.
    static func mergeSameVoice(segments: [Seg], clusters: [SpeakerCluster],
                               threshold: Float = sameVoiceCosine,
                               minSeconds: Double = minVoiceSeconds) -> (segments: [Seg], clusters: [SpeakerCluster], merges: [String: String]) {
        var cl = clusters.sorted { $0.talkSeconds > $1.talkSeconds }
        var into: [String: String] = [:]          // merged key → kept key
        func absorb(_ small: Int, into big: Int) {
            into[cl[small].key] = cl[big].key
            for (k, v) in into where v == cl[small].key { into[k] = cl[big].key }
            cl[big].talkSeconds += cl[small].talkSeconds
            cl[big].spanEmbeddings += cl[small].spanEmbeddings
            if !cl[big].spanEmbeddings.isEmpty { cl[big].centroid = VoiceMath.mean(cl[big].spanEmbeddings) }
            cl.remove(at: small)
        }
        // 1. Same voice: the most alike pair first, again and again.
        while cl.count > 1 {
            var best: (Int, Int, Float)?
            for i in 0..<cl.count where !cl[i].centroid.isEmpty {
                for j in (i + 1)..<cl.count where !cl[j].centroid.isEmpty {
                    let c = VoiceMath.cosine(cl[i].centroid, cl[j].centroid)
                    if c >= threshold, c > (best?.2 ?? -2) { best = (i, j, c) }
                }
            }
            guard let b = best else { break }
            // i < j and the list is by talk time, so j is the smaller voice.
            absorb(b.1, into: b.0)
        }
        // 2. Tiny voices join the closest bigger one (or the biggest when no voice to compare).
        var k = cl.count - 1
        while k > 0 {
            if cl[k].talkSeconds < minSeconds {
                var target = 0
                if !cl[k].centroid.isEmpty {
                    var bestC: Float = -2
                    for t in 0..<k where !cl[t].centroid.isEmpty {
                        let c = VoiceMath.cosine(cl[k].centroid, cl[t].centroid)
                        if c > bestC { bestC = c; target = t }
                    }
                }
                absorb(k, into: target)
            }
            k -= 1
        }
        let segs = segments.map { s -> Seg in (s.start, s.end, into[s.label] ?? s.label) }
        return (segs, cl.sorted { $0.talkSeconds > $1.talkSeconds }, into)
    }

    /// A merged-away voice can hold turns of two people (the clusterer mixed them). Each of its
    /// turns that has its own embedding goes to the kept voice it sounds most like (centroids of
    /// the kept voices from before the merge). `original` = the turns before merging, `merged` =
    /// after (same order); `embeddings` by turn index.
    static func reassign(original: [Seg], merged: [Seg], merges: [String: String],
                         embeddings: [Int: [Float]], centroids: [String: [Float]]) -> [Seg] {
        guard !centroids.isEmpty else { return merged }
        var out = merged
        for (i, s) in original.enumerated() where merges[s.label] != nil && i < out.count {
            guard let e = embeddings[i], !e.isEmpty else { continue }
            var best: (String, Float)?
            for (k, c) in centroids {
                let v = VoiceMath.cosine(e, c)
                if v > (best?.1 ?? -2) { best = (k, v) }
            }
            if let b = best { out[i].label = b.0 }
        }
        return out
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
