// DictationController.swift
// The dictation "state machine":
//
//   idle ──(hold key down / toggle)──▶ listening ──(key up / toggle)──▶ transcribing ──▶ done ──▶ idle
//                                         │
//                                         └──(Esc, tap too short, key used for a shortcut)──▶ idle
//
// The actual work lives elsewhere:
//   MicCapture (mic) → SpeechEngine.dictate (VAD + Parakeet) → TextCleanup → TextInserter (⌘V)
// The same `Dictation.run` pipeline is used by the self-test on GitHub's Mac.

import AppKit
import AVFoundation
import os
import Combine
import FluidAudio

/// The pipeline from audio to finished text, without any UI. Used by the app AND the self-test.
enum Dictation {
    struct Result {
        var transcript: DictationTranscript
        var text: String
        /// 0.7.6: the model's text after learned fix-ups + "Boost my words", before clean-up and Style.
        /// Style.finish gets this as its raw text (so Exact keeps the fix-ups too).
        var heard: String
        var method: CleanupMethod
        var cleanupSeconds: Double
        /// What Apple Intelligence did, for the TIMING line.
        var ai: AIOutcome = .off
    }

    /// off = not asked for or not available · short = under aiMinimumSeconds · used = its text was
    /// kept · unused = it failed or its text was turned down · timeout = aiTimeout ran out first.
    enum AIOutcome: String, Sendable { case off, short, used, unused, timeout }

    /// Short dictations (under this) never wait for Apple Intelligence: rules only, instant.
    static let aiMinimumSeconds = 8.0
    /// Longer ones give Apple Intelligence at most this long, then paste the rule-cleaned text.
    static let aiTimeout: Double = 1.2
    /// Apple Intelligence is started this far into a recording, so it is ready when you let go.
    /// Later than most short dictations last (they never use it), well before aiMinimumSeconds.
    static let aiPrepareAfter: Double = 3

    /// `engine`: which dictation engine (nil = the one picked in Settings). A Whisper engine that
    /// isn't loaded yet falls back to Parakeet for this dictation instead of making you wait.
    static func run(samples: [Float], useAI: Bool, removeFillers: Bool, live: Bool = false,
                    session: UUID? = nil, asrOverride: AsrManager? = nil,
                    engine: DictationEngine? = nil, enrolledVoice: [[Float]]? = nil,
                    wordCheck: WordVoiceCheck.Request? = nil,
                    preparedAI: Task<AppleIntelligence.Prepared?, Never>? = nil) async throws -> Result {
        let chosen = engine ?? DictationEngine.current
        var external: (@Sendable ([Float]) async throws -> String)? = nil
        var useWhisper = false
        if chosen.isWhisper, asrOverride == nil {
            if engine != nil { useWhisper = true } else { useWhisper = await WhisperEngine.shared.isLoaded(chosen) }
        }
        if useWhisper {
            external = { audio in try await WhisperEngine.shared.transcribe(audio, engine: chosen) }
        }
        let t = try await SpeechEngine.shared.dictate(samples: samples, live: live, session: session,
                                                      asrOverride: asrOverride, external: external, enrolledVoice: enrolledVoice,
                                                      wordCheck: wordCheck)
        let t0 = Date()
        // 0.7.6: learned fix-ups + "Boost my words" first, then the rules (fillers, false starts,
        // numbers, capitals) and your vocabulary list. All < 20 ms.
        let steps = textSteps(t.text, removeFillers: removeFillers)
        var text = steps.cleaned
        var method: CleanupMethod = removeFillers ? .rules : .none
        var ai: AIOutcome = .off
        if useAI, t.audioSeconds < aiMinimumSeconds { ai = .short }
        if useAI, t.audioSeconds >= aiMinimumSeconds, !t.text.isEmpty, AppleIntelligence.isAvailable {
            // Race Apple Intelligence against a timer: the paste never waits longer than aiTimeout.
            let raw = steps.heard
            let smart: (String, CleanupMethod)? = await withTaskGroup(of: (String, CleanupMethod)?.self) { group in
                group.addTask {
                    // Awaited here, not earlier: a short dictation never waits for Apple Intelligence.
                    await TextCleanup.clean(raw, useAI: true, removeFillers: removeFillers, prepared: await preparedAI?.value)
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(aiTimeout * 1_000_000_000))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let smart { text = Vocabulary.apply(smart.0); method = smart.1 }
            ai = smart.map { $0.1 == .appleIntelligence ? .used : .unused } ?? .timeout
        }
        return Result(transcript: t, text: text, heard: steps.heard, method: method,
                      cleanupSeconds: Date().timeIntervalSince(t0), ai: ai)
    }

    /// The text steps that need no model, in order: learned fix-ups, "Boost my words"
    /// (Engine/Learning.swift), then clean-up rules and the Vocabulary text pass. Style comes after
    /// (DictationStyle.finish). Pure, so the self-test checks the order on plain text.
    static func textSteps(_ raw: String, removeFillers: Bool, rules: [FixUpRule]? = nil,
                          terms: [VocabularyTerm] = Vocabulary.terms, boost: Bool = WordBoost.enabled,
                          log: Bool = true) -> (heard: String, cleaned: String, learning: Learning.Outcome) {
        let learned = Learning.afterRecognition(raw, rules: rules, terms: terms, boost: boost, log: log)
        let heard = learned.text
        let cleaned = Vocabulary.apply(removeFillers ? TextCleanup.rules(heard) : TextCleanup.light(heard), terms: terms)
        return (heard, cleaned, learned)
    }
}

@MainActor
final class DictationController: ObservableObject {
    enum State: Equatable {
        case idle, listening, transcribing
        case done(String), failed(String)
        /// Text was copied, but typing needs Accessibility (capsule shows a Fix button).
        case needsAccess
        var isFailure: Bool {
            switch self { case .failed, .needsAccess: return true; default: return false }
        }
        var isBusy: Bool { self == .listening || self == .transcribing }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var levels: [Float] = Array(repeating: 0, count: 16)
    @Published private(set) var elapsed: TimeInterval = 0
    /// 0.8: too loud for this mic right now (NoiseMeter.swift); the capsule says so.
    @Published private(set) var tooLoud = false
    private var noiseMeter = NoiseMeter()

    let hotkeys = HotkeyManager()
    private let mic = MicCapture()
    private let overlay = OverlayPanel()
    /// Mic level history that the overlay's bars are drawn from.
    let tape = LevelTape()
    /// Microphone audio on its way to the live voice detector, in order.
    private let liveFeedBox = LiveFeedBox()
    private var liveFeed: AsyncStream<[Float]>.Continuation? {
        get { liveFeedBox.get() }
        set { liveFeedBox.set(newValue) }
    }
    private var liveConsumer: Task<Void, Never>?
    /// Each recording gets a fresh id; audio, live VAD state and the result are tied to it, so
    /// an old recording's text can never be inserted for a new one.
    private var session = UUID()
    private var sessionEnrolledVoice: [[Float]]?
    /// 0.9.4: your voiceprint for the word-level check (Settings › Only my voice › Skip other voices).
    private var sessionWordCheck: WordVoiceCheck.Request?
    /// Chorus and the microphone of this recording.
    private var sessionChorus: Chorus?
    private var sessionMic: Task<MicDevice?, Never>?
    /// Apple Intelligence, started while you talk (Dictation.aiPrepareAfter). One per recording.
    private var aiPrep: (startedAt: Date, task: Task<AppleIntelligence.Prepared?, Never>)?
    /// 0.9.4: the noise meter said "Too loud here" at any point of this take.
    private var sawTooLoud = false
    private weak var store: Store?
    private weak var recorder: Recorder?
    private var startedAt: Date?
    private var pressedAt: Date?
    /// For the TIMING dictation line: the last press or finished dictation, and this press's facts.
    private var lastActivityAt: Date?
    private var pressIdle: Double?
    private var pressModelsReady = false
    private var ticker: Timer?
    private var hideWork: DispatchWorkItem?
    /// Where the text goes: the app + text box in front when you started talking.
    private var target: FocusTarget?
    /// 0.7.3 hands-free: double-tap the hold key to keep listening without holding; tap once to stop.
    @Published private(set) var handsFree = false
    private var lastTapAt: Date?
    private var swallowNextRelease = false
    /// Two taps closer than this = hands-free.
    static let doubleTapWindow: TimeInterval = 0.45

    /// 0.9.1.0: the capsule message when the Free week's words are used up.
    static let limitMessage = "Free limit: 10,000 words this week"

    /// Holding less than this = an accidental tap: ignored (Handy uses 300 ms too).
    static let minimumHold: TimeInterval = 0.3
    /// Safety limit so a stuck key can't record forever.
    static let maximumLength: TimeInterval = 10 * 60

    /// Only for `Scribe --snapshot` (CI screenshots): show the overlay in a given state with fake levels.
    func setPreview(state: State, levels: [Float], elapsed: TimeInterval) {
        self.state = state
        self.levels = levels
        self.elapsed = elapsed
    }

    /// Stack the dictation capsule next to the meeting capsule while a meeting records.
    var overlayLift: CGFloat {
        get { overlay.lift }
        set { overlay.lift = newValue }
    }

    private func showOverlay() {
        overlay.lift = recorder?.isRecording == true ? 40 : 0
        overlay.show(DictationOverlayView().environmentObject(self))
    }

    func attach(store: Store, recorder: Recorder) {
        self.store = store
        self.recorder = recorder
        mic.onLevel = { [weak self] level in
            guard let self, self.state == .listening else { return }
            self.levels.removeFirst()
            self.levels.append(level)
            self.tape.add(level)
            if self.noiseMeter.feed(level: level, at: Date().timeIntervalSinceReferenceDate) {
                self.tooLoud = self.noiseMeter.tooLoud
                if self.tooLoud { self.sawTooLoud = true }
            }
        }
        // Every slice of mic audio also goes to the live voice detector (see SpeechEngine).
        let box = liveFeedBox
        mic.onSamples = { @Sendable chunk in box.get()?.yield(chunk) }
        mic.onFirstAudio = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let p = self.pressedAt else { return }
                Perf.log.info("press → first audio: \(Date().timeIntervalSince(p) * 1000, format: .fixed(precision: 0))ms")
                // 0.9: kept for the first-press line in scribe.log.
                if !TachysEngine.firstPressLogged, var t = TachysEngine.firstPressTimes, t.firstAudio == nil {
                    t.firstAudio = Date().timeIntervalSince(p) * 1000
                    TachysEngine.firstPressTimes = t
                }
            }
        }
        // 0.8.2: no audio even after a restart and a fallback mic → the capsule's problem state.
        mic.onProblem = { [weak self] message in
            MainActor.assumeIsolated {
                guard let self, self.state == .listening else { return }
                self.handsFree = false
                self.ticker?.invalidate()
                _ = self.mic.stop()
                self.stopLiveFeed(cancel: true)
                self.flash(.failed(message))
            }
        }
        // 0.8.2: the mic keeps running ~1.5 s after a take, so a quick next press (double-tap
        // hands-free, a retry) is instant and keeps the 0.4 s before the press. Not on Bluetooth.
        mic.lingerSeconds = 1.5
        // Build the mic engine now (the mic stays off), so the first press doesn't pay for it.
        if Permissions.microphoneGranted { mic.prepare() }
        hotkeys.onHoldStart = { [weak self] in
            guard let self else { return }
            // Hands-free and listening: this tap stops it (its release is ignored).
            if self.handsFree, self.state == .listening {
                self.swallowNextRelease = true
                self.finish()
                return
            }
            let isDoubleTap = DictationSettings.doubleTapHandsFree
                && (self.lastTapAt.map { Date().timeIntervalSince($0) < Self.doubleTapWindow } ?? false)
            self.lastTapAt = nil
            self.begin()
            if isDoubleTap, self.state == .listening {
                self.handsFree = true
                self.swallowNextRelease = true
            }
        }
        hotkeys.onHoldEnd = { [weak self] held in
            guard let self else { return }
            if self.swallowNextRelease { self.swallowNextRelease = false; return }
            if self.handsFree { return }
            if held < Self.minimumHold {
                self.lastTapAt = Date()
                self.cancel(silently: true)
            } else {
                self.finish()
            }
        }
        hotkeys.onHoldInterrupted = { [weak self] in
            guard let self, self.state == .listening else { return }
            self.swallowNextRelease = false
            self.cancel(silently: true)
        }
        hotkeys.onToggle = { [weak self] in self?.toggle() }
        hotkeys.onEscape = { [weak self] in
            guard let self, self.state == .listening else { return }
            self.cancel(silently: false)
        }
        hotkeys.start()
        FocusTracker.start()
    }

    /// Menu bar button / toggle shortcut.
    func toggle() {
        switch state {
        case .listening: finish()
        case .transcribing: break
        default: begin()
        }
    }

    // MARK: - Steps

    /// Press → listening, as fast as possible (0.7.2):
    ///  • the capsule shows at once; the mic engine (built at launch) starts on its own queue;
    ///  • if the speech models are still loading (just after launch or an update), we listen anyway
    ///    and keep the audio; on release the text comes as soon as the models are ready.
    /// Perf logs: "press → capsule", "press → mic running", "press → first audio".
    func begin() {
        guard !state.isBusy else { return }
        guard store?.engineReady == true || store?.dictationFilesReady == true else {
            flash(.failed("Downloading the speech model…"))
            return
        }
        guard recorder?.isRecording != true else {
            flash(.failed("A meeting is recording"))
            return
        }
        // 0.9.1.0: Free includes 10,000 words a week. A NEW dictation is refused before you say
        // anything, so no spoken words are ever lost (the one that crossed the limit was typed).
        if let store, PlanGate.dictationBlocked(wordsThisWeek: store.dictationStats.wordsThisWeek, pro: ProModel.shared.isPro) {
            flash(.failed(Self.limitMessage))
            ProModel.shared.ask(.unlimitedDictation)
            return
        }
        guard Permissions.microphoneGranted else {
            Task {
                _ = await Recorder.requestPermission()
                if !Permissions.microphoneGranted { self.flash(.failed("Allow the microphone in Settings")) }
            }
            return
        }
        // 0.8.2: the press time is the key event's own time (a busy main thread can delay it).
        let eventDelay = hotkeys.takePressDelay()
        let pressed = Date().addingTimeInterval(-eventDelay)
        pressedAt = pressed
        pressIdle = lastActivityAt.map { max(0, pressed.timeIntervalSince($0)) }
        lastActivityAt = pressed
        pressModelsReady = store?.engineReady == true
        // 0.8.2: capture first. The live voice detector's feed exists before the mic starts (the
        // stream buffers every slice until the detector runs, even while the models load), then
        // the mic starts on its own queue; everything else comes after.
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        liveFeed = continuation
        session = UUID()
        aiPrep = nil
        let mySession = session
        mic.start(pressedAt: pressed) { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.session == mySession else { return }
                if let error {
                    guard self.state == .listening else { return }
                    self.ticker?.invalidate()
                    self.stopLiveFeed(cancel: true)
                    self.flash(.failed(AVCaptureDevice.default(for: .audio) == nil
                                       ? "No microphone found" : "Mic error: \(error.localizedDescription)"))
                    return
                }
                Perf.log.info("press → mic running: \(Date().timeIntervalSince(pressed) * 1000, format: .fixed(precision: 0))ms")
            }
        }
        if eventDelay > 0.05 {
            let d = Int(eventDelay * 1000)
            DispatchQueue.global(qos: .utility).async { AppLog.log("TIMING dictation: key event reached Scribe \(d) ms late (main thread busy)") }
        }
        // 0.8.1: version line in scribe.log at the start of each dictation (off the main thread).
        DispatchQueue.global(qos: .utility).async { AppLog.logVersion("dictation start") }
        // 0.9.1.0: Only my voice is part of Pro.
        sessionEnrolledVoice = DictationVoiceFilter.enrollment(enabled: DictationSettings.onlyMyVoice && ProModel.shared.isPro,
                                                               person: store?.myPerson)
        // 0.9.4: the word-level check (Off / Auto / Always). Only with a trained My voice; same Pro
        // gate as Only my voice. It runs on finished words, so early sentences and Tachys stay on.
        sessionWordCheck = DictationSettings.wordCheckRequest(pro: ProModel.shared.isPro, person: store?.myPerson,
                                                              whisper: DictationEngine.current.isWhisper)
        sawTooLoud = false
        let earlyParts = sessionEnrolledVoice == nil && !DictationEngine.current.isWhisper
        let rewarm = !DictationEngine.current.isWhisper
        let voiceGrid = sessionWordCheck != nil
        // Chorus (Family/Chorus.swift) listens along: which conditions, and cleaning when it helps.
        let chorus = ChorusHost.active
        sessionChorus = chorus
        sessionMic = Task.detached(priority: .utility) { MicDevices.current() }
        liveConsumer = Task.detached(priority: .userInitiated) {
            // 0.8.6: a press after a quiet spell re-warms Parakeet while you talk (not for Whisper).
            await SpeechEngine.shared.liveVadStart(session: mySession, earlyParts: earlyParts, rewarm: rewarm, voiceGrid: voiceGrid)
            await chorus?.start(mySession)
            for await chunk in stream {
                await SpeechEngine.shared.liveVadFeed(chunk)
                await chorus?.feed(chunk, mySession)
            }
        }
        hideWork?.cancel()
        // Remember where you are NOW (app + text box), so the words go there even if focus moves.
        target = FocusTracker.capture()
        if !Permissions.accessibilityGranted {
            FocusTracker.log.info("dictation started without Accessibility: text will be copied, not typed")
        }
        levels = Array(repeating: 0, count: levels.count)
        startedAt = Date()
        elapsed = 0
        tape.reset()
        noiseMeter.reset()
        tooLoud = false
        state = .listening
        showOverlay()
        Perf.log.info("press → capsule: \(Date().timeIntervalSince(pressed) * 1000, format: .fixed(precision: 0))ms (models ready: \(self.store?.engineReady == true, privacy: .public))")
        if !TachysEngine.firstPressLogged, TachysEngine.firstPressTimes == nil {
            TachysEngine.firstPressTimes = (capsule: Date().timeIntervalSince(pressed) * 1000, firstAudio: nil)
        }
        if DictationSettings.sounds { NSSound(named: "Tink")?.play() }
        ticker = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let s = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(s)
                if self.aiPrep == nil, self.elapsed >= Dictation.aiPrepareAfter, DictationStyle.current.useAI {
                    self.aiPrep = (Date(), Task.detached(priority: .userInitiated) { TextCleanup.prepareAI() })
                }
                if self.elapsed > Self.maximumLength { self.finish() }
            }
        }
    }

    func cancel(silently: Bool) {
        guard state == .listening else { return }
        handsFree = false
        ticker?.invalidate()
        aiPrep = nil
        _ = mic.stop()
        stopLiveFeed(cancel: true)
        if silently {
            state = .idle
            overlay.hide()
        } else {
            flash(.done("Cancelled"))
        }
    }

    func finish() {
        guard state == .listening else { return }
        let keyUp = Date().addingTimeInterval(-hotkeys.releaseDelay)     // TIMING only
        let keyDown = pressedAt ?? keyUp
        let idleBefore = pressIdle, readyAtPress = pressModelsReady
        handsFree = false
        ticker?.invalidate()
        tape.stop()
        state = .transcribing
        if DictationSettings.sounds { NSSound(named: "Pop")?.play() }
        let released = Date()
        let mySession = session
        let enrolledVoice = sessionEnrolledVoice
        sessionEnrolledVoice = nil
        var wordCheck = sessionWordCheck
        wordCheck?.noisy = sawTooLoud || tooLoud
        sessionWordCheck = nil
        let aiPrep = self.aiPrep
        self.aiPrep = nil
        let chorus = sessionChorus, micTask = sessionMic
        sessionChorus = nil
        sessionMic = nil
        Task {
            // Keep listening 150 ms after you let go, so the last sound isn't cut off.
            // Tachys: skipped when you had already stopped talking (≥ 0.4 s of quiet at the end).
            let quiet = await SpeechEngine.shared.tachysQuietNow()
            if !quiet { try? await Task.sleep(nanoseconds: 150_000_000) }
            let stopAt = Date()
            let samples = mic.stop()
            let stoppedAt = Date()
            let firstAudioMs = mic.pressToFirstAudioMs
            let consumer = stopLiveFeed(cancel: false)
            guard Double(samples.count) / 16_000 >= Self.minimumHold else {
                await SpeechEngine.shared.liveVadCancel()
                guard mySession == session, state == .transcribing else { return }
                if samples.isEmpty {
                    let hint = Permissions.microphoneGranted
                        ? "No mic audio. Check Settings › Dictation › Microphone."
                        : "Allow the microphone in Settings"
                    flash(.failed(hint))
                } else {
                    state = .idle
                    overlay.hide()
                }
                return
            }
            await consumer?.value          // the live VAD has seen every slice (takes ~ms)
            let feedDone = Date()
            // Models still loading (right after launch/update)? The audio is safe; wait for them.
            var waitedMs = 0.0
            if await !SpeechEngine.shared.isDictationReady {
                let tw = Date()
                let ok = await SpeechEngine.shared.waitUntilDictationReady(timeout: 90)
                waitedMs = Date().timeIntervalSince(tw) * 1000
                Perf.log.info("release: waited \(waitedMs, format: .fixed(precision: 0))ms for the models (ready: \(ok, privacy: .public))")
                guard ok else { flash(.failed("Speech model didn't load")); return }
            }
            let modelsReadyAt = Date()
            Perf.log.info("key release → mic stopped + live VAD caught up: \(Date().timeIntervalSince(released) * 1000, format: .fixed(precision: 0))ms")
            do {
                // 0.7.3 Style (Natural / Polished / Exact) + Dictionary replacements: DictationStyle.swift.
                let style = DictationStyle.current
                // Chorus: usually hands back the same sound in about a millisecond. When it changed
                // something, what was prepared while you talked is for the old sound: start fresh.
                let micDevice = await micTask?.value
                let take = await chorus?.finish(samples, mySession, mic: micDevice?.uid)
                let changed = take?.changed == true
                if changed { await SpeechEngine.shared.liveVadCancel(session: mySession) }
                let r = try await Dictation.run(samples: take?.samples ?? samples, useAI: style.useAI,
                                                removeFillers: style.removeFillers, live: !changed,
                                                session: mySession, enrolledVoice: enrolledVoice, wordCheck: wordCheck,
                                                preparedAI: aiPrep?.task)
                guard mySession == session else { return }      // a newer recording started: drop this one
                let finalText = style.finish(cleaned: r.text, raw: r.heard)
                guard !finalText.isEmpty else {
                    flash(.done("Didn't catch that"))
                    return
                }
                let text = finalText + (DictationSettings.trailingSpace ? " " : "")
                let textReady = Date()
                let paste = await TextInserter.insert(text, target: target, restoreClipboard: DictationSettings.restoreClipboard)
                let outcome = paste.outcome
                lastActivityAt = Date()
                let pt = paste.timing
                let t = r.transcript
                logTiming(DictationTiming(
                    pressed: keyDown, released: keyUp, micStopRequested: stopAt, micStopped: stoppedAt,
                    feedDone: feedDone, modelsReady: modelsReadyAt, textReady: textReady, sent: pt?.sentAt,
                    idle: idleBefore, uptime: keyDown.timeIntervalSince(TachysEngine.processStart),
                    modelsReadyAtPress: readyAtPress, pressToAudioMs: firstAudioMs,
                    audioSeconds: t.audioSeconds, tachys: t.tachys, quiet: quiet, ai: r.ai.rawValue,
                    aiHeadStartMs: aiPrep.map { modelsReadyAt.timeIntervalSince($0.startedAt) * 1000 },
                    parts: [("chorus", take?.ms), ("vad", t.vadSeconds * 1000), ("asr", t.asrSeconds * 1000),
                            ("voice_check", t.voiceCheck?.addedMs), ("vocab", t.boostSeconds * 1000),
                            ("cleanup", r.cleanupSeconds * 1000), ("refocus", pt?.refocusMs),
                            ("direct", pt?.directMs), ("clipboard", pt?.clipboardMs), ("modifiers", pt?.modifiersMs)],
                    method: outcome.rawValue, app: target?.bundleID ?? "unknown"), paste: pt)
                let entry = DictationEntry(date: Date(), text: finalText, raw: r.transcript.text,
                                           method: style == .exact ? .none : r.method,
                                           audioSeconds: r.transcript.audioSeconds,
                                           latencySeconds: Date().timeIntervalSince(released),
                                           appBundleID: target?.bundleID, appName: target?.appName,
                                           style: style.rawValue)
                let wordsBefore = store?.dictationStats.wordsThisWeek ?? 0
                store?.addDictation(entry)
                // 0.9.1.0: this dictation crossed the Free weekly limit. It was typed in full above;
                // only now does the upgrade prompt show.
                let crossed = PlanGate.crossedLimit(before: wordsBefore, after: store?.dictationStats.wordsThisWeek ?? 0,
                                                    pro: ProModel.shared.isPro)
                if crossed { ProModel.shared.ask(.unlimitedDictation) }
                // 0.7.3: only with Settings › Models › "Save my corrections" on (off by default):
                // keep this clip locally so a later correction can pair it with the fixed text.
                if CorrectionStore.enabled, let base = store?.folder {
                    CorrectionStore.keepPending(base, id: entry.id, samples: samples)
                }
                if let take, let chorus {
                    ChorusHost.after(take, chorus: chorus, samples: samples, mic: micDevice, words: !t.text.isEmpty,
                                     busy: { [weak self] in await self?.isBusyForPractice ?? true })
                }
                let releaseMs = Date().timeIntervalSince(released) * 1000
                Perf.log.info("key release → text inserted: \(releaseMs, format: .fixed(precision: 0))ms")
                Perf.log.info("Tachys release→text: \(releaseMs, format: .fixed(precision: 0))ms (speculative pass: \(r.transcript.tachys, privacy: .public), tail wait skipped: \(quiet, privacy: .public), audio \(r.transcript.audioSeconds, format: .fixed(precision: 1))s)")
                if r.transcript.tachys != "off" { TachysEngine.record(releaseToTextMs: releaseMs, hit: r.transcript.tachys == "hit") }
                TachysEngine.logFirstPress(releasedAt: released, releaseToTextMs: releaseMs, waitedMs: waitedMs)
                switch outcome {
                case .typedDirectly, .pasted:
                    let app = target?.appName ?? ""
                    flash(.done(app.isEmpty ? "Pasted" : "Pasted into \(app)"))
                case .secureField: flash(.done("Not typed — that's a password field"))
                case .needsAccessibility: flash(.needsAccess)
                case .copiedOnly: flash(.done("Copied — press ⌘V"))
                }
            } catch {
                flash(.failed(error.localizedDescription))
            }
        }
    }

    /// Write the TIMING dictation line, after the clipboard decision (≤ ~3 s later) so it can say
    /// when the app took the text. Nothing waits for this.
    private func logTiming(_ timing: DictationTiming, paste: PasteTiming?) {
        Task { @MainActor in
            var timing = timing
            if let done = paste?.directDoneAt {
                timing.inserted = done
                timing.via = "read-back"
            } else if let provider = paste?.provider {
                _ = await paste?.readWatch?.value
                timing.inserted = provider.firstRead
                timing.via = provider.firstRead == nil ? "never-read" : "clipboard-read"
            }
            let ms = timing.headlineMs, detail = timing.detail
            DispatchQueue.global(qos: .utility).async { AppLog.timing("dictation", ms: ms, detail: detail) }
        }
    }

    /// Ends the live VAD feed. Returns the consumer task so the caller can wait for it.
    @discardableResult
    private func stopLiveFeed(cancel: Bool) -> Task<Void, Never>? {
        liveFeed?.finish()
        liveFeed = nil
        let c = liveConsumer
        liveConsumer = nil
        if cancel {
            c?.cancel()
            let chorus = sessionChorus
            sessionChorus = nil
            sessionMic = nil
            Task { await SpeechEngine.shared.liveVadCancel(); await chorus?.cancel() }
        }
        return c
    }

    /// Practice waits while you dictate or record a meeting.
    private var isBusyForPractice: Bool { state.isBusy || recorder?.isRecording == true }

    /// Show a message in the overlay for a moment, then hide it.
    private func flash(_ s: State) {
        state = s
        showOverlay()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.state.isBusy else { return }
                self.state = .idle
                self.overlay.hide()
            }
        }
        hideWork = work
        let seconds: Double
        switch s {
        case .needsAccess: seconds = 7          // long enough to click Fix
        case .done(let m) where m.hasPrefix("Copied") || m.hasPrefix("Not typed"): seconds = 2.5
        case .done(let m) where m.hasPrefix("Pasted"): seconds = 1.4
        case .failed: seconds = 4
        default: seconds = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// Holds the live-VAD stream so the audio thread can reach it without touching the main actor.
final class LiveFeedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: AsyncStream<[Float]>.Continuation?
    func get() -> AsyncStream<[Float]>.Continuation? { lock.lock(); defer { lock.unlock() }; return cont }
    func set(_ c: AsyncStream<[Float]>.Continuation?) { lock.lock(); cont = c; lock.unlock() }
}
