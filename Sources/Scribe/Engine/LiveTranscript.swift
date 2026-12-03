// LiveTranscript.swift
// 0.9.0.1: a rough transcript on the Meetings live page WHILE a meeting records.
//
// The real transcript, who said what and the notes still come from the whole recording after you
// stop (SpeechEngine.process, unchanged). This file only adds a preview:
//   • The recorder's tap threads copy 16 kHz mono audio into LiveAudioBuffer (mic + Mac sound,
//     summed; lock-protected; at most 60 s waits, older audio is dropped).
//   • A low-priority loop takes ~9 s of new audio plus 1 s of the previous chunk (overlap), runs
//     the MEETING copy of Parakeet on it and appends the text (overlapping words removed).
//   • Dictation always wins: while dictation listens or transcribes, no live chunk starts; the
//     audio keeps waiting (capped) and is caught up after.
//   • Nothing here touches the main thread except publishing the text.
//   • The shown text is capped (40 000 characters, oldest trimmed); the final transcript is complete.
// Settings › Meetings › "Show live transcript" (default on).

import Foundation
import Combine

/// Audio handed from the recorder's audio threads to the live loop. All access under one lock.
final class LiveAudioBuffer: @unchecked Sendable {
    static let rate = 16_000
    /// At most 60 s of audio waits here (3.75 MB); older audio is dropped (counted).
    static let capSamples = rate * 60

    private let lock = NSLock()
    private var mic: [Float] = []
    private var system: [Float] = []
    private var on = false
    private var droppedSamples = 0
    private var fedSamples = 0

    func setEnabled(_ enabled: Bool) {
        lock.lock(); on = enabled
        if !enabled { mic = []; system = [] }
        lock.unlock()
    }
    var isEnabled: Bool { lock.lock(); defer { lock.unlock() }; return on }

    func reset() {
        lock.lock(); mic = []; system = []; droppedSamples = 0; fedSamples = 0; lock.unlock()
    }

    func appendMic(_ p: UnsafePointer<Float>, count: Int) { append(p, count: count, system: false) }
    func appendSystem(_ p: UnsafePointer<Float>, count: Int) { append(p, count: count, system: true) }
    func appendMic(_ a: [Float]) { a.withUnsafeBufferPointer { if let b = $0.baseAddress { append(b, count: a.count, system: false) } } }

    private func append(_ p: UnsafePointer<Float>, count: Int, system isSystem: Bool) {
        guard count > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard on else { return }
        if isSystem {
            system.append(contentsOf: UnsafeBufferPointer(start: p, count: count))
            if system.count > Self.capSamples { system.removeFirst(system.count - Self.capSamples) }
        } else {
            fedSamples += count
            mic.append(contentsOf: UnsafeBufferPointer(start: p, count: count))
            if mic.count > Self.capSamples {
                let drop = mic.count - Self.capSamples
                mic.removeFirst(drop); droppedSamples += drop
            }
        }
    }

    /// Samples waiting (the longer of the two sources).
    var pending: Int { lock.lock(); defer { lock.unlock() }; return max(mic.count, system.count) }
    var dropped: Int { lock.lock(); defer { lock.unlock() }; return droppedSamples }
    var fed: Int { lock.lock(); defer { lock.unlock() }; return fedSamples }
    /// Audio held right now, in bytes (for the memory cap check).
    var heldBytes: Int { lock.lock(); defer { lock.unlock() }; return (mic.capacity + system.capacity) * MemoryLayout<Float>.size }

    /// Up to `max` samples, mic + Mac sound summed (rough alignment is fine for a preview).
    func take(max n: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let count = min(n, Swift.max(mic.count, system.count))
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        let m = min(count, mic.count), s = min(count, system.count)
        for i in 0..<m { out[i] = mic[i] }
        for i in 0..<s { out[i] = Swift.max(-1, Swift.min(1, out[i] + system[i])) }
        mic.removeFirst(m); system.removeFirst(s)
        return out
    }
}

@MainActor
final class LiveTranscript: ObservableObject {
    static let settingKey = "meetingLiveTranscript"
    /// Settings › Meetings › "Show live transcript" (default on).
    static var enabled: Bool { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }

    enum Status: Equatable { case off, waiting, listening, pausedForDictation, modelLoading }

    @Published private(set) var text = ""
    @Published private(set) var status: Status = .off
    /// The start of the shown text was cut (cap); the final transcript has everything.
    @Published private(set) var trimmed = false

    let buffer = LiveAudioBuffer()
    /// True while dictation listens or transcribes (set by AppModel; the self-test sets its own).
    var dictationBusy: @MainActor () -> Bool = { false }

    // Tunables (seconds of 16 kHz audio).
    static let chunkSamples = LiveAudioBuffer.rate * 9        // new audio per chunk
    static let overlapSamples = LiveAudioBuffer.rate * 1      // repeated from the previous chunk
    static let maxChars = 40_000
    static let silenceRMS: Float = 0.002

    private var loop: Task<Void, Never>?
    /// Measured per chunk (self-test reads these; nothing in the UI shows them).
    private(set) var stats = Stats()
    struct Stats {
        var chunks = 0
        var skippedForDictation = 0
        var silentChunks = 0
        var latenciesMs: [Double] = []
        /// System uptime when each chunk's model call started / ended.
        var chunkSpans: [(Double, Double)] = []
        /// System uptime when text first appeared.
        var firstTextAt: Double?
        var peakHeldBytes = 0
    }

    func start() {
        cancel()
        guard Self.enabled else { status = .off; return }
        text = ""; trimmed = false; stats = Stats()
        buffer.reset()
        buffer.setEnabled(true)
        status = .waiting
        let buffer = self.buffer
        loop = Task.detached(priority: .utility) { [weak self] in
            await self?.run(buffer: buffer)
        }
        AppLog.log("live transcript: on (chunk \(Self.chunkSamples / LiveAudioBuffer.rate) s + \(Self.overlapSamples / LiveAudioBuffer.rate) s overlap)")
    }

    /// Stop taking audio now (the recording stopped). The loop ends after any chunk in flight.
    func cancel() {
        buffer.setEnabled(false)
        loop?.cancel()
    }

    /// Wait for a chunk still on the model, so the final pass never shares the meeting model with it.
    func finish() async {
        cancel()
        if let loop { await loop.value }
        loop = nil
        if stats.chunks > 0 || stats.skippedForDictation > 0 {
            AppLog.log("live transcript: off (\(stats.chunks) chunks, \(stats.skippedForDictation) waits for dictation, \(buffer.dropped / LiveAudioBuffer.rate) s dropped)")
        }
        status = .off
    }

    /// The final notes replace the live text: clear it.
    func clear() { text = ""; trimmed = false }

    // MARK: Loop (off the main thread)

    nonisolated private func run(buffer: LiveAudioBuffer) async {
        var tail: [Float] = []
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { break }
            let held = buffer.heldBytes
            await MainActor.run { if held > self.stats.peakHeldBytes { self.stats.peakHeldBytes = held } }
            // Dictation wins: while it runs no chunk starts (checked every tick, so the page shows
            // "Paused for dictation" at once); the audio keeps waiting in the capped buffer.
            if await MainActor.run(body: { self.dictationBusy() }) {
                await MainActor.run { self.stats.skippedForDictation += 1; self.status = .pausedForDictation }
                continue
            }
            if await MainActor.run(body: { self.status == .pausedForDictation }) {
                await MainActor.run { self.status = .listening }
            }
            guard buffer.pending >= Self.chunkSamples else { continue }
            let fresh = buffer.take(max: Self.chunkSamples)
            let audio = tail + fresh
            tail = Array(fresh.suffix(Self.overlapSamples))
            if Self.rms(fresh) < Self.silenceRMS {
                await MainActor.run { self.stats.silentChunks += 1; self.status = .listening }
                continue
            }
            let t0 = ProcessInfo.processInfo.systemUptime
            let words: String
            do { words = try await SpeechEngine.shared.liveMeetingChunk(audio) }
            catch {
                // Meeting model not loaded yet: keep this audio's text out (the final pass has it).
                await MainActor.run { self.status = .modelLoading }
                continue
            }
            let t1 = ProcessInfo.processInfo.systemUptime
            await MainActor.run { self.append(words, started: t0, ended: t1) }
        }
    }

    private func append(_ chunk: String, started: Double, ended: Double) {
        stats.chunks += 1
        stats.latenciesMs.append((ended - started) * 1000)
        stats.chunkSpans.append((started, ended))
        status = .listening
        let added = Self.dropOverlap(previous: text, next: chunk)
        guard !added.isEmpty else { return }
        text = text.isEmpty ? added : text + " " + added
        if stats.firstTextAt == nil { stats.firstTextAt = ended }
        if text.count > Self.maxChars {
            var cut = text.suffix(Self.maxChars)
            if let sp = cut.firstIndex(of: " ") { cut = cut[cut.index(after: sp)...] }
            text = String(cut); trimmed = true
        }
    }

    // MARK: Helpers (pure, tested by the self-test)

    nonisolated static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var s: Float = 0
        for v in x { s += v * v }
        return (s / Float(x.count)).squareRoot()
    }

    nonisolated static func norm(_ w: Substring) -> String {
        w.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
    }

    /// `next` without the words it repeats from the end of `previous` (the 1 s overlap). Looks for
    /// the longest run of 2–8 words at the end of `previous` that `next` starts with, allowing up to
    /// 2 cut-off words before it.
    nonisolated static func dropOverlap(previous: String, next: String) -> String {
        let nextWords = next.split(separator: " ")
        guard !previous.isEmpty, !nextWords.isEmpty else { return next.trimmingCharacters(in: .whitespaces) }
        let prev = previous.split(separator: " ").suffix(12).map(norm)
        let nw = nextWords.map(norm)
        for k in stride(from: min(8, prev.count, nw.count), through: 2, by: -1) {
            let end = Array(prev.suffix(k))
            for off in 0...2 where off + k <= nw.count {
                if Array(nw[off..<(off + k)]) == end {
                    return nextWords.dropFirst(off + k).joined(separator: " ")
                }
            }
        }
        return nextWords.joined(separator: " ")
    }
}
