// Store+Background.swift
// 0.9.2: "Not important", "Always ignore this voice", the ignored-voices list, and the announcer
// guess (rules in Engine/BackgroundSpeakers.swift). Nothing is ever deleted: a speaker in Background
// keeps every line; notes are re-made without them.

import Foundation

extension Store {
    /// What a speaker's Background state was, so a change can be undone exactly.
    struct BackgroundState: Equatable {
        var meetingID: UUID
        var key: String
        var background: BackgroundMark?
        var ignoredVoiceID: UUID?
        var keepInForeground: Bool?
    }

    func backgroundState(meetingID: UUID, key: String) -> BackgroundState? {
        guard let i = index(of: meetingID), let c = meetings[i].clusters.first(where: { $0.key == key }) else { return nil }
        return BackgroundState(meetingID: meetingID, key: key, background: c.background,
                               ignoredVoiceID: c.ignoredVoiceID, keepInForeground: c.keepInForeground)
    }

    /// Is this speaker folded into Background right now?
    func isBackground(meetingID: UUID, key: String) -> Bool {
        guard let m = meetings.first(where: { $0.id == meetingID }),
              let c = m.clusters.first(where: { $0.key == key }) else { return false }
        return BackgroundSpeakers.isBackground(c, in: m, onlyNamed: BackgroundSpeakers.onlyNamed)
    }

    /// "Not important" (on = true) or "Bring back" (on = false). Returns the state before, for Undo.
    @discardableResult
    func setNotImportant(meetingID: UUID, key: String, _ on: Bool, remakeNotes: Bool = true) -> BackgroundState? {
        guard let before = backgroundState(meetingID: meetingID, key: key), let i = index(of: meetingID),
              let k = meetings[i].clusters.firstIndex(where: { $0.key == key }) else { return nil }
        if on {
            meetings[i].clusters[k].background = .notImportant
            meetings[i].clusters[k].keepInForeground = nil
        } else {
            meetings[i].clusters[k].background = nil
            meetings[i].clusters[k].ignoredVoiceID = nil
            meetings[i].clusters[k].keepInForeground = true
        }
        meetings[i].clusters[k].announcerGuess?.dismissed = true
        backgroundChanged(meetingID, remakeNotes: remakeNotes)
        return before
    }

    /// Put a speaker's Background state back exactly as it was (Undo).
    func restoreBackground(_ s: BackgroundState, remakeNotes: Bool = true) {
        guard let i = index(of: s.meetingID), let k = meetings[i].clusters.firstIndex(where: { $0.key == s.key }) else { return }
        meetings[i].clusters[k].background = s.background
        meetings[i].clusters[k].ignoredVoiceID = s.ignoredVoiceID
        meetings[i].clusters[k].keepInForeground = s.keepInForeground
        backgroundChanged(s.meetingID, remakeNotes: remakeNotes)
    }

    /// "Always ignore this voice": save the voice and fold this speaker. Returns the new voice id.
    @discardableResult
    func alwaysIgnore(meetingID: UUID, key: String, remakeNotes: Bool = true) -> UUID? {
        guard let i = index(of: meetingID), let k = meetings[i].clusters.firstIndex(where: { $0.key == key }) else { return nil }
        let c = meetings[i].clusters[k]
        let vectors = (c.spanEmbeddings.isEmpty ? [c.centroid] : c.spanEmbeddings).filter { !$0.isEmpty }.map(VoiceMath.normalize)
        guard !vectors.isEmpty else { return nil }
        let m = meetings[i]
        let when = m.date.formatted(.dateTime.month(.abbreviated).day())
        let title = m.title.isEmpty ? "a meeting" : m.title
        let voice = IgnoredVoice(label: "\(displayName(m, key: key)) · \(title), \(when)", samples: Array(vectors.prefix(VoiceMatcher.maxSamplesPerPerson)),
                                 embeddingModel: SpeakerEmbeddingModel.active.rawValue, addedAt: Date())
        ignoredVoices.append(voice)
        meetings[i].clusters[k].background = .ignoredVoice
        meetings[i].clusters[k].ignoredVoiceID = voice.id
        meetings[i].clusters[k].keepInForeground = nil
        meetings[i].clusters[k].announcerGuess?.dismissed = true
        backgroundChanged(meetingID, remakeNotes: remakeNotes)
        return voice.id
    }

    /// Settings › Ignored voices › Un-ignore: forget the voice and unfold every speaker it folded.
    func unignoreVoice(_ id: UUID, remakeNotes: Bool = true) {
        ignoredVoices.removeAll { $0.id == id }
        var touched: [UUID] = []
        for i in meetings.indices {
            var changed = false
            for k in meetings[i].clusters.indices where meetings[i].clusters[k].ignoredVoiceID == id {
                if meetings[i].clusters[k].background == .ignoredVoice { meetings[i].clusters[k].background = nil }
                meetings[i].clusters[k].ignoredVoiceID = nil
                changed = true
            }
            if changed { touched.append(meetings[i].id) }
        }
        save()
        for m in touched { backgroundChanged(m, remakeNotes: remakeNotes) }
    }

    func dismissAnnouncerGuess(meetingID: UUID, key: String) {
        guard let i = index(of: meetingID), let k = meetings[i].clusters.firstIndex(where: { $0.key == key }) else { return }
        meetings[i].clusters[k].announcerGuess?.dismissed = true
        save()
    }

    /// After processing: fold speakers that match an ignored voice, and make the announcer guess.
    /// `samples` (the recording) adds the "thin, loudspeaker-like sound" sign; nil = turns only.
    func applyBackgroundRules(to id: UUID, samples: [Float]?) {
        guard let i = index(of: id) else { return }
        BackgroundSpeakers.applyIgnored(&meetings[i], ignored: ignoredVoices)
        var band: [String: Double] = [:]
        if let samples {
            for c in meetings[i].clusters {
                let spans = meetings[i].utterances.filter { $0.speakerKey == c.key }.map { $0.start..<$0.end }
                if let r = BackgroundSpeakers.outOfBandRatio(samples, spans: spans) { band[c.key] = r }
            }
        }
        let guesses = BackgroundSpeakers.guess(meetings[i], band: band)
        for k in meetings[i].clusters.indices {
            let key = meetings[i].clusters[k].key
            let old = meetings[i].clusters[k].announcerGuess
            if var g = guesses[key] {
                g.dismissed = old?.dismissed ?? false
                meetings[i].clusters[k].announcerGuess = g
            } else {
                meetings[i].clusters[k].announcerGuess = nil
            }
        }
    }

    /// The notes were written with a different set of Background speakers than now.
    func notesLeftOutChanged(_ m: Meeting) -> Bool {
        guard let n = m.notes else { return false }
        let now = BackgroundSpeakers.keys(m, onlyNamed: BackgroundSpeakers.onlyNamed).sorted()
        return (n.leftOut ?? []) != now
    }

    private func backgroundChanged(_ id: UUID, remakeNotes: Bool) {
        save()
        syncMeeting(id)
        guard remakeNotes, let m = meetings.first(where: { $0.id == id }), m.notes != nil, notesLeftOutChanged(m) else { return }
        Task { await self.makeNotes(id) }
    }
}
