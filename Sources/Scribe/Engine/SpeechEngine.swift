// SpeechEngine.swift
// The "brain": turns audio into text.
//
// MEETINGS (whole recording, after you press Stop):
//  1. Diarization  ("who spoke when")   -> FluidAudio OfflineDiarizerManager
//     (pyannote Community-1 segmentation + WeSpeaker voice embeddings + VBx clustering)
//  2. Transcription ("what was said")   -> FluidAudio Parakeet TDT 0.6B (v2 English or v3 multilingual)
//  3. Merge: every word gets the speaker who was talking at that moment.
//  4. Voice embeddings for each speaker -> used by VoiceLibrary to put names on them.
//
// DICTATION (a few seconds, while you hold the hotkey) -> `dictate(samples:)` below:
//  1. Silero VAD finds the parts with speech; silence before/after/between is cut out.
//  2. Parakeet turns the speech into text (it already adds punctuation + capitals).
//  (Cleanup and pasting happen in Dictation/, not here.)
//
// All models run on-device with Core ML (Neural Engine / GPU / CPU).
// They download once (~465 MB for dictation, +22 MB speaker models for meetings) into
// Application Support and then work offline. Engine/ModelStore.swift decides what to download.

import Foundation
import FluidAudio
@preconcurrency import CoreML
import os

/// Timing logs. See them live: Console.app → search "Scribe", or
///   log stream --predicate 'subsystem == "com.blackhawk12222.Scribe"' --level info
/// Signposts show up in Instruments (Points of Interest).
enum Perf {
    static let log = Logger(subsystem: "com.blackhawk12222.Scribe", category: "perf")
    static let signposter = OSSignposter(subsystem: "com.blackhawk12222.Scribe", category: .pointsOfInterest)
}

/// How the diarizer should decide how many people there are.
struct DiarizerSetting: Hashable, Sendable {
    /// nil = let the model decide ("Auto"). A number = "there were exactly N people".
    var speakers: Int? = nil
    // Advanced clustering knobs (used by the self-test to compare settings).
    var threshold: Double? = nil
    var fa: Double? = nil
    var fb: Double? = nil
    /// true = one speaker at a time (every word maps to exactly one person). false = keep
    /// overlapping speech (two people at once), which scores better but needs a "main speaker"
    /// pick before words are attached.
    var exclusive: Bool = true
    /// 0.9.2: the model for Scribe's own voice vectors (cluster voiceprints, words-first, call
    /// merge). nil = `SpeakerEmbeddingModel.active`. FluidAudio's VBx clustering always uses
    /// WeSpeaker internally (SpeakerEmbedding.swift), so this never changes the diarizer itself.
    var embedding: SpeakerEmbeddingModel? = nil

    static let auto = DiarizerSetting()
    /// The same setting without the embedding choice: one FluidAudio diarizer serves both.
    var diarizerKey: DiarizerSetting { var k = self; k.embedding = nil; return k }
    static let defaultFa = 0.2

    var label: String {
        var parts: [String] = []
        if let s = speakers { parts.append("exactly\(s)") }
        if let t = threshold { parts.append("thr\(t)") }
        if let a = fa { parts.append("Fa\(a)") }
        if let b = fb { parts.append("Fb\(b)") }
        if !exclusive { parts.append("overlap") }
        if let e = embedding, e != .wespeaker { parts.append(e.rawValue) }
        return parts.isEmpty ? "auto" : parts.joined(separator: "_")
    }

    var config: OfflineDiarizerConfig {
        var c = OfflineDiarizerConfig()
        // 0.8.6: 8 segmentation windows per Core ML call instead of 32. FluidAudio's docs: same
        // output, about the same speed per window, peak memory ~100 MB instead of ~400 MB.
        c.segmentation.batchSize = 8
        // One speaker at a time, so every word maps to exactly one person.
        c.exclusiveSegments = exclusive
        if let t = threshold { c.clusteringThreshold = t }
        // Fa = how much the clustering trusts the voice evidence. FluidAudio's default (0.07)
        // merged different people into one speaker on our 5-minute test meetings; 0.2 found
        // more of the real speakers with equal or lower DER (GitHub Mac runner self-test,
        // 3 AMI clips — see BENCHMARKS.md). So "Auto" uses 0.2.
        c.Fa = fa ?? Self.defaultFa
        if let b = fb { c.Fb = b }
        if let s = speakers { c = c.withSpeakers(exactly: s) }
        return c
    }
}

/// Which speech-to-text model to use (Settings > Model). All are NVIDIA Parakeet TDT 0.6B
/// variants converted to Core ML by FluidAudio. Why these and not Whisper: see BENCHMARKS.md.
enum SpeechModel: String, CaseIterable, Identifiable, Sendable {
    case english = "v2"        // default ("Fast"): most accurate for English in our tests so far
    case multilingual = "v3"   // 25 European languages, auto-detected
    case accurate = "ultra"    // Parakeet Ultra (post-trained v3); offered only if it measured better

    var id: String { rawValue }
    var version: AsrModelVersion {
        switch self {
        case .english: return .v2
        case .multilingual: return .v3
        case .accurate: return .ultra
        }
    }
    var componentID: String {
        switch self {
        case .english: return "asr-v2"
        case .multilingual: return "asr-v3"
        case .accurate: return "asr-ultra"
        }
    }
    var title: String {
        switch self {
        case .english: return "Fast · Parakeet v2 (English)"
        case .multilingual: return "Parakeet v3 · 25 languages"
        case .accurate: return "Accurate · Parakeet Ultra"
        }
    }
    var detail: String {
        switch self {
        case .english: return SpeechModel.fastDetail
        case .multilingual: return "Use if you speak Spanish, German, French… Measured 5.0% word errors on our English test set (sandbox)."
        case .accurate: return SpeechModel.accurateDetail
        }
    }
    /// Filled in from the runner measurements (BENCHMARKS.md, section G).
    static let fastDetail = "Best speed. Default for English."
    static let accurateDetail = "Larger model (+630 MB download). Measured on GitHub's Mac runner — see BENCHMARKS.md."
    /// Whether Settings shows the "Accurate" choice. Set from the measured comparison (0.5).
    static let offerAccurate = false
    static var choices: [SpeechModel] { offerAccurate ? [.english, .accurate, .multilingual] : [.english, .multilingual] }

    /// What the user picked in Settings (stored in UserDefaults under "speechModel").
    static var current: SpeechModel {
        let m = SpeechModel(rawValue: UserDefaults.standard.string(forKey: "speechModel") ?? "") ?? .english
        return choices.contains(m) ? m : .english
    }
}

/// Builds the meeting status line from the two parallel jobs.
actor MeetingProgress {
    let report: (@Sendable (String) -> Void)?
    private var speakerFraction: Double = 0
    private var transcriptDone = false
    init(report: (@Sendable (String) -> Void)?) { self.report = report }
    func speakers(_ done: Int, _ total: Int) {
        speakerFraction = total > 0 ? Double(done) / Double(total) : 0
        send()
    }
    func transcribed() { transcriptDone = true; send() }
    private func send() {
        if speakerFraction < 1 {
            report?("Finding speakers \(Int(speakerFraction * 100))% · then the transcript")
        } else {
            report?(transcriptDone ? "Writing notes…" : "Speakers found · transcribing…")
        }
    }
}

/// 0.8.6 perf probe: when each meeting phase ended (system uptime), so memory samples can be
/// split per phase. A few entries per meeting; nothing reads it outside the probe.
enum PhaseClock {
    nonisolated(unsafe) private static var marks: [(String, Double)] = []
    private static let lock = NSLock()
    static func mark(_ name: String) {
        let t = ProcessInfo.processInfo.systemUptime
        lock.lock(); marks.append((name, t)); if marks.count > 64 { marks.removeFirst(marks.count - 64) }; lock.unlock()
    }
    static func take() -> [(String, Double)] { lock.lock(); defer { marks = []; lock.unlock() }; return marks }
}

/// What one dictation produced, plus timings (the self-test prints these).
struct DictationTranscript: Sendable {
    var text: String
    var audioSeconds: Double      // how long you held the key
    var speechSeconds: Double     // what was left after cutting silence
    var vadSeconds: Double        // time spent finding speech
    var asrSeconds: Double        // time spent transcribing
    var vadMode: String = ""      // "single pass (live VAD)", "one pass", "incremental…" or "skipped (short clip)"
    var boostSeconds: Double = 0  // time the vocabulary helper (CTC) took
    var boostReplacements: [String] = []
    /// Tachys: "hit" (speculative pass reused), "miss", "full" (end not quiet yet), "off".
    var tachys: String = "off"
    /// 0.9.4: the word-level voice check (nil = not run).
    var voiceCheck: WordVoiceCheck.Report? = nil
}

actor SpeechEngine {
    static let shared = SpeechEngine()

    private var asr: AsrManager?
    /// A second manager on the SAME loaded model, so a dictation never waits
    /// behind a 30-minute meeting being transcribed.
    private var dictationAsr: AsrManager?
    private var loadedModel: SpeechModel?
    private var vad: VadManager?
    /// One diarizer per setting (they share the model files on disk).
    private var diarizers: [DiarizerSetting: OfflineDiarizerManager] = [:]

    var isReady: Bool { asr != nil && diarizers[.auto] != nil }
    var isDictationReady: Bool { dictationAsr != nil }
    var isMeetingReady: Bool { asr != nil && diarizers[.auto] != nil }

    /// Chorus practice (Family/Chorus.swift): read one short clip while nobody dictates. Touches
    /// nothing of a live recording.
    var isFreeForPractice: Bool { dictationAsr != nil && dictationsRunning == 0 && !liveActive }
    func readForPractice(_ audio: [Float]) async throws -> String {
        guard isFreeForPractice, let asr = dictationAsr else { throw EngineError.notReady }
        return try await Self.transcribeShort(asr, audio)
    }

    /// Load everything (dictation + meeting models). Used by the self-test.
    func prepare(model: SpeechModel = .current,
                 status: @escaping @Sendable (String, Double?) -> Void) async throws {
        try await prepareDictation(model: model, status: status)
        try await prepareMeetings(status: status)
        status("Ready", 1)
    }

    /// Step 1 — what dictation needs: Parakeet + the voice detector.
    /// The files are normally already on disk (ModelStore downloads them in parallel first),
    /// so FluidAudio only LOADS them here. If they're not, FluidAudio downloads them itself.
    ///
    /// Tachys (0.7.2.3): one load at a time. The app starts this at the very top of launch
    /// (`TachysEngine.startEarlyLoad`), before the window exists; the normal startup call then
    /// joins that same load instead of starting a second one. The loaded models stay resident.
    func prepareDictation(model: SpeechModel = .current, prewarm warm: Bool = true,
                          status: @escaping @Sendable (String, Double?) -> Void) async throws {
        if let l = dictationLoad, l.model == model {
            status("Loading \(model.title)…", nil)
            try await l.task.value
            return
        }
        let task = Task { try await self.prepareDictationNow(model: model, prewarm: warm, status: status) }
        dictationLoad = (model, task)
        defer { if dictationLoad?.task == task { dictationLoad = nil } }
        try await task.value
    }

    /// The load in flight (shared by the early launch load and the startup call).
    private var dictationLoad: (model: SpeechModel, task: Task<Void, Error>)?

    private func prepareDictationNow(model: SpeechModel, prewarm warm: Bool,
                                     status: @escaping @Sendable (String, Double?) -> Void) async throws {
        let t0 = Date()
        var changed = false
        if asr == nil || loadedModel != model {
            changed = true
            status("Loading \(model.title)…", nil)
            // 0.7.2: the voice detector loads at the same time as Parakeet (both from disk).
            let needVad = vad == nil
            async let vadLoad: VadManager? = needVad ? (try? await VadManager(config: VadConfig(defaultThreshold: 0.75))) : nil
            let tm = Date()
            // Tachys: explicit Core ML compute units (Neural Engine by default = FluidAudio's default),
            // and (0.7.2.3) the four Parakeet parts load at the same time instead of one by one.
            let (models, how) = try await Self.loadParakeet(model, configuration: TachysEngine.modelConfiguration(),
                                                            encoderUnits: TachysEngine.encoderComputeUnits,
                                                            parallel: TachysEngine.enabled, progressHandler: { p in
                switch p.phase {
                case .listing: status("Finding speech model files…", p.fractionCompleted)
                case .downloading: status("Downloading speech model…", p.fractionCompleted)
                case .compiling: status("Optimizing speech model for this Mac…", nil)
                }
            })
            lastParakeetLoad = how
            Perf.log.info("Parakeet Core ML load: \(Date().timeIntervalSince(tm) * 1000, format: .fixed(precision: 0))ms (\(how, privacy: .public); compute: \(TachysEngine.computeLabel, privacy: .public), encoder: \(TachysEngine.encoderComputeLabel, privacy: .public))")
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            let second = AsrManager(config: .default)
            try await second.loadModels(models)
            asr = manager
            dictationAsr = second
            loadedModel = model
            await applyDecodeVocabulary()
            if vad == nil, let v = await vadLoad { vad = v }
        }
        if vad == nil {
            status("Loading voice detector…", nil)
            // 0.75 = how sure Silero must be that a 256 ms slice is speech (FluidAudio's doc example).
            vad = try await VadManager(config: VadConfig(defaultThreshold: 0.75))
            changed = true
        }
        Perf.log.info("dictation models loaded in \(Date().timeIntervalSince(t0) * 1000, format: .fixed(precision: 0))ms")
        // Tachys: a dictation pressed while the models were loading starts NOW (its own pass warms
        // the model), instead of waiting behind the synthetic warm-up below.
        let fast = TachysEngine.enabled
        let someoneWaiting = fast && !dictationWaiters.isEmpty
        if fast { resumeDictationWaiters() }
        if warm && changed {
            status("Warming up…", nil)
            await prewarm(skipAsr: someoneWaiting)
        }
        resumeDictationWaiters()
        lastDictationActivity = Date()
        if changed && !tachysLaunchLogged {        // once per process: the launch, not a later model switch
        tachysLaunchLogged = true
        TachysEngine.record(launchReadyMs: Date().timeIntervalSince(TachysEngine.processStart) * 1000)
        // 0.9: also in scribe.log, so a real Mac can report it.
        AppLog.timing("launch→ready", ms: Date().timeIntervalSince(TachysEngine.processStart) * 1000,
                      detail: "process start → dictation models loaded\(warm && changed ? " + warmed" : "")")
        Perf.log.info("Tachys launch→ready: \(Date().timeIntervalSince(TachysEngine.processStart) * 1000, format: .fixed(precision: 0))ms (process start → dictation models loaded\(warm && changed ? " + warmed" : "", privacy: .public))")
        }
    }

    // MARK: Re-warm after idle (0.8.6)

    /// When the dictation copy of Parakeet last ran (a dictation, a speculative pass, a warm-up).
    private var lastDictationModelUse = Date.distantPast
    private var rewarming = false
    /// Idle longer than this → the press starts a short warm-up pass while you talk. Measured on
    /// the GitHub runner (virtual Mac, no Neural Engine): the first dictation after ~90 s idle took
    /// 1027 ms in Parakeet vs 283 ms right after (run 47129692366). A real Mac's Neural Engine may
    /// differ; the pass costs one ~3 s inference and only runs once per idle stretch.
    static let rewarmAfterIdle: TimeInterval = 20
    private(set) var rewarmsStarted = 0

    /// Called at the key press: if dictation sat idle, run Parakeet once on the warm-up clip in the
    /// background so the pass after release is warm. Never blocks the press.
    func rewarmIfIdle() {
        guard let dictationAsr, !rewarming,
              Date().timeIntervalSince(lastDictationModelUse) > Self.rewarmAfterIdle else { return }
        rewarming = true
        rewarmsStarted += 1
        lastDictationModelUse = Date()
        let audio = Self.cachedWarmupAudio
        Task {
            let t0 = Date()
            var st = TdtDecoderState.make(decoderLayers: await dictationAsr.decoderLayerCount)
            _ = try? await dictationAsr.transcribe(audio, decoderState: &st)
            Perf.log.info("rewarm after idle (dictation): \(Date().timeIntervalSince(t0) * 1000, format: .fixed(precision: 0))ms")
            self.rewarmDone()
        }
    }
    private func rewarmDone() { rewarming = false; lastDictationModelUse = Date() }

    // MARK: Background work waits for a quiet moment (0.8.7)

    /// Last sign of dictation: models ready, a press, live audio, a dictation starting or ending.
    private var lastDictationActivity = Date()
    private var dictationsRunning = 0
    /// Background model work (vocabulary helper, speaker models, meeting warm-up) starts only after
    /// dictation has been quiet this long. Runner (virtual Mac): the first 3 s dictation right after
    /// launch took 890-1037 ms (ASR) while that work loaded at the same time, vs 350-466 ms after.
    static let backgroundQuietSeconds: TimeInterval = 3
    /// …but never waits longer than this in total (hands-free dictation can run for minutes).
    static let backgroundMaxWaitSeconds: TimeInterval = 30

    func noteDictationActivity() { lastDictationActivity = Date() }

    /// Returns once dictation has been quiet for `backgroundQuietSeconds` (or after the max wait).
    func waitForDictationQuiet() async {
        let start = Date()
        while Date().timeIntervalSince(start) < Self.backgroundMaxWaitSeconds {
            let quiet = Date().timeIntervalSince(lastDictationActivity)
            if dictationsRunning == 0, quiet >= Self.backgroundQuietSeconds { return }
            let wait = max(0.1, Self.backgroundQuietSeconds - quiet)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
    private static let cachedWarmupAudio: [Float] = warmupAudio()

    // MARK: Waiting for the models (a dictation that started while they were loading)

    private var dictationWaiters: [CheckedContinuation<Void, Never>] = []

    private func resumeDictationWaiters() {
        guard dictationAsr != nil else { return }
        let w = dictationWaiters
        dictationWaiters = []
        for c in w { c.resume() }
    }

    /// Waits until the dictation model is loaded (true) or `timeout` seconds pass (false).
    func waitUntilDictationReady(timeout: Double) async -> Bool {
        if dictationAsr != nil { return true }
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            await self?.timeoutDictationWaiters()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in dictationWaiters.append(c) }
        timer.cancel()
        return dictationAsr != nil
    }

    private func timeoutDictationWaiters() {
        let w = dictationWaiters
        dictationWaiters = []
        for c in w { c.resume() }
    }

    /// Step 2 — what meetings add: the speaker (diarization) models. Loaded in the background
    /// after dictation is ready, or when the first meeting needs them.
    func prepareMeetings(status: @escaping @Sendable (String, Double?) -> Void) async throws {
        status("Loading speaker models…", nil)
        _ = try await diarizer(.auto)
    }

    // MARK: - Dictation

    // MARK: Live voice detection (runs WHILE you talk)
    //
    // v0.2 ran Silero VAD over the whole clip after you let go of the key. Now every
    // 256 ms slice of audio goes through the voice detector as it arrives, so when you
    // release the key only the last slice is left — the trim is basically done already.
    // The results are identical to the old one-pass VAD (same model, same order, same
    // state carried from slice to slice); only the timing changes.

    private var liveState = VadStreamState.initial()
    private var liveResults: [VadResult] = []
    private var livePending: [Float] = []
    private var liveActive = false
    private var liveDraining = false
    private var liveSession: UUID?
    /// All audio fed so far this session (to cut out finished sentences while you still talk).
    private var liveAudio: [Float] = []
    private var liveSegmentStart: Int?
    /// Sentences already transcribed WHILE the key was still held: (where it began and ended, the
    /// model's result). 0.9.4: the whole result (word timings too), for the word-level voice check.
    private var liveEarly: [(begin: Int, end: Int, task: Task<ASRResult, Error>)] = []
    /// 0.9.4 voice grid (WordVoiceCheck.swift): a voice vector for every 1.2 s window, every 0.5 s,
    /// computed while you talk so only the last second is left after release.
    private var grid = VoiceGrid()
    struct VoiceGrid {
        var on = false
        var windows: [WordVoiceCheck.GridWindow] = []
        var next = 0
        var inflight: Task<[WordVoiceCheck.GridWindow], Never>?
        var embedMs = 0.0
    }
    static let gridWindowSamples = Int(WordVoiceCheck.window * 16_000)
    static let gridHopSamples = Int(WordVoiceCheck.hop * 16_000)
    /// Tachys: the speculative final pass (see TachysEngine.swift).
    private var tachys = TachysEngine()
    /// True while dictate() catches the VAD up after release (no new speculation then).
    private var tachysReleasing = false
    private var tachysLaunchLogged = false

    /// How the voice detector cuts speech while you hold the key.
    /// 0.5 ("I pause while thinking", default on): a split needs ≥ 1.3 s of silence (0.4 used
    /// 0.5 s, which split sentences at every thinking pause), 0.3 s of audio is kept on each side
    /// of every speech part, and no part is ever force-cut at 14 s (FluidAudio's default cut point
    /// can fall inside a word). The parts are only used to trim silence: on release the whole
    /// utterance is transcribed in ONE pass (see `dictate`).
    static func segmentation(pauseTolerant: Bool = DictationSettings.pauseWhileThinking) -> VadSegmentationConfig {
        var seg = VadSegmentationConfig.default
        seg.minSpeechDuration = 0.3
        seg.speechPadding = 0.3
        seg.minSilenceDuration = pauseTolerant ? 1.3 : 0.5
        seg.maxSpeechDuration = 120
        return seg
    }
    static var vadSegmentation: VadSegmentationConfig { segmentation() }
    /// Silence put between speech parts when they're glued back together (pauses → ~0.3 s).
    static let glueGapSamples = 16_000 * 3 / 10
    /// Up to this much speech (after trimming), release = one pass over everything, so the model
    /// sees the whole sentence across your pauses. Longer: sentences finished while you talked
    /// are reused and joined with `TextCleanup.joinChunks` (splits only happen in ≥ 1.3 s silences).
    static let singlePassMaxSpeechSeconds = 25.0
    /// Sentences are transcribed early (while you still talk) only once this much audio exists,
    /// because anything up to `singlePassMaxSpeechSeconds` is redone in one pass anyway.
    static let earlyTranscribeAfterSeconds = 20.0

    /// Clips shorter than this skip the voice detector entirely (nothing much to trim, and
    /// running it would only add time).
    static let skipVadBelowSeconds = 5.0

    /// Fixed per recording (so a Settings change mid-recording can't mix two configs).
    private var liveConfig = SpeechEngine.segmentation()

    /// false = don't transcribe finished sentences while you talk (a Whisper engine is chosen:
    /// it always does one pass after release, so early Parakeet work would be wasted).
    private var liveEarlyEnabled = true

    func liveVadStart(session: UUID? = nil, earlyParts: Bool = true, rewarm: Bool = false, voiceGrid: Bool = false) {
        lastDictationActivity = Date()
        if rewarm { rewarmIfIdle() }
        liveEarlyEnabled = earlyParts
        liveConfig = Self.segmentation()
        liveState = VadStreamState.initial()
        liveResults = []
        livePending = []
        liveAudio = []
        liveSegmentStart = nil
        for e in liveEarly { e.task.cancel() }
        liveEarly = []
        liveSession = session
        liveActive = vad != nil
        tachys.reset(active: liveActive && earlyParts && TachysEngine.enabled)
        grid = VoiceGrid()
        grid.on = voiceGrid
    }

    /// `session`: only if that recording is still the live one (a newer press keeps its own state).
    func liveVadCancel(session: UUID? = nil) {
        guard session == nil || session == liveSession else { return }
        liveActive = false
        livePending = []
        liveResults = []
        liveAudio = []
        liveSegmentStart = nil
        for e in liveEarly { e.task.cancel() }
        liveEarly = []
        liveSession = nil
        tachys.reset(active: false)
    }

    /// Feed microphone audio (16 kHz mono) as it's recorded.
    func liveVadFeed(_ samples: [Float]) async {
        guard liveActive else { return }
        lastDictationActivity = Date()
        livePending += samples
        liveAudio += samples
        gridPump()
        guard !liveDraining else { return }        // another call is already working through the queue
        liveDraining = true
        defer { liveDraining = false }
        while liveActive, livePending.count >= VadManager.chunkSize, let vad {
            let chunk = Array(livePending.prefix(VadManager.chunkSize))
            livePending.removeFirst(VadManager.chunkSize)
            await vadStep(vad, chunk)
        }
    }

    private func vadStep(_ vad: VadManager, _ chunk: [Float], end: Int? = nil) async {
        guard let r = try? await vad.processStreamingChunk(chunk, state: liveState, config: liveConfig) else {
            liveActive = false          // fall back to the one-pass VAD for this clip
            return
        }
        liveState = r.state
        liveResults.append(VadResult(probability: r.probability, isVoiceActive: r.probability >= 0.5,
                                     processingTime: 0, outputState: r.state.modelState))
        if tachys.active {
            tachys.observe(sliceEnd: end ?? min(liveResults.count * VadManager.chunkSize, liveAudio.count), probability: r.probability)
            await tachysSpeculate()
        }
        // A sentence just ended (≥ 0.5 s of silence) while you're still holding the key:
        // transcribe it NOW, so at release only the last bit is left.
        if let ev = r.event {
            if ev.isStart {
                liveSegmentStart = ev.sampleIndex
            } else if ev.isEnd, let start = liveSegmentStart, let asr = dictationAsr {
                liveSegmentStart = nil
                // From where the previous early part ended (or the start), so nothing is skipped.
                _ = start
                let begin = liveEarly.last?.end ?? 0
                let end = min(ev.sampleIndex, liveAudio.count)
                if liveEarlyEnabled, end - begin >= 16_000 * 3 / 4, liveAudio.count >= Int(Self.earlyTranscribeAfterSeconds * 16_000) {
                    let audio = Array(liveAudio[begin..<end])
                    let task = Task { try await Self.transcribeShortResult(asr, audio) }
                    liveEarly.append((begin: begin, end: end, task: task))
                    Perf.log.info("early sentence: \(Double(end - begin) / 16_000, format: .fixed(precision: 1))s sent to ASR while still talking")
                }
            }
        }
    }

    // MARK: Tachys (speculative final pass, see TachysEngine.swift)

    /// The exact array the one-pass release path feeds Parakeet for `samples` (VAD trim from the
    /// live results, glue, pad to 1 s). Used for the speculative pass; dictate() builds the same.
    private func tachysInput(_ samples: [Float], results: [VadResult], config: VadSegmentationConfig) async -> [Float] {
        var segments: [VadSegment] = []
        if let vad, Double(samples.count) / 16_000 >= Self.skipVadBelowSeconds {
            let chunk = VadManager.chunkSize
            let n = (samples.count + chunk - 1) / chunk
            guard results.count >= n else { return [] }
            segments = await vad.segmentSpeech(from: Array(results.prefix(n)), totalSamples: samples.count, config: config)
        }
        var parts: [[Float]] = []
        for seg in segments {
            let a = max(0, min(seg.startSample(sampleRate: 16_000), samples.count))
            let b = max(a, min(seg.endSample(sampleRate: 16_000), samples.count))
            if b > a { parts.append(Array(samples[a..<b])) }
        }
        var speech = parts.isEmpty ? samples : Self.glue(parts)
        if speech.count < 16_000 { speech += [Float](repeating: 0, count: 16_000 - speech.count) }
        return speech
    }

    /// Called after every live VAD slice: once the end of speech has been quiet for the tail pad,
    /// transcribe what the release would transcribe, in the background.
    private func tachysSpeculate() async {
        guard tachys.active, !tachysReleasing, liveEarlyEnabled, let asr = dictationAsr,
              let c = tachys.cut(available: liveAudio.count), c <= TachysEngine.maxSpeculativeSamples,
              tachys.speculation?.cut != c else { return }
        let mySession = liveSession
        let audio = Array(liveAudio[..<c])
        let input = await tachysInput(audio, results: liveResults, config: liveConfig)
        // The recording may have been cancelled/restarted (or sped past) while we awaited.
        guard tachys.active, liveSession == mySession, !input.isEmpty, tachys.speculation?.cut != c else { return }
        let task = Task { () throws -> ASRResult in
            var st = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            return try await asr.transcribe(input, decoderState: &st)
        }
        tachys.speculation = TachysEngine.Speculation(cut: c, input: input, task: task, startedAt: Date())
        lastDictationModelUse = Date()
        tachys.speculationsStarted += 1
        Perf.log.info("Tachys: speculative pass #\(self.tachys.speculationsStarted) on \(Double(c) / 16_000, format: .fixed(precision: 2))s while the key is held")
    }

    /// The user had already stopped talking when they let go (so the 150 ms tail wait is useless).
    func tachysQuietNow() -> Bool { liveActive && tachys.active && tachys.quietAtEnd }

    /// Self-test: wait for the running speculative pass (simulates the user still holding the key).
    func tachysWaitForSpeculation() async -> Bool {
        guard let spec = tachys.speculation else { return false }
        _ = try? await spec.task.value
        return true
    }

    /// Why a 2 s clip costs about as much as a 15 s one: FluidAudio 0.18.3 pads every Parakeet
    /// call up to its fixed 15 s encoder window (AsrManager+Transcription: padAudioIfNeeded to
    /// ASRConstants.maxModelSamples). Parakeet v2's Encoder.mlmodelc has ONE shape, so there is
    /// no shorter window to pick. FluidAudio does run shorter windows ("encoder ladder":
    /// enc_5040ms / enc_10160ms / enc_15000ms) but only for models that ship a multifunction
    /// encoder — today that's Phonon-2 (English re-train of v3, ~360 MB, macOS 15+, ~3 min first
    /// ANE compile). The streaming variants (Parakeet EOU 120M, Unified 0.6B 320–2080 ms) are
    /// separate models too. Switching = a model change, not a code tweak; not done in 0.3.
    private static func transcribeShort(_ asr: AsrManager, _ audio: [Float]) async throws -> String {
        try await transcribeShortResult(asr, audio).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func transcribeShortResult(_ asr: AsrManager, _ audio: [Float]) async throws -> ASRResult {
        var a = audio
        if a.count < 16_000 { a += [Float](repeating: 0, count: 16_000 - a.count) }
        var st = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        return try await asr.transcribe(a, decoderState: &st)
    }

    // MARK: 0.9.4 voice grid + word-level voice check (WordVoiceCheck.swift)

    /// Embeds the next finished windows (≤ 4 per batch) while the key is held. One batch at a time.
    private func gridPump() {
        guard grid.on, grid.inflight == nil, grid.next + Self.gridWindowSamples <= liveAudio.count else { return }
        var starts: [Int] = []
        while starts.count < 4, grid.next + Self.gridWindowSamples <= liveAudio.count {
            starts.append(grid.next)
            grid.next += Self.gridHopSamples
        }
        let base = starts[0]
        let slice = Array(liveAudio[base..<(starts[starts.count - 1] + Self.gridWindowSamples)])
        let task = Task { await self.gridEmbed(slice, base: base, starts: starts) }
        grid.inflight = task
        Task { let w = await task.value; await self.gridCollect(task, w) }
    }

    private func gridCollect(_ task: Task<[WordVoiceCheck.GridWindow], Never>, _ w: [WordVoiceCheck.GridWindow]) {
        guard grid.on, grid.inflight == task else { return }
        grid.inflight = nil
        grid.windows += w
        if w.isEmpty { grid.on = false }      // the speaker model failed: the check skips this take
        gridPump()
    }

    /// Voice vectors for windows starting at `starts` (samples, recording time) of `slice` (from `base`).
    private func gridEmbed(_ slice: [Float], base: Int, starts: [Int]) async -> [WordVoiceCheck.GridWindow] {
        let t0 = Date()
        let spans = starts.map { s -> Range<Double> in
            Double(s - base) / 16_000..<Double(s - base + Self.gridWindowSamples) / 16_000
        }
        guard let v = try? await vectors(samples: slice, spans: spans), v.count == starts.count else { return [] }
        grid.embedMs += Date().timeIntervalSince(t0) * 1000
        return zip(starts, v).map { WordVoiceCheck.GridWindow(center: Double($0 + Self.gridWindowSamples / 2) / 16_000, vector: $1) }
    }

    /// The whole grid for `samples`: what was embedded live, the batch still running, then the rest.
    private func gridComplete(have: [WordVoiceCheck.GridWindow], inflight: Task<[WordVoiceCheck.GridWindow], Never>?,
                              next: Int, samples: [Float]) async -> [WordVoiceCheck.GridWindow] {
        var w = have
        if let inflight { w += await inflight.value }
        var starts: [Int] = []
        var s = next
        while s + Self.gridWindowSamples <= samples.count { starts.append(s); s += Self.gridHopSamples }
        // The last word: one more window ending at the end of the take when > 0.25 s isn't covered.
        let covered = s - Self.gridHopSamples + Self.gridWindowSamples      // end of the last window so far
        let lastStart = max(0, samples.count - Self.gridWindowSamples)
        if (w.isEmpty && starts.isEmpty) || samples.count - covered > Self.gridHopSamples / 2 {
            starts.append(lastStart)
        }
        var i = 0
        while i < starts.count {
            let batch = Array(starts[i..<min(starts.count, i + 8)])
            let base = batch[0]
            let end = min(samples.count, batch[batch.count - 1] + Self.gridWindowSamples)
            let slice = Array(samples[base..<end])
            let spans = batch.map { st -> Range<Double> in
                Double(st - base) / 16_000..<Double(min(samples.count, st + Self.gridWindowSamples) - base) / 16_000
            }
            guard let v = try? await vectors(samples: slice, spans: spans), v.count == batch.count else { return [] }
            w += zip(batch, v).map { st, vec in
                WordVoiceCheck.GridWindow(center: Double(st + min(samples.count - st, Self.gridWindowSamples) / 2) / 16_000, vector: vec)
            }
            i += 8
        }
        return w.sorted { $0.center < $1.center }
    }

    /// Self-test: wait until the live voice grid has embedded all but the last `leaving` seconds of
    /// what was fed (a person talking in real time; the grid keeps up as long as `voiceGridMsPerSecond`
    /// stays well under 1000). Returns the ms waited.
    func voiceGridCatchUp(leaving: Double, timeout: Double = 120) async -> Double {
        let t0 = Date()
        let target = max(0, liveAudio.count - Int(leaving * 16_000))
        while grid.on, Date().timeIntervalSince(t0) < timeout {
            let done = grid.inflight == nil && grid.next + Self.gridWindowSamples > liveAudio.count
            let coveredTo = (grid.windows.last.map { Int($0.center * 16_000) + Self.gridWindowSamples / 2 }) ?? 0
            if done || coveredTo >= target { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return Date().timeIntervalSince(t0) * 1000
    }

    /// Self-test: speaker-model time spent on the live grid so far, per second of audio fed.
    var voiceGridMsPerSecond: Double {
        let secs = Double(liveAudio.count) / 16_000
        return secs > 0 ? grid.embedMs / secs : 0
    }

    /// One piece the model transcribed: its result and how its time maps back to the recording.
    struct HeardPiece { var result: ASRResult; var map: WordVoiceCheck.SpeechMap }

    /// Runs the word-level check over every piece (one decision for the whole take) and returns each
    /// piece's text (unchanged when nothing was dropped) plus each piece's kept token timings.
    private func applyWordCheck(_ pieces: [HeardPiece], request: WordVoiceCheck.Request, samples: [Float],
                                grid gridTask: Task<[WordVoiceCheck.GridWindow], Never>)
        async -> (texts: [String], timings: [[TokenTiming]?], report: WordVoiceCheck.Report) {
        let t0 = Date()
        let windows = await gridTask.value
        var all: [WordVoiceCheck.TimedWord] = []
        var perPiece: [[(word: Word, tokens: [Int])]] = []
        for p in pieces {
            let ws = Self.wordsWithTokens(p.result.tokenTimings ?? [])
            perPiece.append(ws)
            all += ws.map { WordVoiceCheck.TimedWord(start: p.map.raw($0.word.start), end: p.map.raw($0.word.end), text: $0.word.text) }
        }
        let (keep, rep) = await WordVoiceCheck.decide(words: all, grid: windows, request: request) { s, e in
            let a = max(0, min(samples.count, Int(s * 16_000))), b = max(a, min(samples.count, Int(e * 16_000)))
            guard b > a else { return nil }
            return try? await self.vectors(samples: samples, spans: [Double(a) / 16_000..<Double(b) / 16_000]).first
        }
        var report = rep
        var texts: [String] = []
        var timings: [[TokenTiming]?] = []
        var at = 0
        for (p, ws) in zip(pieces, perPiece) {
            let k = Array(keep[at..<(at + ws.count)])
            at += ws.count
            let text = p.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if k.allSatisfy({ $0 }) {
                texts.append(text); timings.append(p.result.tokenTimings)
                continue
            }
            texts.append(WordVoiceCheck.rebuild(ws.map { $0.word.text }, keep: k, original: text))
            // Token timings of the kept words only (for the vocabulary helper).
            let toks = p.result.tokenTimings ?? []
            timings.append(zip(ws, k).filter { $0.1 }.flatMap { pair in pair.0.tokens.map { toks[$0] } })
        }
        report.addedMs = Date().timeIntervalSince(t0) * 1000
        return (texts, timings, report)
    }

    /// Hold-to-talk audio -> text. Steps: VAD trim (mostly done live) -> Parakeet (one pass) ->
    /// vocabulary helper.
    /// `live`: the clip's audio was also fed to liveVadFeed while recording.
    /// `external`: another engine (Whisper) does step 2 on the trimmed speech instead of Parakeet;
    /// then everything is always ONE pass (no early sentences) and the vocabulary helper is skipped.
    func dictate(samples rawSamples: [Float], live requestedLive: Bool = false, session: UUID? = nil,
                 asrOverride: AsrManager? = nil,
                 external: (@Sendable ([Float]) async throws -> String)? = nil,
                 enrolledVoice: [[Float]]? = nil,
                 wordCheck requestedCheck: WordVoiceCheck.Request? = nil) async throws -> DictationTranscript {
        var samples = rawSamples        // Tachys may end it 0.4 s after the last voice (below)
        let resolvedAsr = asrOverride ?? dictationAsr
        guard external != nil || resolvedAsr != nil else { throw EngineError.notReady }
        dictationsRunning += 1
        lastDictationActivity = Date()
        defer {
            if external == nil { lastDictationModelUse = Date() }
            dictationsRunning -= 1
            lastDictationActivity = Date()
        }
        // Live state from a different recording must never be used for this one.
        let live = requestedLive && (session == nil || session == liveSession)
        // 0.9.4: take this recording's voice grid now (a new press may reset it while we await).
        // Whisper gives no word timings, so the word check only runs on Parakeet.
        let wordCheck = external == nil && requestedCheck?.mode != .off ? requestedCheck : nil
        var gridSnap: (have: [WordVoiceCheck.GridWindow], inflight: Task<[WordVoiceCheck.GridWindow], Never>?, next: Int) = ([], nil, 0)
        if wordCheck != nil, live, grid.on { gridSnap = (grid.windows, grid.inflight, grid.next) }
        if wordCheck != nil { grid.on = false; grid.inflight = nil }
        let audioSeconds = Double(samples.count) / 16_000
        let signpost = Perf.signposter.beginInterval("dictate")
        defer { Perf.signposter.endInterval("dictate", signpost) }
        var config = live ? liveConfig : Self.segmentation()
        if enrolledVoice != nil {
            // A shorter pause gives the voice filter a chance to score a change of talker.
            config.minSilenceDuration = 0.5
            config.speechPadding = 0.15
        }

        // 1) Find the speech with Silero VAD (like Handy does). Less audio = faster, and the
        //    model can't "hear" words in background hiss. Pauses are squeezed to ~0.3 s.
        let t0 = Date()
        while liveDraining { try? await Task.sleep(nanoseconds: 2_000_000) }   // let the queue finish
        // Tachys: catch the live VAD up on every slice (short clips too), then end the input 0.4 s
        // after the last voice, exactly as the speculative pass did (TachysEngine.swift).
        let useTachys = enrolledVoice == nil && external == nil && live && liveActive && tachys.active
        var tachysMode = "off"
        if useTachys, let vad {
            tachysReleasing = true
            let chunk = VadManager.chunkSize
            var offset = liveResults.count * chunk
            while offset < samples.count {
                let end = min(samples.count, offset + chunk)
                await vadStep(vad, Array(samples[offset..<end]), end: end)
                offset += chunk
            }
            tachysReleasing = false
            if let c = tachys.cut(available: samples.count), c < samples.count {
                samples = Array(samples[..<c])
                tachysMode = "miss"
            } else {
                tachysMode = "full"
            }
        }
        // 0.9.4: the last grid windows are embedded while VAD + the speech model run.
        var gridTask: Task<[WordVoiceCheck.GridWindow], Never>? = nil
        if wordCheck != nil {
            let snap = gridSnap, audio = samples
            gridTask = Task { await self.gridComplete(have: snap.have, inflight: snap.inflight, next: snap.next, samples: audio) }
        }
        var speech = samples
        var vadMode = "skipped (short clip)"
        var segments: [VadSegment] = []
        if let vad, enrolledVoice != nil || Double(samples.count) / 16_000 >= Self.skipVadBelowSeconds {
            let chunk = VadManager.chunkSize
            let n = (samples.count + chunk - 1) / chunk
            if live, liveActive, liveResults.count * chunk <= samples.count || (useTachys && liveResults.count >= n) {
                // Only the slices recorded after the last live step are left.
                var offset = liveResults.count * chunk
                while offset < samples.count {
                    await vadStep(vad, Array(samples[offset..<min(samples.count, offset + chunk)]))
                    offset += chunk
                }
                segments = await vad.segmentSpeech(from: Array(liveResults.prefix(n)), totalSamples: samples.count, config: config)
                vadMode = "single pass (live VAD)"
            } else {
                segments = try await vad.segmentSpeech(samples, config: config)
                vadMode = "single pass"
            }
        }
        var parts: [DictationVoiceFilter.Chunk] = []
        for seg in segments {
            let a = max(0, min(seg.startSample(sampleRate: 16_000), samples.count))
            let b = max(a, min(seg.endSample(sampleRate: 16_000), samples.count))
            if b > a { parts.append((start: a, audio: Array(samples[a..<b]))) }
        }
        // 0.8 review: the voice filter awaits the embedding model. Clear the live state FIRST: the
        // actor can run a new recording's liveVadStart during that await, and cancelling after it
        // would wipe the NEW recording's live voice detection.
        var liveCleared = false
        if let enrolledVoice, !parts.isEmpty {
            liveVadCancel()
            liveCleared = true
            parts = await DictationVoiceFilter.filter(parts, samples: samples, enrolled: enrolledVoice) { audio, spans in
                try await self.embedSpans(samples: audio, spans: spans)
            }
            vadMode += " + enrolled voice"
            if parts.isEmpty {
                return DictationTranscript(text: "", audioSeconds: audioSeconds, speechSeconds: 0,
                                           vadSeconds: Date().timeIntervalSince(t0), asrSeconds: 0, vadMode: vadMode)
            }
        }
        let speechSamples = parts.reduce(0) { $0 + $1.audio.count }

        // Long dictation (> 25 s of speech) with sentences already transcribed while talking:
        // reuse them, transcribe only the tail, and join without fake sentence breaks.
        if enrolledVoice == nil, external == nil, let dictationAsr = resolvedAsr,
           live, liveActive, !liveEarly.isEmpty, (liveEarly.last?.end ?? 0) < samples.count,
           Double(speechSamples) / 16_000 > Self.singlePassMaxSpeechSeconds {
            let early = liveEarly
            liveEarly = []
            let tailStart = early.last!.end
            let tail = Array(samples[tailStart...])
            let t1 = Date()
            var tailText = ""
            let tailRaw = parts.filter { $0.start + $0.audio.count > tailStart }.map { p -> (start: Int, audio: [Float]) in
                p.start >= tailStart ? p : (start: tailStart, audio: Array(p.audio[(tailStart - p.start)...]))
            }.filter { !$0.audio.isEmpty }
            let tailParts = tailRaw.map { $0.audio }
            var tailResult: ASRResult? = nil
            var tailMap = WordVoiceCheck.SpeechMap(parts: [], gap: Self.glueGapSamples, offset: tailStart)
            if !tailParts.isEmpty {
                tailResult = try await Self.transcribeShortResult(dictationAsr, Self.glue(tailParts))
                tailMap = WordVoiceCheck.SpeechMap(parts: tailRaw.map { (start: $0.start, count: $0.audio.count) }, gap: Self.glueGapSamples)
            } else if tail.count > 16_000 / 2 {
                tailResult = try await Self.transcribeShortResult(dictationAsr, tail)
            }
            var pieces: [HeardPiece] = []
            for e in early {
                pieces.append(HeardPiece(result: try await e.task.value,
                                         map: WordVoiceCheck.SpeechMap(parts: [], gap: Self.glueGapSamples, offset: e.begin)))
            }
            if let tailResult { pieces.append(HeardPiece(result: tailResult, map: tailMap)) }
            tailText = tailResult?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var texts = pieces.map { $0.result.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if tailResult == nil { texts.append(tailText) }
            liveVadCancel()
            var voiceReport: WordVoiceCheck.Report? = nil
            if let wc = wordCheck, let gridTask {
                var req = wc
                req.noisy = wc.noisy || (RoomNoise.estimate(samples)?.isLoud ?? false)
                let out = await applyWordCheck(pieces, request: req, samples: samples, grid: gridTask)
                texts = out.texts
                voiceReport = out.report
                vadMode += " + word voice check"
            }
            let text = TextCleanup.joinChunks(texts)
            let asrSeconds = Date().timeIntervalSince(t1)
            Perf.log.info("dictate (incremental): \(early.count) early parts, tail \(Double(tail.count) / 16_000, format: .fixed(precision: 1))s, after release \(asrSeconds * 1000, format: .fixed(precision: 0))ms")
            return DictationTranscript(text: text, audioSeconds: audioSeconds, speechSeconds: Double(speechSamples) / 16_000,
                                       vadSeconds: 0, asrSeconds: asrSeconds,
                                       vadMode: "incremental (\(early.count) early + tail, joined)" + (voiceReport == nil ? "" : " + word voice check"),
                                       voiceCheck: voiceReport)
        }
        // Normal case: ONE pass over the whole utterance, so the model has the context on both
        // sides of every pause (0.4 stitched separately transcribed pieces → stray capitals).
        if !parts.isEmpty { speech = Self.glue(parts.map { $0.audio }) }
        // No speech found at all? Keep the raw audio rather than risk dropping a quiet voice.
        let speculation = useTachys ? tachys.speculation : nil
        if !liveCleared { liveVadCancel() }
        let vadSeconds = Date().timeIntervalSince(t0)

        // Parakeet needs a little audio to work with: pad very short clips to 1 s.
        if speech.count < 16_000 { speech += [Float](repeating: 0, count: 16_000 - speech.count) }

        // 2b) Another engine (Whisper): one pass over the trimmed speech, nothing else.
        if let external {
            let t1 = Date()
            let text = try await external(speech).trimmingCharacters(in: .whitespacesAndNewlines)
            let asrSeconds = Date().timeIntervalSince(t1)
            return DictationTranscript(text: text, audioSeconds: audioSeconds,
                                       speechSeconds: Double(speech.count) / 16_000,
                                       vadSeconds: vadSeconds, asrSeconds: asrSeconds, vadMode: vadMode)
        }
        guard let dictationAsr = resolvedAsr else { throw EngineError.notReady }

        // 2) Speech -> text.
        let t1 = Date()
        // Tachys: the same input was already transcribed while the key was held → reuse it.
        var reused: ASRResult? = nil
        if let spec = speculation, spec.cut == samples.count, spec.input == speech {
            reused = try? await spec.task.value
            if reused != nil { tachysMode = "hit" }
        }
        let result: ASRResult
        if let reused {
            result = reused
        } else {
            var state = TdtDecoderState.make(decoderLayers: await dictationAsr.decoderLayerCount)
            result = try await dictationAsr.transcribe(speech, decoderState: &state)
        }
        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrSeconds = Date().timeIntervalSince(t1)

        // 2c) 0.9.4: word-level voice check on the finished words (WordVoiceCheck.swift).
        var boostText = result.text
        var boostTimings = result.tokenTimings
        var voiceReport: WordVoiceCheck.Report? = nil
        if let wc = wordCheck, let gridTask {
            var req = wc
            req.noisy = wc.noisy || (RoomNoise.estimate(samples)?.isLoud ?? false)
            let map = WordVoiceCheck.SpeechMap(parts: parts.map { (start: $0.start, count: $0.audio.count) }, gap: Self.glueGapSamples)
            let out = await applyWordCheck([HeardPiece(result: result, map: map)], request: req, samples: samples, grid: gridTask)
            voiceReport = out.report
            if out.report.dropped > 0 {
                text = out.texts[0]
                boostText = text
                boostTimings = out.timings[0]
            }
            vadMode += " + word voice check"
            Perf.log.info("word voice check: \(out.report.summary, privacy: .public), \(out.report.addedMs, format: .fixed(precision: 0))ms after the model")
        }

        // 3) Vocabulary helper: check the user's terms against the audio (optional, ~100 MB model).
        var boostSeconds = 0.0
        var replaced: [String] = []
        if !text.isEmpty, let boost = vocabularyBoost, Vocabulary.acousticBoost, let timings = boostTimings, !timings.isEmpty {
            let t2 = Date()
            if let out = await boost.rescore(text: boostText, tokenTimings: timings, audioSamples: speech), out.wasModified {
                // Keep only swaps that can't turn an everyday word into a term ("cute" → "CAD").
                let swaps = out.replacements.filter(\.shouldReplace).map { (from: $0.originalWord, to: $0.replacementWord ?? "") }
                let guarded = Vocabulary.guardAcoustic(original: text,
                                                       rescored: out.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                                       replacements: swaps)
                text = guarded.text
                replaced = guarded.accepted.map { "\($0.from) → \($0.to)" }
                    + guarded.rejected.map { "refused: \($0.from) → \($0.to)" }
            }
            boostSeconds = Date().timeIntervalSince(t2)
        }
        Perf.log.info("dictate: audio \(audioSeconds, format: .fixed(precision: 2))s, VAD \(vadMode, privacy: .public) \(vadSeconds * 1000, format: .fixed(precision: 0))ms, ASR \(asrSeconds * 1000, format: .fixed(precision: 0))ms (Tachys \(tachysMode, privacy: .public)), vocab \(boostSeconds * 1000, format: .fixed(precision: 0))ms")
        return DictationTranscript(text: text, audioSeconds: audioSeconds,
                                   speechSeconds: Double(speech.count) / 16_000,
                                   vadSeconds: vadSeconds, asrSeconds: asrSeconds, vadMode: vadMode,
                                   boostSeconds: boostSeconds, boostReplacements: replaced, tachys: tachysMode,
                                   voiceCheck: voiceReport)
    }

    /// The voice benchmark's "one full-utterance pass": the whole clip, no voice detector, no
    /// early parts, straight into the loaded dictation Parakeet model.
    func transcribeFull(_ samples: [Float]) async throws -> String {
        guard let dictationAsr else { throw EngineError.notReady }
        return try await Self.transcribeShort(dictationAsr, samples)
    }

    /// 0.9.0.1 live meeting transcript (LiveTranscript.swift): one ~10 s chunk on the MEETING copy
    /// of Parakeet (dictation keeps its own copy). Throws notReady until the model is loaded.
    func liveMeetingChunk(_ samples: [Float]) async throws -> String {
        guard let asr else { throw EngineError.notReady }
        return try await Self.transcribeShort(asr, samples)
    }

    /// Speech parts back to back with ~0.3 s of silence between them.
    static func glue(_ parts: [[Float]]) -> [Float] {
        guard let first = parts.first else { return [] }
        let gap = [Float](repeating: 0, count: glueGapSamples)
        return parts.dropFirst().reduce(first) { $0 + gap + $1 }
    }

    // MARK: Vocabulary helper (FluidAudio CTC keyword boosting)

    private var vocabularyBoost: VocabularyBoostingSession?
    private var vocabularyBoostTerms: [VocabularyTerm] = []
    private var ctcModels: CtcModels?
    var isVocabularyBoostReady: Bool { vocabularyBoost != nil }

    /// Load the 100 MB CTC helper (already downloaded by ModelStore) and build a boosting
    /// session for `terms`. Thresholds follow FluidAudio's advice for dictation (#967): a term
    /// must beat the transcribed words on the audio alone (cbw 0) and be ≥ 70 % similar in
    /// spelling, so correctly heard words are rarely replaced.
    func loadVocabularyBoost(terms: [VocabularyTerm]) async throws {
        if vocabularyBoost != nil, terms == vocabularyBoostTerms { return }
        // Short acronyms ("CAD", "VEX", "V5") never go to the helper: on sound alone they matched
        // everyday words ("cute", "head", "practise" → "CAD"). The text pass still spells them.
        let helperTerms = Vocabulary.acousticTerms(terms)
        guard !helperTerms.isEmpty else { vocabularyBoost = nil; vocabularyBoostTerms = []; return }
        if ctcModels == nil { ctcModels = try await CtcModels.downloadAndLoad(variant: .ctc110m) }
        guard let ctcModels else { return }
        let context = CustomVocabularyContext(terms: helperTerms.map {
            CustomVocabularyTerm(text: $0.text, weight: nil, aliases: $0.aliases.isEmpty ? nil : $0.aliases)
        })
        vocabularyBoost = try await VocabularyBoostingSession(
            vocabulary: context, ctcModels: ctcModels,
            thresholds: .init(cbw: 0, minSimilarity: 0.7))
        vocabularyBoostTerms = terms
        Perf.log.info("vocabulary helper ready: \(helperTerms.count) terms")
        await prewarmVocabulary()
    }

    func unloadVocabularyBoost() { vocabularyBoost = nil; vocabularyBoostTerms = [] }

    // MARK: Decode-time vocabulary (0.9.2, FluidAudio 0.18.7, v3-family models only)
    //
    // "Boost my words" for Parakeet v3 / Ultra: FluidAudio biases the decoder's top-K choices toward
    // the terms while it decodes (no 100 MB CTC helper). Parakeet v2 (the default) ignores it, so the
    // default dictation path is unchanged. Only uncommon terms are boosted: a term that is an
    // everyday word ("Notion", "Scribe", "vex", "cad"), on the common-word list, or shorter than
    // 3 letters ("V5") is never given to the decoder (an over-boost can't be undone afterwards).

    private var decodeVocabularyTerms: [VocabularyTerm] = []
    /// What was last handed to the loaded v3-family managers (self-test).
    private(set) var decodeVocabularyApplied: [String] = []

    /// The terms that may be boosted at decode time (pure; SelfTest092 checks it).
    static func decodeTerms(_ terms: [VocabularyTerm], dict: Set<String>? = nil) -> [VocabularyTerm] {
        let d = dict ?? Vocabulary.englishWords()
        return terms.filter { t in
            guard !t.commonWord else { return false }
            let core = Vocabulary.core(t.text)
            guard core.count >= 3, core.contains(where: \.isLetter) else { return false }
            let words = t.text.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
            return !words.contains { w in
                let c = Vocabulary.core(w)
                return c.count < 3 || CommonWords.contains(c) || Vocabulary.isEnglishWord(c, dict: d)
            }
        }
    }

    /// Settings › Vocabulary changed (or launch): remember the list and apply it to a loaded v3 model.
    func setDecodeVocabulary(_ terms: [VocabularyTerm]) async {
        decodeVocabularyTerms = terms
        await applyDecodeVocabulary()
    }

    private func applyDecodeVocabulary() async {
        guard let model = loadedModel, model.version.isV3Family else { decodeVocabularyApplied = []; return }
        let use = Vocabulary.decodeBias ? Self.decodeTerms(decodeVocabularyTerms) : []
        let fa = use.map { CustomVocabularyTerm(text: $0.text, weight: nil, aliases: $0.aliases.isEmpty ? nil : $0.aliases) }
        await asr?.setCustomVocabulary(fa)
        await dictationAsr?.setCustomVocabulary(fa)
        decodeVocabularyApplied = use.map(\.text)
        Perf.log.info("decode-time vocabulary (\(model.rawValue, privacy: .public)): \(use.count) terms")
    }

    /// How the last dictation load ran ("parallel …" or "serial …"), for the self-test.
    private(set) var lastParakeetLoad = ""

    // MARK: Tachys parallel load (0.7.2.3)
    //
    // FluidAudio's AsrModels.load opens Preprocessor, Encoder, Decoder and JointDecision one after
    // another. Opening a compiled Core ML model is mostly independent work per file, so Tachys opens
    // all four at once with `MLModel.load` in a TaskGroup, using EXACTLY the per-part configuration
    // FluidAudio uses (ModelHub.loadModelsOnce: computeUnits + allowLowPrecisionAccumulationOnGPU;
    // preprocessor on the CPU, encoder on the encoder units, decoder/joint on the config's units),
    // then builds AsrModels through its public init with the same configuration, vocabulary and
    // version. Same files, same settings → the same models and the same text.
    // Only for Parakeet v2 (the default "Fast" model; plain file names, single-shape encoder).
    // Anything else, an encoder with extra window functions, or ANY error → FluidAudio's own
    // serial load, which also owns download + corrupted-cache recovery.

    static func loadParakeet(_ model: SpeechModel, configuration: MLModelConfiguration?,
                             encoderUnits: MLComputeUnits?, parallel: Bool,
                             progressHandler: ProgressHandler? = nil) async throws -> (AsrModels, String) {
        let version = model.version
        func serial(_ why: String) async throws -> (AsrModels, String) {
            let m = try await AsrModels.downloadAndLoad(configuration: configuration, version: version,
                                                        encoderComputeUnits: encoderUnits,
                                                        progressHandler: progressHandler)
            return (m, "serial (\(why))")
        }
        guard parallel else { return try await serial("Tachys off") }
        guard version == .v2 else { return try await serial("parallel load is v2-only") }
        let config = configuration ?? AsrModels.defaultConfiguration()
        let encUnits = encoderUnits ?? config.computeUnits
        // Makes sure every file is on disk (returns at once when it is; ModelStore normally did it).
        let dir = try await AsrModels.download(version: version, encoderComputeUnits: encUnits,
                                               progressHandler: progressHandler)
        let names = ModelNames.ASR.self
        let encoderURL = dir.appendingPathComponent(names.encoderFile)
        if await hasEncoderLadder(encoderURL) { return try await serial("encoder has window functions") }
        let parts: [(String, MLComputeUnits)] = [
            (names.preprocessorFile, .cpuOnly),
            (names.encoderFile, encUnits),
            (names.decoderFile, config.computeUnits),
            (names.jointFile, config.computeUnits),
        ]
        do {
            let t0 = Date()
            let loaded = try await withThrowingTaskGroup(of: (String, LoadedPart, Double).self) { group -> [String: (MLModel, Double)] in
                for (name, units) in parts {
                    group.addTask {
                        let c = MLModelConfiguration()
                        c.computeUnits = units
                        c.allowLowPrecisionAccumulationOnGPU = true
                        let ts = Date()
                        let m = try await MLModel.load(contentsOf: dir.appendingPathComponent(name), configuration: c)
                        return (name, LoadedPart(model: m), Date().timeIntervalSince(ts) * 1000)
                    }
                }
                var out: [String: (MLModel, Double)] = [:]
                for try await (name, part, ms) in group { out[name] = (part.model, ms) }
                return out
            }
            guard let pre = loaded[names.preprocessorFile]?.0, let enc = loaded[names.encoderFile]?.0,
                  let dec = loaded[names.decoderFile]?.0, let joint = loaded[names.jointFile]?.0 else {
                return try await serial("a part did not load")
            }
            let vocab = try parseVocabulary(dir.appendingPathComponent(names.vocabularyFile))
            guard (0..<version.blankId).allSatisfy({ vocab[$0] != nil }) else { return try await serial("vocabulary incomplete") }
            let models = AsrModels(encoder: enc, preprocessor: pre, decoder: dec, joint: joint, ctcHead: nil,
                                   encoderLadder: [], configuration: config, vocabulary: vocab, version: version)
            let each = parts.map { "\($0.0.replacingOccurrences(of: ".mlmodelc", with: "")) \(Int(loaded[$0.0]?.1 ?? 0))ms" }
            return (models, "parallel \(Int(Date().timeIntervalSince(t0) * 1000))ms: " + each.joined(separator: ", "))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Perf.log.error("Tachys parallel load failed (\(error.localizedDescription, privacy: .public)); FluidAudio's serial load instead")
            return try await serial("parallel failed")
        }
    }

    /// One loaded Core ML model handed from a load task back to the group (MLModel is thread-safe
    /// for loading/prediction; it is only stored here, never used by two tasks at once).
    private struct LoadedPart: @unchecked Sendable { let model: MLModel }

    /// True when the encoder is a multifunction model with `enc_<N>ms` window functions (FluidAudio
    /// then also loads an "encoder ladder", which only its own loader can build).
    private static func hasEncoderLadder(_ url: URL) async -> Bool {
        guard #available(macOS 15.0, *) else { return false }
        guard let names = try? await MLModelAsset(url: url).functionNames else { return false }
        return names.contains { $0.hasPrefix("enc_") }
    }

    /// Parakeet's vocabulary JSON, read the way FluidAudio reads it (dictionary "id": token, or an array).
    private static func parseVocabulary(_ url: URL) throws -> [Int: String] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        var v: [Int: String] = [:]
        if let a = json as? [String] {
            for (i, t) in a.enumerated() { v[i] = t }
        } else if let d = json as? [String: String] {
            for (k, t) in d { if let i = Int(k) { v[i] = t } }
        } else {
            throw AsrModelsError.loadingFailed("Vocabulary file has unexpected format")
        }
        return v
    }

    /// A separate Parakeet manager for another model (self-test model comparison).
    static func loadManager(_ model: SpeechModel) async throws -> AsrManager {
        let models = try await AsrModels.downloadAndLoad(version: model.version)
        let m = AsrManager(config: .default)
        try await m.loadModels(models)
        return m
    }

    /// Run each dictation model once on silence so Core ML finishes its one-time setup
    /// ("specialization" for this Mac's Neural Engine) at launch, not on your first dictation.
    func prewarm(skipAsr: Bool = false) async {
        let t0 = Date()
        if let vad { _ = try? await vad.process([Float](repeating: 0, count: VadManager.chunkSize * 2)) }
        if !skipAsr, let dictationAsr {
            // Real speech (the bundled 16 s test clip's first 3 s) if we have it, so the decoder
            // path is warmed too, not only the encoder on silence.
            var st = TdtDecoderState.make(decoderLayers: await dictationAsr.decoderLayerCount)
            _ = try? await dictationAsr.transcribe(Self.warmupAudio(), decoderState: &st)
            lastDictationModelUse = Date()
        }
        Perf.log.info("prewarm (dictation): \(Date().timeIntervalSince(t0) * 1000, format: .fixed(precision: 0))ms")
    }

    /// The meeting copy of Parakeet, warmed in the background once dictation is ready (0.7.2:
    /// this used to happen before dictation was allowed to start).
    func prewarmMeetings() async {
        guard let asr, !meetingsWarmed else { return }
        meetingsWarmed = true
        let t0 = Date()
        var st = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        _ = try? await asr.transcribe([Float](repeating: 0, count: 16_000), decoderState: &st)
        Perf.log.info("prewarm (meetings): \(Date().timeIntervalSince(t0) * 1000, format: .fixed(precision: 0))ms")
    }
    private var meetingsWarmed = false

    /// 3 s of real speech for warming up (falls back to 1 s of silence).
    static func warmupAudio() -> [Float] {
        if let url = Bundle.main.url(forResource: "dictation_sample", withExtension: "wav"),
           let clip = try? loadSamples(url) {
            let onset = clip.firstIndex { abs($0) > 0.02 }.map { max(0, $0 - 1600) } ?? 0
            let a = Array(clip[onset..<min(clip.count, onset + 48_000)])
            if a.count >= 16_000 { return a }
        }
        return [Float](repeating: 0, count: 16_000)
    }

    /// Run the vocabulary helper once on the warm-up clip so its Core ML setup happens in the
    /// background, not inside your first dictation.
    func prewarmVocabulary() async {
        guard let boost = vocabularyBoost, let dictationAsr else { return }
        let t0 = Date()
        let audio = Self.warmupAudio()
        var st = TdtDecoderState.make(decoderLayers: await dictationAsr.decoderLayerCount)
        if let r = try? await dictationAsr.transcribe(audio, decoderState: &st), let timings = r.tokenTimings, !timings.isEmpty {
            _ = await boost.rescore(text: r.text, tokenTimings: timings, audioSamples: audio)
        }
        Perf.log.info("prewarm (vocabulary helper): \(Date().timeIntervalSince(t0) * 1000, format: .fixed(precision: 0))ms")
    }

    private func diarizer(_ setting: DiarizerSetting) async throws -> OfflineDiarizerManager {
        let key = setting.diarizerKey
        if let d = diarizers[key] { return d }
        let d = OfflineDiarizerManager(config: key.config)
        try await d.prepareModels()      // loads from the on-disk cache after the first time
        diarizers[key] = d
        return d
    }

    // MARK: Speaker embeddings (0.9.2: WeSpeaker or CAM++ v2, SpeakerEmbedding.swift)

    private var campPlus: CampPlusEmbedder?
    /// Self-test A/B only: force a model for every voice vector (nil = the active model).
    private var embeddingOverride: SpeakerEmbeddingModel?
    func setEmbeddingOverride(_ m: SpeakerEmbeddingModel?) { embeddingOverride = m }
    var embeddingModel: SpeakerEmbeddingModel { embeddingOverride ?? SpeakerEmbeddingModel.active }

    /// CAM++ v2 (downloads ~30 MB from FluidInference/campplus-coreml the first time).
    func campPlusEmbedder() async throws -> CampPlusEmbedder {
        if let campPlus { return campPlus }
        let e = try await CampPlusEmbedder.load()
        campPlus = e
        return e
    }

    /// Voice vectors for `spans` of `samples` with `model` (nil = the active model).
    func vectors(samples: [Float], spans: [Range<Double>], model: SpeakerEmbeddingModel? = nil) async throws -> [[Float]] {
        guard !spans.isEmpty else { return [] }
        let m = model ?? embeddingModel
        switch m {
        case .wespeaker:
            let d = try await diarizer(.auto)
            return try await d.embedSpans(audioSource: ArrayAudioSampleSource(samples: samples), spans: spans)
        case .campPlusV2:
            let cp = try await campPlusEmbedder()
            var out: [[Float]] = []
            for s in spans {
                let a = max(0, min(samples.count, Int(s.lowerBound * 16_000)))
                let b = max(a, min(samples.count, Int(s.upperBound * 16_000)))
                var clip = Array(samples[a..<b])
                // Very short turns: pad to 0.5 s so the fbank front end has enough frames.
                if clip.count < 8_000 { clip += [Float](repeating: 0, count: 8_000 - clip.count) }
                out.append(try await cp.embed(audio: clip))
            }
            return out
        }
    }

    /// Where the speech is (Silero VAD), as sample ranges. Used by voice enrollment's quality check.
    func speechRanges(_ samples: [Float]) async throws -> [Range<Int>] {
        if vad == nil { vad = try await VadManager(config: VadConfig(defaultThreshold: 0.75)) }
        guard let vad else { return [] }
        var cfg = VadSegmentationConfig.default
        cfg.minSpeechDuration = 0.2
        cfg.minSilenceDuration = 0.3
        cfg.maxSpeechDuration = 600
        cfg.speechPadding = 0.05
        cfg.negativeThreshold = 0.35        // enter speech at 0.5, leave below 0.35
        cfg.negativeThresholdOffset = 0.15
        let segs = try await vad.segmentSpeech(samples, config: cfg)
        return segs.compactMap { seg -> Range<Int>? in
            let a = max(0, min(seg.startSample(sampleRate: 16_000), samples.count))
            let b = max(a, min(seg.endSample(sampleRate: 16_000), samples.count))
            return b > a ? a..<b : nil
        }
    }

    /// Voice embeddings for arbitrary time spans (self-test: re-scoring turns against the library).
    func embedSpans(samples: [Float], spans: [Range<Double>]) async throws -> [[Float]] {
        try await vectors(samples: samples, spans: spans)
    }

    // MARK: - Pipeline

    struct Diarized {
        var segments: [TimedSpeakerSegment]
        var clusters: [SpeakerCluster]
        var seconds: Double
    }

    struct Output {
        var words: [Word]
        var utterances: [Utterance]
        var clusters: [SpeakerCluster]
        var diarizeSeconds: Double
        var transcribeSeconds: Double
        var rawSegments: [TimedSpeakerSegment]
    }

    /// Load any audio file as 16 kHz mono floats (what the models expect).
    static func loadSamples(_ url: URL) throws -> [Float] {
        try AudioConverter().resampleAudioFile(url)
    }

    /// Step 1 (slow part): segmentation + embeddings. Reusable for several cluster settings.
    func prepareDiarization(samples: [Float],
                            progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> PreparedDiarization {
        guard samples.count > 16_000 * 2 else { throw EngineError.tooShort }
        let d = try await diarizer(.auto)
        return try await d.prepare(audio: samples, progressCallback: progress)
    }

    /// Step 2 (fast part): group the voices into speakers, then embed each speaker's longest turns.
    func cluster(_ prepared: PreparedDiarization, samples: [Float],
                 setting: DiarizerSetting = .auto) async throws -> Diarized {
        let t0 = Date()
        let d = try await diarizer(setting)
        let result = try d.cluster(prepared)
        let segments = result.segments.sorted { $0.startTimeSeconds < $1.startTimeSeconds }
        let clusters = try await buildClusters(segments: segments, database: result.speakerDatabase,
                                               samples: samples, model: setting.embedding ?? embeddingModel)
        return Diarized(segments: segments, clusters: clusters, seconds: Date().timeIntervalSince(t0))
    }

    /// Who spoke when (both steps).
    func diarize(samples: [Float], setting: DiarizerSetting = .auto,
                 progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Diarized {
        let t0 = Date()
        let prepared = try await prepareDiarization(samples: samples, progress: progress)
        var out = try await cluster(prepared, samples: samples, setting: setting)
        out.seconds = Date().timeIntervalSince(t0)
        return out
    }

    private func transcribeTracked(samples: [Float], tracker: MeetingProgress) async throws -> (words: [Word], seconds: Double) {
        let r = try await transcribe(samples: samples)
        await tracker.transcribed()
        return r
    }

    /// What was said, as timed words.
    func transcribe(samples: [Float]) async throws -> (words: [Word], seconds: Double) {
        guard let asr else { throw EngineError.notReady }
        let t0 = Date()
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let result = try await asr.transcribe(samples, decoderState: &state)
        return (Self.words(from: result.tokenTimings ?? []), Date().timeIntervalSince(t0))
    }

    /// Run the whole pipeline on 16 kHz mono samples.
    /// Speaker detection, then transcription, in the background with a live status line
    /// ("Finding speakers 40% · transcribing…"). (Running both at once was tried in 0.3 and was
    /// SLOWER on the CI Mac — 116 s vs 87 s for a 5-minute meeting — so they run one after the other.)
    /// `callSamples` (0.8): the Mac's sound alone, aligned to `samples` (CallSplit.swift). With
    /// call speech in it, room and call are diarized separately and call voices are marked.
    func process(samples: [Float], callSamples: [Float]? = nil, setting: DiarizerSetting = .auto,
                 wordsFirst: Bool? = nil,
                 progress: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        guard asr != nil else { throw EngineError.notReady }
        let signpost = Perf.signposter.beginInterval("meeting")
        defer { Perf.signposter.endInterval("meeting", signpost) }
        let t0 = Date()
        let tracker = MeetingProgress(report: progress)
        var split: Diarized?
        if let callSamples, CallSplit.hasSpeech(callSamples) {
            do {
                split = try await diarizeRoomAndCall(samples: samples, call: callSamples, setting: setting) { done, total in
                    Task { await tracker.speakers(done, total) }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Perf.log.error("room/call split failed (\(error.localizedDescription, privacy: .public)); one pass over the mix")
            }
        }
        let d: Diarized
        if let split {
            d = split
        } else {
            d = try await diarize(samples: samples, setting: setting) { done, total in
                Task { await tracker.speakers(done, total) }
            }
        }
        SelfTest.mark("meeting: speakers found")
        PhaseClock.mark("speakers")
        let t = try await transcribeTracked(samples: samples, tracker: tracker)
        SelfTest.mark("meeting: transcribed")
        PhaseClock.mark("transcript")
        Perf.log.info("meeting \(Double(samples.count) / 16_000, format: .fixed(precision: 0))s: speakers \(d.seconds, format: .fixed(precision: 1))s, transcript \(t.seconds, format: .fixed(precision: 1))s, wall \(Date().timeIntervalSince(t0), format: .fixed(precision: 1))s")
        let segments = await wordsFirstSegments(d.segments, words: t.words, clusters: d.clusters,
                                                samples: samples, enabled: wordsFirst ?? WordsFirst.enabled(for: samples))
        SelfTest.mark("meeting: words-first done")
        PhaseClock.mark("words-first")
        let utterances = Self.utterances(words: t.words, segments: segments)
        return Output(words: t.words, utterances: utterances, clusters: d.clusters,
                      diarizeSeconds: d.seconds, transcribeSeconds: t.seconds, rawSegments: segments)
    }

    /// 0.8 room vs call: diarize the microphone (mix minus call) and the call track separately,
    /// then merge (CallSplit.merge). The call is grouped on Auto; a "there were N people" setting
    /// then means N minus the call voices in the room (at least 1). Room voices left with no turns
    /// (only call echo) are dropped.
    func diarizeRoomAndCall(samples: [Float], call rawCall: [Float], setting: DiarizerSetting,
                            progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Diarized {
        let t0 = Date()
        var call = Array(rawCall.prefix(samples.count))
        if call.count < samples.count { call += [Float](repeating: 0, count: samples.count - call.count) }
        let callTurns = try await diarize(samples: call, setting: .auto)
        let dCall = await mergeCallVoices(callTurns, samples: call)
        var roomSetting = setting
        if let n = setting.speakers { roomSetting.speakers = max(1, n - dCall.clusters.count) }
        let room = CallSplit.roomAudio(mix: samples, call: call)
        let dRoom = try await diarize(samples: room, setting: roomSetting, progress: progress)
        let segments = CallSplit.merge(room: dRoom.segments, call: dCall.segments)
        var talk: [String: Double] = [:]
        for s in segments { talk[s.speakerId, default: 0] += Double(s.durationSeconds) }
        let clusters = (dRoom.clusters + CallSplit.markCall(dCall.clusters)).compactMap { c -> SpeakerCluster? in
            guard let t = talk[c.key], t > 0 else { return nil }
            var c = c
            c.talkSeconds = t
            return c
        }.sorted { $0.talkSeconds > $1.talkSeconds }
        Perf.log.info("meeting room+call: room \(dRoom.clusters.count) voices, call \(dCall.clusters.count) voices, kept \(clusters.count)")
        return Diarized(segments: segments, clusters: clusters, seconds: Date().timeIntervalSince(t0))
    }

    /// 0.8.1: one call voice split in two is merged back (CallSplit.mergeSameVoice); the turns of
    /// a merged-away voice then go one by one to the kept voice they sound most like
    /// (CallSplit.reassign), so a cluster that mixed two people doesn't land on one of them whole.
    func mergeCallVoices(_ d: Diarized, samples: [Float]) async -> Diarized {
        let segs = d.segments.map { (start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), label: $0.speakerId) }
        let m = CallSplit.mergeSameVoice(segments: segs, clusters: d.clusters)
        guard !m.merges.isEmpty else { return d }
        var relabeled = m.segments
        let audioSeconds = Double(samples.count) / 16_000
        let idx = segs.indices.filter { m.merges[segs[$0].label] != nil && min(segs[$0].end, audioSeconds) - segs[$0].start >= 0.6 }
        var moved = 0
        if !idx.isEmpty,
           let embs = try? await embedSpans(samples: samples, spans: idx.map { segs[$0].start..<min(segs[$0].end, audioSeconds) }),
           embs.count == idx.count {
            var e: [Int: [Float]] = [:]
            for (k, i) in idx.enumerated() { e[i] = VoiceMath.normalize(embs[k]) }
            let kept = Dictionary(d.clusters.filter { m.merges[$0.key] == nil && !$0.centroid.isEmpty }.map { ($0.key, $0.centroid) },
                                  uniquingKeysWith: { a, _ in a })
            let r = CallSplit.reassign(original: segs, merged: relabeled, merges: m.merges, embeddings: e, centroids: kept)
            moved = zip(r, relabeled).filter { $0.0.label != $0.1.label }.count
            relabeled = r
        }
        Perf.log.info("call voices: \(d.clusters.count) → \(m.clusters.count) (same voice merged, \(moved) turns moved)")
        AppLog.log("meeting: call voices \(d.clusters.count) → \(m.clusters.count) (same voice merged, \(moved) turns moved)")
        var talk: [String: Double] = [:]
        for s in relabeled { talk[s.label, default: 0] += s.end - s.start }
        let clusters = m.clusters.compactMap { c -> SpeakerCluster? in
            guard let t = talk[c.key], t > 0 else { return nil }
            var c = c
            c.talkSeconds = t
            return c
        }.sorted { $0.talkSeconds > $1.talkSeconds }
        let out = relabeled.map {
            TimedSpeakerSegment(speakerId: $0.label, embedding: [], startTimeSeconds: Float($0.start),
                                endTimeSeconds: Float($0.end), qualityScore: 1)
        }
        return Diarized(segments: out, clusters: clusters, seconds: d.seconds)
    }

    /// 0.8 "words first" (WordsFirst.swift): add the speech the recognizer heard but the diarizer
    /// missed, as turns of the nearest (or clearly matching) voice.
    func wordsFirstSegments(_ segments: [TimedSpeakerSegment], words: [Word], clusters: [SpeakerCluster],
                            samples: [Float], enabled: Bool) async -> [TimedSpeakerSegment] {
        guard enabled, !segments.isEmpty, !words.isEmpty else { return segments }
        return await WordsFirst.fill(segments: segments, words: words, clusters: clusters,
                                     audioSeconds: Double(samples.count) / 16_000, options: .app) { spans in
            try await self.embedSpans(samples: samples, spans: spans)
        }
    }

    private func buildClusters(segments: [TimedSpeakerSegment], database: [String: [Float]]?,
                               samples: [Float], model: SpeakerEmbeddingModel) async throws -> [SpeakerCluster] {
        let keys = Array(Set(segments.map(\.speakerId))).sorted()
        let audioSeconds = Double(samples.count) / 16_000
        var clusters: [SpeakerCluster] = []
        for key in keys {
            let mine = segments.filter { $0.speakerId == key }
            let talk = mine.reduce(0.0) { $0 + Double($1.durationSeconds) }
            // Up to 8 of the longest turns that are at least 1.5 s long.
            var turns = mine.filter { $0.durationSeconds >= 1.5 }
                .sorted { $0.durationSeconds > $1.durationSeconds }
                .prefix(8)
                .map { Double($0.startTimeSeconds)..<min(Double($0.endTimeSeconds), audioSeconds) }
            if turns.isEmpty, let longest = mine.max(by: { $0.durationSeconds < $1.durationSeconds }),
               longest.durationSeconds >= 0.5 {
                turns = [Double(longest.startTimeSeconds)..<min(Double(longest.endTimeSeconds), audioSeconds)]
            }
            turns = turns.filter { $0.upperBound > $0.lowerBound }
            var embeddings: [[Float]] = []
            if !turns.isEmpty {
                embeddings = try await vectors(samples: samples, spans: turns, model: model)
                    .map(VoiceMath.normalize)
            }
            // The diarizer's own speaker vector is WeSpeaker: only a fallback for that model.
            let centroid = embeddings.isEmpty
                ? (model == .wespeaker ? VoiceMath.normalize(database?[key] ?? []) : [])
                : VoiceMath.mean(embeddings)
            clusters.append(SpeakerCluster(key: key, talkSeconds: talk, centroid: centroid,
                                           spanEmbeddings: embeddings))
        }
        // Most talkative first.
        return clusters.sorted { $0.talkSeconds > $1.talkSeconds }
    }

    /// `words(from:)` plus which tokens made each word (0.9.4 word-level voice check).
    static func wordsWithTokens(_ tokens: [TokenTiming]) -> [(word: Word, tokens: [Int])] {
        var out: [(word: Word, tokens: [Int])] = []
        for (i, tok) in tokens.enumerated() where !tok.token.isEmpty {
            if tok.token.hasPrefix(" ") || out.isEmpty {
                out.append((Word(start: tok.startTime, end: tok.endTime, text: tok.token.trimmingCharacters(in: .whitespaces)), [i]))
            } else {
                out[out.count - 1].word.text += tok.token
                out[out.count - 1].word.end = tok.endTime
                out[out.count - 1].tokens.append(i)
            }
        }
        return out.filter { !$0.word.text.isEmpty }
    }

    /// Parakeet gives word *pieces* ("▁robot", "ics"). A piece starting with a space starts a new word.
    static func words(from tokens: [TokenTiming]) -> [Word] {
        var words: [Word] = []
        for tok in tokens where !tok.token.isEmpty {
            if tok.token.hasPrefix(" ") || words.isEmpty {
                words.append(Word(start: tok.startTime, end: tok.endTime,
                                  text: tok.token.trimmingCharacters(in: .whitespaces),
                                  confidence: tok.confidence.isFinite ? tok.confidence : nil))
            } else {
                words[words.count - 1].text += tok.token
                words[words.count - 1].end = tok.endTime
                if tok.confidence.isFinite {
                    words[words.count - 1].confidence = min(words[words.count - 1].confidence ?? 1, tok.confidence)
                }
            }
        }
        return words.filter { !$0.text.isEmpty }
    }

    /// Glue words to speakers and cut into readable lines.
    /// A new line starts when the speaker changes, after a pause > 1.2 s, or after ~25 s.
    static func utterances(words: [Word], segments: [TimedSpeakerSegment]) -> [Utterance] {
        func distance(_ t: Double, _ s: TimedSpeakerSegment) -> Double {
            max(Double(s.startTimeSeconds) - t, t - Double(s.endTimeSeconds), 0)
        }
        func speaker(at t: Double) -> String {
            if let s = segments.first(where: { Double($0.startTimeSeconds) <= t && t <= Double($0.endTimeSeconds) }) {
                return s.speakerId
            }
            // Word fell in a gap between turns: use the closest turn.
            return segments.min { distance(t, $0) < distance(t, $1) }?.speakerId ?? "S?"
        }

        var lines: [Utterance] = []
        var current: Utterance?
        for w in words {
            let who = speaker(at: (w.start + w.end) / 2)
            if var cur = current, who == cur.speakerKey, w.start - cur.end <= 1.2, w.start - cur.start <= 25 {
                cur.text += " " + w.text
                cur.end = w.end
                current = cur
            } else {
                if let cur = current { lines.append(cur) }
                current = Utterance(start: w.start, end: w.end, speakerKey: who, text: w.text)
            }
        }
        if let cur = current { lines.append(cur) }
        return lines
    }

    enum EngineError: LocalizedError {
        case notReady, tooShort
        var errorDescription: String? {
            switch self {
            case .notReady: return "The speech models are not loaded yet."
            case .tooShort: return "The recording is too short (needs at least 2 seconds)."
            }
        }
    }
}
