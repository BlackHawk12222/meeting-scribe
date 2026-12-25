// Store.swift
// Saves meetings, the voice library and recent dictations as JSON in
//   ~/Library/Application Support/Scribe/
// Nothing is uploaded anywhere.
// (Older versions were called Meeting Scribe and were sandboxed; their data is copied over once.)

import Foundation
import SwiftUI
import AppKit

@MainActor
final class Store: ObservableObject {
    @Published var meetings: [Meeting] = []
    @Published var people: [Person] = [] {
        // Names of people you named join the dictation word list (Vocabulary.personalNames).
        didSet { Vocabulary.setPersonalNames(fromPeople: people.map(\.name)) }
    }
    /// 0.9.2: voices to fold into Background in every meeting (Store+Background.swift).
    @Published var ignoredVoices: [IgnoredVoice] = []
    @Published var engineStatus: String = "Starting…"
    @Published var engineReady = false
    /// 0.7.2: the dictation model files are on disk (loading may still be going on). Dictation
    /// already listens in this state and transcribes as soon as loading finishes.
    @Published var dictationFilesReady = false
    @Published var engineError: String?
    @Published var progressText: [UUID: String] = [:]
    /// 0...1 while models download (nil = not downloading). Shown in onboarding + the banner.
    @Published var modelProgress: Double?
    @Published var dictations: [DictationEntry] = []
    /// 0.7.3: words per day and per app, kept for every day (the history above keeps 200 entries).
    /// Feeds Home and Dictation stats (Storage/DictationStats.swift).
    @Published var dictationLedger = DictationLedger()
    /// 0.7.3: the Profile page (display name, member-since; photo kept as profile-photo.png).
    /// Stored only in this folder, never uploaded (Storage/Store+Profile.swift).
    @Published var profile = UserProfile()
    @Published var profilePhoto: NSImage?
    /// Self-test: how many times a confirmed speaker re-taught a person's voiceprint (Name voices).
    var voiceprintUpdates = 0
    /// 0.7.3 "Learn from my fixes": what the last edit taught (the toast with Undo).
    @Published var learnedToast: [FixUpRule] = []

    let folder: URL
    let audioFolder: URL
    private var meetingsURL: URL { folder.appendingPathComponent("meetings.json") }
    private var voicesURL: URL { folder.appendingPathComponent("voices.json") }
    private var dictationsURL: URL { folder.appendingPathComponent("dictations.json") }
    private var ignoredVoicesURL: URL { folder.appendingPathComponent("ignored-voices.json") }

    init(folder: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let base = folder ?? support.appendingPathComponent("Scribe", isDirectory: true)
        self.folder = base
        self.audioFolder = base.appendingPathComponent("Audio", isDirectory: true)
        if folder == nil { Self.migrateFromMeetingScribe(to: base, support: support) }
        try? FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true)
        load()
    }

    /// One time: copy data from the old sandboxed "Meeting Scribe" app, if there is any.
    /// (macOS may ask "Scribe would like to access data from other apps" — that's this copy.)
    private static func migrateFromMeetingScribe(to base: URL, support: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: base.appendingPathComponent("meetings.json").path),
              !UserDefaults.standard.bool(forKey: "migratedFromMeetingScribe") else { return }
        UserDefaults.standard.set(true, forKey: "migratedFromMeetingScribe")
        let candidates = LegacyMigration.oldMeetingScribeContainers() + [
            support.appendingPathComponent("MeetingScribe"),
        ]
        for old in candidates where fm.fileExists(atPath: old.appendingPathComponent("meetings.json").path) {
            try? fm.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.copyItem(at: old, to: base)) != nil { return }
        }
    }

    // MARK: - Saving / loading

    private func load() {
        Self.flushSaves()            // 0.8.4: a save still being written lands before we read
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        // A list that can't be read in full is copied aside first (see readList), so the next
        // save never overwrites the only copy of someone's meetings or voices.
        let m = Self.readList(meetingsURL, dec, as: Meeting.self)
        if let m = m.items {
            // A meeting that was mid-processing when the app quit gets retried.
            meetings = m.map { var x = $0; if x.status == .processing { x.status = .recorded }; return x }
        }
        // 0.8.5: a recording cut off by a crash comes back as a meeting (only when the list itself
        // was read fine, so a damaged list never turns every old file into a "new" meeting).
        if m.complete { recoverUnfinishedRecordings() }
        if let p = Self.readList(voicesURL, dec, as: Person.self).items { people = p }
        if let x = Self.readList(dictationsURL, dec, as: DictationEntry.self).items { dictations = x }
        if let x = Self.readList(ignoredVoicesURL, dec, as: IgnoredVoice.self).items { ignoredVoices = x }
        loadDictationLedger()
        loadProfile()
    }

    /// 0.8.4: saving no longer blocks the window. The three lists are copied (cheap: Swift arrays
    /// are copy-on-write) and turned into JSON + written on a background queue, one save at a
    /// time, in order. If several saves pile up, only the newest is written (it has everything).
    /// Before, every dictation re-wrote every meeting and voice as pretty-printed JSON on the
    /// main thread. Quitting waits for the last save (flushSaves, AppDelegate).
    func save() {
        let m = meetings, p = people, d = dictations, iv = ignoredVoices
        let urls = (meetingsURL, voicesURL, dictationsURL, ignoredVoicesURL)
        let serial = saveSerial
        let ticket = serial.next()
        Self.saveQueue.async {
            guard serial.isLatest(ticket) else { return }
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            Self.write(m, to: urls.0, enc)
            Self.write(p, to: urls.1, enc)
            Self.write(d, to: urls.2, enc)
            if !iv.isEmpty || FileManager.default.fileExists(atPath: urls.3.path) {
                Self.write(iv, to: urls.3, enc)
            }
        }
    }

    /// One list to disk. A failed write (disk full, no permission) used to vanish in `try?`;
    /// now it goes to ~/Library/Logs/Scribe/scribe.log with the file name and the reason.
    nonisolated private static func write<T: Encodable>(_ list: [T], to url: URL, _ enc: JSONEncoder) {
        do { try enc.encode(list).write(to: url, options: .atomic) }
        catch { AppLog.log("SAVE FAILED \(url.lastPathComponent): \(error.localizedDescription)") }
    }

    /// Reads one saved list, keeping every entry that still decodes.
    ///  • no file → (nil, complete: true): first launch, nothing to keep.
    ///  • every entry read → (all, true).
    ///  • some entries (or the whole file) unreadable → the file is COPIED to
    ///    "<name>.unreadable-<time>.json" next to it, then (what could be read, false).
    /// Before, one bad entry made the whole list empty, and the next save wrote that empty list
    /// over the file: every meeting, voice or dictation in it was gone.
    nonisolated static func readList<T: Decodable>(_ url: URL, _ dec: JSONDecoder, as: T.Type) -> (items: [T]?, complete: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return (nil, true) }
        var kept: [T] = []
        var dropped = 0
        var whole = false
        if let data = try? Data(contentsOf: url), let rows = try? dec.decode([Lossy<T>].self, from: data) {
            kept = rows.compactMap(\.value)
            dropped = rows.count - kept.count
        } else {
            whole = true
        }
        if !whole && dropped == 0 { return (kept, true) }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp)-\(UUID().uuidString.prefix(4)).json")
        do {
            try fm.copyItem(at: url, to: backup)
            AppLog.log("LOAD \(url.lastPathComponent): \(whole ? "couldn't read the file" : "\(dropped) of \(kept.count + dropped) entries couldn't be read"); original kept as \(backup.lastPathComponent)")
        } catch {
            // A copy needs free space; a rename doesn't. Move the original aside instead, so the
            // next save writes a new file and never replaces the old one.
            do {
                try fm.moveItem(at: url, to: backup)
                AppLog.log("LOAD \(url.lastPathComponent): copy failed (\(error.localizedDescription)); original moved to \(backup.lastPathComponent)")
            } catch let moveError {
                AppLog.log("LOAD \(url.lastPathComponent): couldn't back up the unreadable file (\(moveError.localizedDescription))")
            }
        }
        return (kept, false)
    }

    nonisolated static let saveQueue = DispatchQueue(label: "com.blackhawk12222.Scribe.save", qos: .utility)
    private let saveSerial = SaveSerial()

    /// Wait until every queued save is on disk (app quit, reloading a library).
    nonisolated static func flushSaves() { saveQueue.sync {} }

    // MARK: - Models

    /// Startup: get DICTATION working as fast as possible, then the meeting models.
    ///  1. ModelStore checks what's on disk and downloads only missing/changed files
    ///     (in parallel, resumable) — usually nothing at all after the first launch.
    ///  2. FluidAudio loads Parakeet + the voice detector → dictation works.
    ///  3. In the background: the speaker models (22 MB) for meetings.
    func prepareEngine() async {
        engineReady = false
        engineError = nil
        let models = ModelStore.shared
        let speech = SpeechModel.current
        do {
            let needed = models.dictationComponents(speech)
            let watcher = Task { @MainActor in
                // Mirror download progress into the status line + progress bar.
                while !Task.isCancelled {
                    if let p = models.progress {
                        self.engineStatus = "Downloading speech model (one time) · \(p.text)"
                        self.modelProgress = p.fraction
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            defer { watcher.cancel() }
            engineStatus = "Checking models…"
            try await models.ensure(needed)
            watcher.cancel()
            modelProgress = nil
            dictationFilesReady = true
            // 0.7.2: dictation FIRST, alone. Meeting models, the vocabulary helper and Whisper wait
            // until dictation is loaded + warmed, so they don't fight it for the Neural Engine/CPU
            // right after launch (or an update).
            let tl = Date()
            try await SpeechEngine.shared.prepareDictation(model: speech) { msg, fraction in
                Task { @MainActor in
                    self.engineStatus = msg
                    self.modelProgress = fraction
                }
            }
            Perf.log.info("launch → dictation ready: \(Date().timeIntervalSince(tl) * 1000, format: .fixed(precision: 0))ms after the files check")
            engineReady = true
            engineError = nil
            modelProgress = nil
            engineStatus = "Ready"
            Task(priority: .utility) {
                // 0.8.7: each step waits for a quiet moment in dictation, so a press right after
                // launch doesn't share the Mac with model loading (a meeting that needs the
                // speaker models still loads them at once: process() doesn't wait).
                await SpeechEngine.shared.waitForDictationQuiet()
                await self.prepareVocabularyBoost()
                ChorusHost.load(store: self.folder)
                await SpeechEngine.shared.waitForDictationQuiet()
                _ = await self.prepareMeetingModels()
                await SpeechEngine.shared.waitForDictationQuiet()
                await SpeechEngine.shared.prewarmMeetings()
            }
            Task.detached(priority: .utility) { Vocabulary.preload() }
            Task(priority: .utility) { await self.prepareWhisperIfChosen() }
        } catch {
            modelProgress = nil
            engineError = "Model download/load failed: \(error.localizedDescription). Check your internet connection for the one-time download, then press Retry."
            return
        }
    }

    /// A Whisper dictation engine (Settings › Model): download (once) + load in the background.
    /// Until it's ready, dictation keeps using Parakeet.
    @Published var whisperStatus = ""
    func prepareWhisperIfChosen() async {
        let engine = DictationEngine.current
        guard engine.isWhisper else { whisperStatus = ""; return }
        do {
            whisperStatus = "Getting \(engine.shortTitle) ready…"
            try await ModelStore.shared.ensure(engine.componentIDs)
            try await WhisperEngine.shared.load(engine)
            whisperStatus = "\(engine.shortTitle) ready"
        } catch {
            whisperStatus = "\(engine.shortTitle) unavailable (\(error.localizedDescription)); using Parakeet"
        }
    }

    /// Settings › Vocabulary: "" = off/not loaded, else a short status line.
    @Published var vocabularyBoostStatus = ""

    /// The vocabulary helper: download (100 MB, once) + load, or unload when switched off.
    /// Never blocks dictation; the text pass works without it.
    func prepareVocabularyBoost() async {
        // 0.9.2: decode-time boosting for v3-family models (no helper model; v2 ignores it).
        await SpeechEngine.shared.setDecodeVocabulary(Vocabulary.terms)
        guard Vocabulary.acousticBoost else {
            await SpeechEngine.shared.unloadVocabularyBoost()
            vocabularyBoostStatus = ""
            return
        }
        do {
            vocabularyBoostStatus = "Getting the helper model ready…"
            try await ModelStore.shared.ensure(ModelStore.shared.vocabularyComponents)
            try await SpeechEngine.shared.loadVocabularyBoost(terms: Vocabulary.terms)
            vocabularyBoostStatus = "Ready"
        } catch {
            vocabularyBoostStatus = "Helper model unavailable: \(error.localizedDescription)"
        }
    }

    /// True once the speaker models are loaded (meetings can be processed).
    @Published var meetingModelsReady = false
    private var meetingPrep: Task<Bool, Never>?

    /// Make sure the meeting (speaker) models are downloaded and loaded. Safe to call many times.
    @discardableResult
    func prepareMeetingModels() async -> Bool {
        if meetingModelsReady { return true }
        if let t = meetingPrep { return await t.value }
        let t = Task { @MainActor () -> Bool in
            do {
                try await ModelStore.shared.ensure(ModelStore.shared.meetingComponents)
                try await SpeechEngine.shared.prepareMeetings { _, _ in }
                self.meetingModelsReady = true
                // Process anything recorded while models were loading.
                for m in self.meetings where m.status == .recorded { await self.process(m.id) }
                // 0.8.4: a meeting whose transcript was saved but whose notes weren't (Scribe quit
                // or crashed in between) gets its notes now.
                for m in self.meetings where m.status == .done && m.notes == nil && !m.utterances.isEmpty {
                    await self.makeNotes(m.id)
                }
                return true
            } catch {
                self.meetingPrepError = error.localizedDescription
                return false
            }
        }
        meetingPrep = t
        let ok = await t.value
        meetingPrep = nil
        return ok
    }
    @Published var meetingPrepError: String?

    // MARK: - Meetings

    func newRecordingURL() -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return audioFolder.appendingPathComponent("meeting_\(f.string(from: Date())).wav")
    }

    @discardableResult
    func addMeeting(audioURL: URL, duration: Double, title: String? = nil,
                    assignedMicTracks: [AssignedMicTrack] = []) -> Meeting {
        let f = DateFormatter()
        f.dateFormat = "EEE MMM d, h:mm a"
        var m = Meeting(title: title ?? "Meeting – \(f.string(from: Date()))", date: Date(),
                        duration: duration, audioFileName: audioURL.lastPathComponent)
        if !assignedMicTracks.isEmpty {
            let root = audioFolder.standardizedFileURL.path + "/"
            m.assignedMicTracks = assignedMicTracks.compactMap { track in
                let path = track.url.standardizedFileURL.path
                guard path.hasPrefix(root) else { return nil }
                return SavedMeetingInput(fileName: String(path.dropFirst(root.count)),
                                         speakerName: track.assignment.speakerName,
                                         isRoomBackup: track.assignment.isRoomBackup,
                                         gaps: track.gaps)
            }
        }
        meetings.insert(m, at: 0)
        save()
        Self.flushSaves()            // 0.8.5: a new meeting is on disk before anything else happens
        return m
    }

    func audioURL(for m: Meeting) -> URL { audioFolder.appendingPathComponent(m.audioFileName) }

    func index(of id: UUID) -> Int? { meetings.firstIndex { $0.id == id } }

    /// Transcribe + find speakers + match them to the voice library.
    func process(_ id: UUID) async {
        guard engineReady, index(of: id) != nil else { return }
        if meetings.first(where: { $0.id == id })?.assignedMicTracks == nil && !meetingModelsReady {
            if let i = index(of: id) { progressText[id] = "Getting the speaker models (one time)…"; meetings[i].status = .processing }
            guard await prepareMeetingModels() else {
                if let i = index(of: id) {
                    meetings[i].status = .failed
                    meetings[i].errorMessage = "Couldn't get the speaker models: \(meetingPrepError ?? "unknown error"). Check the internet and press Process again."
                    progressText[id] = nil
                    save()
                }
                return
            }
        }
        guard let i = index(of: id) else { return }
        meetings[i].status = .processing
        meetings[i].errorMessage = nil
        // 0.8.4: one meeting at a time (a second Stop waits its turn instead of running two
        // speaker searches at once, which doubled memory and slowed both).
        await acquireProcessing(id)
        await processNow(id)
        releaseProcessing()
        if meetings.first(where: { $0.id == id })?.status == .done { await makeNotes(id) }
    }

    private func processNow(_ id: UUID) async {
        guard let i = index(of: id) else { return }
        meetings[i].status = .processing
        if let tracks = meetings[i].assignedMicTracks {
            await processAssignedInputs(id, tracks: tracks)
            return
        }
        progressText[id] = "Transcribing and finding speakers…"
        let url = audioURL(for: meetings[i])
        let setting = DiarizerSetting(speakers: meetings[i].speakerCount)
        do {
            let started = Date()
            // 0.8.4: reading + resampling the recording happens off the main thread (an hour of
            // audio used to freeze the window for seconds right after Stop).
            let samples = try await Self.loadSamplesInBackground(url)
            // 0.8: the call track kept next to the meeting (Recorder) → room and call split.
            let callURL = CallSplit.sidecarURL(for: url)
            var call: [Float]? = nil
            if FileManager.default.fileExists(atPath: callURL.path) { call = try? await Self.loadSamplesInBackground(callURL) }
            let out = try await SpeechEngine.shared.process(samples: samples, callSamples: call, setting: setting) { line in
                Task { @MainActor in self.progressText[id] = line }
            }
            guard let j = index(of: id) else { return }
            unlearnMeeting(id)
            meetings[j].words = out.words
            meetings[j].utterances = out.utterances
            meetings[j].clusters = out.clusters
            meetings[j].duration = Double(samples.count) / 16_000
            meetings[j].processingSeconds = Date().timeIntervalSince(started)
            meetings[j].status = .done
            applyLibrary(to: id)
            applyBackgroundRules(to: id, samples: samples)
        } catch {
            if let j = index(of: id) {
                meetings[j].status = .failed
                meetings[j].errorMessage = error.localizedDescription
            }
        }
        progressText[id] = nil
        save()
    }

    private func inputURL(_ path: String) -> URL? {
        let folder = audioFolder.resolvingSymlinksInPath().standardizedFileURL
        let url = folder.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        return url.path.hasPrefix(folder.path + "/") ? url : nil
    }

    private func processAssignedInputs(_ id: UUID, tracks: [SavedMeetingInput]) async {
        let started = Date()
        do {
            struct CapturedWord {
                let word: Word
                let candidate: MeetingMicWords.Candidate
                let speaker: String
            }
            var entries: [CapturedWord] = []
            var names: [String: String] = [:]
            var clusters: [SpeakerCluster] = []
            var speechTracks = tracks
            if let j = index(of: id) {
                let call = CallSplit.sidecarURL(for: audioURL(for: meetings[j]))
                if FileManager.default.fileExists(atPath: call.path) {
                    speechTracks.append(SavedMeetingInput(fileName: call.lastPathComponent, speakerName: "Mac sound"))
                }
            }
            func isRoom(_ track: SavedMeetingInput) -> Bool {
                track.isRoomBackup == true || track.speakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            func strength(_ word: Word, on samples: [Float]) -> Float {
                let a = max(0, min(samples.count, Int(word.start * 16_000)))
                let b = max(a, min(samples.count, Int(word.end * 16_000)))
                guard b > a else { return 0 }
                var power: Float = 0
                for i in stride(from: a, to: b, by: 16) { power += samples[i] * samples[i] }
                return sqrt(power / Float(max(1, (b - a + 15) / 16)))
            }
            let savedPeople = people
            for (n, track) in speechTracks.enumerated() {
                guard let url = inputURL(track.fileName) else { throw CocoaError(.fileReadInvalidFileName) }
                let room = isRoom(track)
                progressText[id] = room ? "Checking room mic for missed speech…" : "Transcribing input \(n + 1) of \(speechTracks.count)…"
                let samples = try await Self.loadSamplesInBackground(url)
                guard samples.count >= 8_000, samples.contains(where: { abs($0) > 0.001 }) else { continue }

                if room {
                    // Match room voices separately. If diarization is unavailable, still recover
                    // unlabelled speech instead of failing the other tracks.
                    let roomResult = try? await SpeechEngine.shared.process(samples: samples)
                    let roomWords: [Word]
                    if let roomResult { roomWords = roomResult.words }
                    else { roomWords = try await SpeechEngine.shared.transcribe(samples: samples).words }
                    let roomLines = roomResult?.utterances ?? []
                    var labels: [String: String] = [:]
                    for cluster in roomResult?.clusters ?? [] {
                        labels[cluster.key] = MeetingMicVoiceMap.best(cluster.centroid, people: savedPeople)?.0.name
                    }
                    var lineIndex = 0
                    for word in roomWords {
                        let mid = (word.start + word.end) / 2
                        while lineIndex < roomLines.count && roomLines[lineIndex].end < mid { lineIndex += 1 }
                        let cluster = lineIndex < roomLines.count && roomLines[lineIndex].start <= mid
                            ? roomLines[lineIndex].speakerKey : "unknown"
                        let known = labels[cluster]
                        let named = tracks.first { candidate in !isRoom(candidate) && candidate.speakerName == known }
                        if !MeetingMicRoomCoverage.keepsWord(at: mid, assignedTrackGaps: named.map { $0.gaps ?? [] }) {
                            continue
                        }
                        let key = "room:\(n + 1):\(cluster)"
                        names[key] = labels[cluster] ?? "Room speaker"
                        entries.append(.init(word: word, candidate: .init(start: word.start, end: word.end,
                            text: word.text, route: n, strength: strength(word, on: samples), fromRoom: true), speaker: key))
                    }
                } else {
                    let result = try await SpeechEngine.shared.transcribe(samples: samples)
                    let key = "mic:\(n + 1)"
                    names[key] = track.speakerName
                    // Confidence adjusts gain-based bleed arbitration without discarding isolated audio.
                    for word in result.words {
                        let power = strength(word, on: samples) * (word.confidence ?? 0.8)
                        entries.append(.init(word: word, candidate: .init(start: word.start, end: word.end,
                             text: word.text, route: n, strength: power, fromRoom: false), speaker: key))
                    }
                }
            }
            func comesBefore(_ left: CapturedWord, _ right: CapturedWord) -> Bool {
                if left.word.start != right.word.start { return left.word.start < right.word.start }
                return left.speaker < right.speaker
            }
            let candidates: [MeetingMicWords.Candidate] = entries.map { (entry: CapturedWord) in entry.candidate }
            let kept: Set<Int> = MeetingMicWords.keep(candidates)
            var chronological: [CapturedWord] = kept.sorted().map { (index: Int) in entries[index] }
            chronological.sort(by: comesBefore)
            var lines: [Utterance] = []
            var offset = 0
            while offset < chronological.count {
                let first = chronological[offset]
                var end = offset + 1
                while end < chronological.count, chronological[end].speaker == first.speaker,
                      chronological[end].word.start - chronological[end - 1].word.end < 0.8,
                      chronological[end].word.end - first.word.start < 18 { end += 1 }
                let groupWords: [Word] = chronological[offset..<end].map { (entry: CapturedWord) in entry.word }
                let groupedLines: [Utterance] = SpeechEngine.utterances(words: groupWords, segments: [])
                for line in groupedLines {
                    lines.append(Utterance(start: line.start, end: line.end, speakerKey: first.speaker,
                                           text: line.text, fromRoomMic: first.candidate.fromRoom ? true : nil))
                }
                offset = end
            }
            let speakerLines: [String: [Utterance]] = Dictionary(grouping: lines, by: { (line: Utterance) in line.speakerKey })
            for (key, grouped) in speakerLines {
                let seconds: Double = grouped.reduce(0.0) { total, line in total + max(0, line.end - line.start) }
                clusters.append(SpeakerCluster(key: key, talkSeconds: seconds, centroid: [], spanEmbeddings: []))
            }
            guard let j = index(of: id) else { return }
            meetings[j].words = chronological.map { (entry: CapturedWord) in entry.word }
            meetings[j].utterances = lines
            meetings[j].clusters = clusters
            meetings[j].microphoneSpeakerNames = names
            meetings[j].processingSeconds = Date().timeIntervalSince(started)
            meetings[j].status = .done
        } catch {
            if let j = index(of: id) {
                meetings[j].status = .failed
                meetings[j].errorMessage = error.localizedDescription
            }
        }
        progressText[id] = nil
        save()
    }

    /// 16 kHz mono floats from a recording, decoded on a background thread.
    nonisolated static func loadSamplesInBackground(_ url: URL) async throws -> [Float] {
        try await Task.detached(priority: .userInitiated) { try SpeechEngine.loadSamples(url) }.value
    }

    // MARK: One meeting at a time

    private var processingBusy = false
    private var processingWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireProcessing(_ id: UUID) async {
        guard processingBusy else { processingBusy = true; return }
        progressText[id] = "Waiting for the meeting before it…"
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in processingWaiters.append(c) }
    }

    /// Hands the turn straight to the next waiting meeting (busy stays true), or frees it.
    private func releaseProcessing() {
        if processingWaiters.isEmpty { processingBusy = false } else { processingWaiters.removeFirst().resume() }
    }

    // MARK: - Notes

    @Published var notesInProgress: Set<UUID> = []

    /// Summary + key points + action items (Apple Intelligence if available, otherwise quick notes).
    func makeNotes(_ id: UUID) async {
        guard let m = meetings.first(where: { $0.id == id }), !m.utterances.isEmpty,
              !notesInProgress.contains(id) else { return }
        notesInProgress.insert(id)
        defer { notesInProgress.remove(id) }
        // 0.9.2: Background speakers (announcers, ignored voices…) are left out of the notes.
        let fg = m.foreground()
        let leftOut = BackgroundSpeakers.keys(m, onlyNamed: BackgroundSpeakers.onlyNamed).sorted()
        let lines = fg.utterances.map { NotesLine(speaker: displayName(m, key: $0.speakerKey), text: $0.text) }
        let useAI = UserDefaults.standard.object(forKey: "aiNotes") as? Bool ?? true
        var notes = await NotesMaker.make(lines: lines, useAI: useAI)
        notes.leftOut = leftOut
        if let j = index(of: id) { meetings[j].notes = notes }
        save()
        syncMeeting(id)
    }

    /// Queue this meeting's Markdown for the user's GitHub notes repo (if Sync is set up).
    /// Returns immediately; GitHubSync sends it in the background.
    func syncMeeting(_ id: UUID) {
        guard folderIsDefault, let m = meetings.first(where: { $0.id == id }), m.status == .done else { return }
        let md = Exporter.render(m, format: .md, name: { self.displayName(m, key: $0) })
        GitHubSync.shared.add(meeting: m, markdown: md)
    }

    /// Only the real library syncs (not the snapshot/self-test sample stores).
    private var folderIsDefault: Bool {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return folder.standardizedFileURL == support.appendingPathComponent("Scribe", isDirectory: true).standardizedFileURL
    }

    func toggleActionItem(meetingID: UUID, itemID: UUID) {
        guard let i = index(of: meetingID), var notes = meetings[i].notes,
              let k = notes.actionItems.firstIndex(where: { $0.id == itemID }) else { return }
        notes.actionItems[k].done.toggle()
        meetings[i].notes = notes
        save()
    }

    // MARK: - Search

    /// Meetings whose title, transcript, notes or speaker names contain `query`,
    /// each with a short snippet around the first hit.
    /// 0.9: every word in titles, notes, transcripts and people, ranked (MeetingSearch.swift).
    func search(_ query: String) -> [(id: UUID, snippet: String)] {
        searchHits(query).map { (id: $0.id, snippet: $0.snippet) }
    }

    func searchHits(_ query: String) -> [MeetingSearch.Hit] {
        // 0.9.2: Background speakers' lines are not searched.
        let onlyNamed = BackgroundSpeakers.onlyNamed
        return MeetingSearch.search(query, meetings: meetings.map { $0.foreground(onlyNamed: onlyNamed) },
                             name: { self.displayName($0, key: $1) },
                             people: { m in m.clusters.compactMap { self.person($0.personID)?.name } })
    }

    // MARK: - Dictation history

    func addDictation(_ entry: DictationEntry) {
        dictations.insert(entry, at: 0)
        if dictations.count > 200 { dictations.removeLast(dictations.count - 200) }
        save()
        recordInLedger(entry)
        if folderIsDefault { GitHubSync.shared.add(dictation: entry) }
    }

    func clearDictations() {
        dictations.removeAll()
        save()
    }

    /// "There were really 5 people": re-group the voices without re-transcribing.
    func resplitSpeakers(_ id: UUID, count: Int?) async {
        guard meetings.first(where: { $0.id == id })?.assignedMicTracks == nil else { return }
        guard engineReady, await prepareMeetingModels(), let i = index(of: id) else { return }
        meetings[i].speakerCount = count
        guard let words = meetings[i].words else { await process(id); return }
        meetings[i].status = .processing
        progressText[id] = "Re-grouping speakers…"
        await acquireProcessing(id)
        defer { releaseProcessing() }
        progressText[id] = "Re-grouping speakers…"
        do {
            guard let i = index(of: id) else { return }
            let url = audioURL(for: meetings[i])
            let samples = try await Self.loadSamplesInBackground(url)
            let setting = DiarizerSetting(speakers: count)
            // 0.8: a meeting with a call track keeps room and call voices apart here too.
            let callURL = CallSplit.sidecarURL(for: url)
            var call: [Float]? = nil
            if FileManager.default.fileExists(atPath: callURL.path) { call = try? await Self.loadSamplesInBackground(callURL) }
            let d: SpeechEngine.Diarized
            if let call, CallSplit.hasSpeech(call) {
                d = try await SpeechEngine.shared.diarizeRoomAndCall(samples: samples, call: call, setting: setting)
            } else {
                d = try await SpeechEngine.shared.diarize(samples: samples, setting: setting)
            }
            let segments = await SpeechEngine.shared.wordsFirstSegments(d.segments, words: words, clusters: d.clusters,
                                                                        samples: samples, enabled: WordsFirst.enabled(for: samples))
            guard let j = index(of: id) else { return }
            unlearnMeeting(id)   // old clusters are gone, so forget what they taught
            meetings[j].clusters = d.clusters
            meetings[j].utterances = SpeechEngine.utterances(words: words, segments: segments)
            meetings[j].status = .done
            applyLibrary(to: id)
            applyBackgroundRules(to: id, samples: samples)
        } catch {
            if let j = index(of: id) {
                meetings[j].status = .failed
                meetings[j].errorMessage = error.localizedDescription
            }
        }
        progressText[id] = nil
        save()
    }

    /// Remove every voice sample that came from this meeting.
    private func unlearnMeeting(_ id: UUID) {
        for p in people.indices { people[p].samples.removeAll { $0.meetingID == id } }
    }

    /// Put names on speakers that aren't confirmed yet, using the voice library.
    func applyLibrary(to id: UUID) {
        guard let i = index(of: id) else { return }
        let open = meetings[i].clusters.filter { !$0.confirmed }
        // People already confirmed in this meeting can't be matched again.
        let taken = Set(meetings[i].clusters.filter(\.confirmed).compactMap(\.personID))
        let matches = VoiceMatcher.match(clusters: open, people: people.filter { !taken.contains($0.id) })
        for c in open {
            guard let k = meetings[i].clusters.firstIndex(where: { $0.key == c.key }) else { continue }
            let m = matches[c.key]
            meetings[i].clusters[k].personID = (m?.isConfident == true) ? m?.personID : nil
            meetings[i].clusters[k].suggestedPersonID = (m?.isConfident == false) ? m?.personID : nil
            meetings[i].clusters[k].matchScore = m?.score
        }
        // 0.7.2: a split-off piece of someone who already has a speaker here is folded in.
        autoMergeSplitSpeakers(meetingIndex: i)
    }

    // MARK: - Naming speakers (this is where the library learns)

    /// "S2 is Sam" -> label it AND add S2's voice samples to Sam.
    func assign(meetingID: UUID, clusterKey: String, to personID: UUID) {
        guard let i = index(of: meetingID),
              let k = meetings[i].clusters.firstIndex(where: { $0.key == clusterKey }),
              let p = people.firstIndex(where: { $0.id == personID }) else { return }

        // If this cluster was taught to someone else before, undo that.
        if let old = meetings[i].clusters[k].personID, meetings[i].clusters[k].confirmed,
           let o = people.firstIndex(where: { $0.id == old }) {
            VoiceMatcher.unlearn(person: &people[o], meetingID: meetingID, clusterKey: clusterKey)
        }
        meetings[i].clusters[k].personID = personID
        meetings[i].clusters[k].suggestedPersonID = nil
        meetings[i].clusters[k].confirmed = true
        // 0.7.2: one person = ONE speaker per meeting. If they already had a speaker here (the
        // diarizer split their voice), the two become one: lines, talk time and voice samples.
        let owned = meetings[i].clusters.filter { $0.personID == personID }.map(\.key)
        for key in owned { VoiceMatcher.unlearn(person: &people[p], meetingID: meetingID, clusterKey: key) }
        let keep = mergeSpeakers(ofPerson: personID, meetingIndex: i) ?? clusterKey
        if let kk = meetings[i].clusters.firstIndex(where: { $0.key == keep }) {
            meetings[i].clusters[kk].confirmed = true
            meetings[i].clusters[kk].suggestedPersonID = nil
            // The person's voiceprint learns from ALL of it (the re-assigned piece included).
            VoiceMatcher.learn(person: &people[p], from: meetings[i].clusters[kk], meetingID: meetingID)
        }

        applyLibrary(to: meetingID)   // the new samples may help name the others
        save()
        syncMeeting(meetingID)        // names changed: update the notes file
    }

    func createPerson(named name: String, meetingID: UUID, clusterKey: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let existing = people.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            assign(meetingID: meetingID, clusterKey: clusterKey, to: existing.id)
            return
        }
        let person = Person(name: trimmed, colorIndex: people.count)
        people.append(person)
        assign(meetingID: meetingID, clusterKey: clusterKey, to: person.id)
    }

    /// Mark a speaker as "not this person / unknown".
    func clearSpeaker(meetingID: UUID, clusterKey: String) {
        guard let i = index(of: meetingID),
              let k = meetings[i].clusters.firstIndex(where: { $0.key == clusterKey }) else { return }
        if let old = meetings[i].clusters[k].personID, let o = people.firstIndex(where: { $0.id == old }) {
            VoiceMatcher.unlearn(person: &people[o], meetingID: meetingID, clusterKey: clusterKey)
        }
        meetings[i].clusters[k].personID = nil
        meetings[i].clusters[k].suggestedPersonID = nil
        meetings[i].clusters[k].confirmed = false
        save()
    }

    func deleteMeeting(_ id: UUID) {
        guard let i = index(of: id) else { return }
        // Voices learned from this meeting stay in the library on purpose.
        for track in meetings[i].assignedMicTracks ?? [] {
            if let url = inputURL(track.fileName) { try? FileManager.default.removeItem(at: url) }
        }
        // Only a file inside Audio/: an empty or odd name in a damaged meetings.json must never
        // point the delete at the Audio folder itself (every recording) or outside it.
        if let audio = inputURL(meetings[i].audioFileName) {
            try? FileManager.default.removeItem(at: audio)
            try? FileManager.default.removeItem(at: CallSplit.sidecarURL(for: audio))
        }
        meetings.remove(at: i)
        save()
    }

    // MARK: - People

    func person(_ id: UUID?) -> Person? { people.first { $0.id == id } }

    func rename(personID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let p = people.firstIndex(where: { $0.id == personID }) else { return }
        // 0.7.2: renaming someone to the name of a person who already exists merges the two.
        if let other = people.first(where: { $0.id != personID && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            mergePeople(personID, into: other.id)
            save()
            return
        }
        people[p].name = trimmed
        save()
    }

    func deletePerson(_ id: UUID) {
        people.removeAll { $0.id == id }
        for i in meetings.indices {
            for k in meetings[i].clusters.indices where meetings[i].clusters[k].personID == id
                || meetings[i].clusters[k].suggestedPersonID == id {
                meetings[i].clusters[k].personID = nil
                meetings[i].clusters[k].suggestedPersonID = nil
                meetings[i].clusters[k].confirmed = false
            }
        }
        save()
    }

    /// Display name for a speaker in a meeting.
    func displayName(_ meeting: Meeting, key: String) -> String {
        if let c = meeting.clusters.first(where: { $0.key == key }), let p = person(c.personID) {
            return p.name
        }
        return meeting.microphoneSpeakerNames?[key] ?? Store.fallbackName(key: key)
    }

    /// 0.9: name for a speaker nobody named yet. "S2" → "Speaker 2"; a call voice ("call:S4") →
    /// "Call speaker 4" (it showed the raw key, "Speaker call:4", and could read like room S4).
    nonisolated static func fallbackName(key: String) -> String {
        let isCall = CallSplit.isCallKey(key)
        let bare = isCall ? String(key.dropFirst(CallSplit.keyPrefix.count)) : key
        let n = bare.hasPrefix("S") ? String(bare.dropFirst()) : bare
        return isCall ? "Call speaker \(n)" : "Speaker \(n)"
    }
}

/// 0.8.4: numbers each save so a queued older save can skip itself when a newer one is waiting.
final class SaveSerial: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; latest += 1; return latest }
    func isLatest(_ n: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return n == latest }
}

/// Decodes one entry of a saved list, or nil if that entry is damaged, so the rest still load.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}
