// SpeakerEmbedding.swift
// 0.9.2: which model turns a stretch of speech into a voice vector ("embedding") for Scribe's own
// voice work: each speaker's voiceprint in a meeting (SpeakerCluster.centroid / spanEmbeddings),
// My voice and named voices (VoiceLibrary), words-first turn assignment, call-voice merging and the
// dictation voice filter.
//
//  • WeSpeaker (256-d): the embedding inside FluidAudio's offline diarizer (pyannote Community-1 +
//    WeSpeaker + VBx). Default.
//  • CAM++ v2 (192-d, FluidInference/campplus-coreml, beta upstream): FluidAudio 0.18.x's speaker
//    verification model. Upstream reports AMI within-meeting EER 2.85% (v2) vs 4.67% (v1).
//
// FluidAudio's VBx clustering itself only takes WeSpeaker (its PLDA is trained on those vectors), so
// the option changes the vectors Scribe computes AFTER clustering, not who-spoke-when inside FluidAudio.
// It is chosen from the AMI A/B in SelfTest092 (default changes only if DER is lower).
//
// Vectors from different models can't be compared, so a person's voiceprint is only ever matched
// against vectors from the model that made it (VoiceprintModel).

import Foundation
import FluidAudio

enum SpeakerEmbeddingModel: String, CaseIterable, Sendable, Hashable {
    case wespeaker
    case campPlusV2 = "campplus-v2"

    /// What a new install uses. 0.9.2 A/B (SelfTest092, runner): see BENCHMARKS.md section 0.9.2.
    static let defaultModel: SpeakerEmbeddingModel = .wespeaker

    /// Hidden setting (no UI): the model the user / a test asked for.
    static let requestedKey = "speakerEmbeddingModel"
    /// The model the saved voiceprints were made with. Changes only after a successful rebuild.
    static let activeKey = "voiceprintEmbeddingModel"

    static var requested: SpeakerEmbeddingModel {
        SpeakerEmbeddingModel(rawValue: UserDefaults.standard.string(forKey: requestedKey) ?? "") ?? defaultModel
    }

    /// The model every voice vector is made with right now (matches the saved voiceprints).
    static var active: SpeakerEmbeddingModel {
        SpeakerEmbeddingModel(rawValue: UserDefaults.standard.string(forKey: activeKey) ?? "") ?? .wespeaker
    }

    var dimension: Int { self == .wespeaker ? 256 : CampPlusEmbedder.embeddingDim }

    var title: String { self == .wespeaker ? "WeSpeaker" : "CAM++ v2" }
}
