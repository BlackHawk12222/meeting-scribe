// Models.swift
// The plain data the app saves to disk. Everything here is `Codable`, which means
// Swift can turn it into JSON and back with one line (see Storage/Store.swift).

import Foundation

/// One "fingerprint" of a person's voice: a list of 256 numbers (an embedding)
/// that the speaker model produced from a few seconds of that person talking.
/// Two clips of the same person give embeddings that point in nearly the same
/// direction, so we compare them with cosine similarity (see VoiceMath.swift).
struct VoiceSample: Codable, Hashable {
    var vector: [Float]
    /// Which meeting (and which speaker cluster in it) this sample came from,
    /// so we can undo it if you re-label that speaker later.
    var meetingID: UUID?
    var clusterKey: String?
    var addedAt: Date
}

/// A person in your voice library (a teammate, a coach...).
struct Person: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var samples: [VoiceSample] = []
    var colorIndex: Int = 0

    /// How many different meetings taught us this voice.
    var meetingCount: Int { Set(samples.compactMap(\.meetingID)).count }
}

/// One transcribed word with its time (kept so speakers can be re-split without re-transcribing).
struct Word: Codable, Hashable {
    var start: Double
    var end: Double
    var text: String
    /// 0.8: how sure the speech model was (0...1, the lowest of the word's pieces). nil in
    /// meetings processed before 0.8. Shown as lighter text when low (see UnsureWords).
    var confidence: Float? = nil
}

/// One line of the transcript: who said what, and when.
struct Utterance: Codable, Identifiable, Hashable {
    var id = UUID()
    var start: Double      // seconds from the start of the recording
    var end: Double
    var speakerKey: String // the diarizer's label inside this meeting, e.g. "S2"
    var text: String
    var fromRoomMic: Bool? = nil
}

/// A voice the diarizer found inside ONE meeting ("S1", "S2"...).
/// The diarizer only knows the voices are different; the voice library
/// is what turns "S2" into "Sam".
struct SpeakerCluster: Codable, Identifiable, Hashable {
    var id: String { key }
    var key: String
    var talkSeconds: Double
    /// Average embedding of this voice in this meeting (used for matching).
    var centroid: [Float]
    /// Embeddings of this voice's longest turns (added to the library when you confirm).
    var spanEmbeddings: [[Float]]

    /// Who we think it is.
    var personID: UUID?
    /// How similar the voice was to that person (0...1, higher = more alike).
    var matchScore: Float?
    /// true = you named or confirmed it, so the library learned from it.
    var confirmed: Bool = false
    /// A weaker guess shown as "Maybe Sam?" when we are not sure enough to auto-label.
    var suggestedPersonID: UUID?
    /// 0.8: this voice came from the Mac's sound (someone on a call), not the room microphone.
    /// nil in meetings processed before 0.8 (treated as room).
    var isCall: Bool? = nil
    /// 0.9.2 Background (BackgroundSpeakers.swift): why this speaker is folded away (nil = it isn't,
    /// unless "Only people I named" folds it).
    var background: BackgroundMark? = nil
    /// The ignored voice it matched (when `background == .ignoredVoice`).
    var ignoredVoiceID: UUID? = nil
    /// You brought this speaker back: no rule folds it again.
    var keepInForeground: Bool? = nil
    /// Preview: signs this is an announcer / PA / TV (suggestion only).
    var announcerGuess: AnnouncerGuess? = nil
}

enum MeetingStatus: String, Codable {
    case recorded, processing, done, failed
}

/// A recorded input retained next to the meeting for replay and reprocessing.
struct SavedMeetingInput: Codable, Hashable {
    var fileName: String
    var speakerName: String
    var isRoomBackup: Bool? = nil
    var gaps: [MeetingMicGap]? = nil
}

struct Meeting: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var date: Date
    var duration: Double
    /// File name inside the app's Audio folder.
    var audioFileName: String
    var status: MeetingStatus = .recorded
    var errorMessage: String?
    var utterances: [Utterance] = []
    var clusters: [SpeakerCluster] = []
    /// Timed words from the speech-to-text model (optional so older files still load).
    var words: [Word]?
    /// nil = the model decides how many people talked; a number = you told it.
    var speakerCount: Int?
    /// How long transcription + speaker detection took (for the "x times faster than real time" readout).
    var processingSeconds: Double?
    /// Summary, key points and action items (made after processing; optional so older files still load).
    var notes: MeetingNotes?
    /// nil keeps the legacy speaker-detection pipeline. Blank names are playback-only inputs.
    var assignedMicTracks: [SavedMeetingInput]? = nil
    var microphoneSpeakerNames: [String: String]? = nil
}

/// One thing someone has to do after a meeting.
struct ActionItem: Codable, Hashable, Identifiable {
    var id = UUID()
    var task: String
    /// A speaker name from the transcript ("Sam"), "Team (...)", "Asked by ...", or "Unassigned".
    var owner: String
    var done: Bool = false
}

struct MeetingNotes: Codable, Hashable {
    var summary: String
    var keyPoints: [String]
    var actionItems: [ActionItem]
    /// Who wrote these notes: Apple Intelligence (on-device) or the no-AI picker.
    var method: CleanupMethod
    var createdAt: Date
    var seconds: Double
    /// A short note shown under the notes ("Quick notes picked from the transcript").
    var note: String?
    /// 0.9: what the group decided ("We'll ship on Friday"). nil in notes made before 0.9.
    var decisions: [String]? = nil
    /// 0.9.2: the Background speakers left out when these notes were written (nil = before 0.9.2).
    var leftOut: [String]? = nil
}

/// One finished dictation (kept so you can copy it again if pasting didn't work).
struct DictationEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var text: String
    var raw: String
    var method: CleanupMethod
    var audioSeconds: Double
    /// Time from releasing the key to the text being ready.
    var latencySeconds: Double
    /// 0.7.3: the app the text went into (front app when you started talking). nil for older
    /// entries, which count as "Other" in the per-app stats.
    var appBundleID: String? = nil
    var appName: String? = nil
    /// 0.7.3: the Style used (natural / polished / exact). nil = before styles existed.
    var style: String? = nil

    /// Words in the final text (what the stats count).
    var wordCount: Int { text.split(whereSeparator: { $0.isWhitespace }).count }
}
