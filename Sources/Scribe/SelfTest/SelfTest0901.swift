// SelfTest0901.swift
// 0.9.0.1 targeted checks: the live meeting transcript (LiveTranscript.swift).
//   live_logic      – overlap removal, the 60 s audio cap, mic + Mac sound mixing, setting off.
//   live_meeting    – a synthetic two-voice meeting (macOS `say`, invented lines) fed in real time
//                     through the live path: first live text within 15 s of audio, chunk latency,
//                     dictation wins (no chunk starts while a simulated dictation runs), CPU,
//                     peak memory and main-thread gaps with the live transcript on vs off.
//   final_unchanged – the final meeting pass (SpeechEngine.process, the same code as 0.9.0) on that
//                     meeting before and after the live run: identical words and WER.
// Every number is measured on the CI runner (a virtual Mac without the Neural Engine).

import Foundation
import QuartzCore

enum SelfTest0901 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = ["measured_on": "runner"]
        var fail: [String] = []
        let l = logicChecks(); out["live_logic"] = l.0; fail += l.1
        let off = await MainActor.run { settingOffCheck() }; out["live_setting_off"] = off.0; fail += off.1
        do {
            let m = try await meetingCheck(); out["live_meeting"] = m.0; fail += m.1
        } catch {
            fail.append("Live meeting: \(error.localizedDescription)")
        }
        for f in fail { log("0.9.0.1 FAIL: \(f)") }
        log(fail.isEmpty ? "0.9.0.1 live transcript checks: ALL PASS" : "0.9.0.1 live transcript checks: \(fail.count) failed")
        return (out, fail)
    }

    // MARK: Logic

    static func logicChecks() -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        let cases: [(String, String, String)] = [
            ("we should ship the poster on friday", "on friday and then the banner", "and then the banner"),
            ("the budget is twelve hundred", "ve hundred dollars for print", "ve hundred dollars for print"),
            ("let's move the review", "move the review to monday", "to monday"),
            ("", "hello there", "hello there"),
            ("okay sounds good", "Sounds good. Next item", "Next item"),
        ]
        var ok = 0
        for (prev, next, want) in cases {
            let got = LiveTranscript.dropOverlap(previous: prev, next: next)
            if got == want { ok += 1 } else { f.append("Overlap: \"\(next)\" after \"\(prev)\" gave \"\(got)\", wanted \"\(want)\"") }
        }
        r["overlap_cases_ok"] = "\(ok)/\(cases.count)"
        // Cap: 70 s in, 60 s kept, 10 s counted as dropped.
        let b = LiveAudioBuffer(); b.setEnabled(true)
        let sec = [Float](repeating: 0.01, count: LiveAudioBuffer.rate)
        for _ in 0..<70 { b.appendMic(sec) }
        r["cap_pending_s"] = b.pending / LiveAudioBuffer.rate
        r["cap_dropped_s"] = b.dropped / LiveAudioBuffer.rate
        if b.pending != LiveAudioBuffer.capSamples { f.append("Cap: \(b.pending) samples held, cap is \(LiveAudioBuffer.capSamples)") }
        if b.dropped != 10 * LiveAudioBuffer.rate { f.append("Cap: dropped \(b.dropped) samples, wanted 10 s") }
        // Mix: mic 0.25 + system 0.5 = 0.75; disabled buffer keeps nothing.
        let m = LiveAudioBuffer(); m.setEnabled(true)
        m.appendMic([Float](repeating: 0.25, count: 100))
        [Float](repeating: 0.5, count: 50).withUnsafeBufferPointer { m.appendSystem($0.baseAddress!, count: 50) }
        let mixed = m.take(max: 100)
        if mixed.count != 100 || abs(mixed[0] - 0.75) > 1e-6 || abs(mixed[99] - 0.25) > 1e-6 { f.append("Mix: mic + Mac sound summed wrong") }
        m.setEnabled(false); m.appendMic(sec)
        if m.pending != 0 { f.append("Disabled buffer kept audio") }
        return (r, f)
    }

    @MainActor static func settingOffCheck() -> ([String: Any], [String]) {
        var f: [String] = []
        let d = UserDefaults.standard
        let before = d.object(forKey: LiveTranscript.settingKey)
        d.set(false, forKey: LiveTranscript.settingKey)
        let lt = LiveTranscript()
        lt.start()
        lt.buffer.appendMic([Float](repeating: 0.1, count: 16_000))
        let st = lt.status, held = lt.buffer.pending
        lt.cancel()
        if let before { d.set(before, forKey: LiveTranscript.settingKey) } else { d.removeObject(forKey: LiveTranscript.settingKey) }
        let defaultOn = (UserDefaults.standard.object(forKey: LiveTranscript.settingKey) as? Bool ?? true)
        if st != .off || held != 0 { f.append("Setting off: live transcript still took audio") }
        if !defaultOn { f.append("Setting: default is not on") }
        return (["status_when_off": "\(st)", "held_when_off": held, "default_on": defaultOn], f)
    }

    // MARK: Synthetic meeting

    /// Invented lines for two invented people (no real names).
    static let lines: [String] = [
        "Good morning everyone. Let's go over the plan for the science fair booth this week.",
        "Sure. I finished the poster draft last night, and the printer said it will be ready on Thursday.",
        "Great. Can you also bring the extension cord and the small table from the storage room?",
        "Yes, I can do that. Should we test the demo on the laptop before we set it up?",
        "Definitely. Let's run it twice on Wednesday afternoon, once with the sound on and once without.",
        "Okay. I will write a short checklist so nobody forgets the batteries or the name cards.",
        "Perfect. The last thing is the budget. We have forty dollars left for snacks and tape.",
        "That should be plenty. I will send the receipt to the group when I buy everything.",
    ]

    static func synthMeeting(dir: URL) throws -> (samples: [Float], reference: String, voices: [String]) {
        var voices = VoiceBench.voices(max: 2)
        guard !voices.isEmpty else { throw NSError(domain: "SelfTest0901", code: 1, userInfo: [NSLocalizedDescriptionKey: "no English say voice on this runner"]) }
        if voices.count == 1 { voices.append(voices[0]) }
        var samples = [Float](repeating: 0, count: 8_000)
        for (i, line) in lines.enumerated() {
            let url = dir.appendingPathComponent("live0901_\(i).wav")
            guard VoiceBench.synth(line, voice: voices[i % 2], to: url) else {
                throw NSError(domain: "SelfTest0901", code: 2, userInfo: [NSLocalizedDescriptionKey: "say failed"])
            }
            samples += try SpeechEngine.loadSamples(url)
            samples += [Float](repeating: 0, count: 9_600)        // 0.6 s between turns
        }
        return (samples, lines.joined(separator: " "), voices)
    }

    static func finalPass(_ samples: [Float]) async throws -> String {
        let o = try await SpeechEngine.shared.process(samples: samples)
        return o.words.map(\.text).joined(separator: " ")
    }

    struct FeedResult {
        var seconds: Double
        var cpuMs: Double
        var peakMB: Double
        var maxMainGapMs: Double
        var feedStart: Double
        var busySpan: (Double, Double)?
    }

    /// Feed `samples` in 100 ms blocks at real-time pace (like the mic tap), off the main thread.
    static func feed(_ samples: [Float], into live: LiveTranscript?, busyFlag: BusyFlag?) async -> FeedResult {
        let mem = await MainActor.run { () -> PerfProbe.MemSampler in let m = PerfProbe.MemSampler(); m.start(); return m }
        let beat = await MainActor.run { () -> PerfProbe.Beat in let b = PerfProbe.Beat(); b.start(); return b }
        let u0 = PerfProbe.usage()
        let start = ProcessInfo.processInfo.systemUptime
        let buffer = await MainActor.run { live?.buffer }
        let block = 1_600
        var i = 0
        var busySpan: (Double, Double)?
        let total = Double(samples.count) / 16_000
        // Simulated dictation from 16 s to 25 s of audio (covers the 18 s chunk boundary) (only when a flag is given).
        while i < samples.count {
            let n = min(block, samples.count - i)
            samples[i..<(i + n)].withUnsafeBufferPointer { buffer?.appendMic($0.baseAddress!, count: n) }
            i += n
            let audioT = Double(i) / 16_000
            if let busyFlag {
                if audioT >= 16, audioT < 25, !busyFlag.get() { busyFlag.set(true); busySpan = (ProcessInfo.processInfo.systemUptime, 0) }
                if audioT >= 25, busyFlag.get() { busyFlag.set(false); busySpan?.1 = ProcessInfo.processInfo.systemUptime }
            }
            let due = start + audioT
            let wait = due - ProcessInfo.processInfo.systemUptime
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        }
        busyFlag?.set(false)
        let u1 = PerfProbe.usage()
        let gaps = await MainActor.run { beat.stop() }
        let peak = await MainActor.run { mem.stop() }
        return FeedResult(seconds: total, cpuMs: u1.cpuMs - u0.cpuMs, peakMB: peak,
                          maxMainGapMs: (gaps.max() ?? 0).rounded(), feedStart: start, busySpan: busySpan)
    }

    final class BusyFlag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return v }
        func set(_ b: Bool) { lock.lock(); v = b; lock.unlock() }
    }

    static func meetingCheck() async throws -> ([String: Any], [String]) {
        var r: [String: Any] = [:], f: [String] = []
        func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        if !(await SpeechEngine.shared.isMeetingReady) {
            try await SpeechEngine.shared.prepareDictation(model: .current) { msg, _ in log(msg) }
            try await SpeechEngine.shared.prepareMeetings { msg, _ in log(msg) }
        }
        await SpeechEngine.shared.prewarmMeetings()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("selftest0901", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let meeting = try synthMeeting(dir: dir)
        let audioSeconds = Double(meeting.samples.count) / 16_000
        r["audio_seconds"] = r1(audioSeconds)
        r["voices"] = meeting.voices.count == 2 && meeting.voices[0] != meeting.voices[1] ? 2 : 1
        if meeting.voices[0] == meeting.voices[1] { f.append("Only one say voice on the runner (meeting is not two voices)") }
        log("0.9.0.1 live: synthetic meeting \(r1(audioSeconds)) s")

        // 1) Final pass BEFORE any live run (the 0.9.0 path, untouched).
        let finalBefore = try await finalPass(meeting.samples)
        let werBefore = SelfTest.wer(ref: meeting.reference, hyp: finalBefore)
        SelfTest.mark("0.9.0.1 final before done")

        // 2) Recording with the live transcript OFF (feed only).
        let offRun = await feed(meeting.samples, into: nil, busyFlag: nil)
        SelfTest.mark("0.9.0.1 live off feed done")

        // 3) Recording with the live transcript ON + a simulated dictation at 16–25 s.
        let defaults = UserDefaults.standard
        let before = defaults.object(forKey: LiveTranscript.settingKey)
        defaults.set(true, forKey: LiveTranscript.settingKey)
        let flag = BusyFlag()
        let live = await MainActor.run { () -> LiveTranscript in
            let lt = LiveTranscript()
            lt.dictationBusy = { flag.get() }
            lt.start()
            return lt
        }
        let liveBuffer = await MainActor.run { live.buffer }
        let onRun = await feed(meeting.samples, into: live, busyFlag: flag)
        // Let the last full chunk finish (the tail under 9 s is left to the final pass, as in the app).
        for _ in 0..<40 {
            let pending = liveBuffer.pending
            if pending < LiveTranscript.chunkSamples { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await live.finish()
        if let before { defaults.set(before, forKey: LiveTranscript.settingKey) } else { defaults.removeObject(forKey: LiveTranscript.settingKey) }
        let (text, stats) = await MainActor.run { (live.text, live.stats) }
        SelfTest.mark("0.9.0.1 live on feed done")

        // First live text: seconds of audio fed before it appeared.
        let firstAt = stats.firstTextAt.map { $0 - onRun.feedStart }
        if let firstAt { r["first_live_text_after_audio_s"] = r1(firstAt) }
        if let firstAt { if firstAt > 15 { f.append(String(format: "Live text appeared %.1f s into the audio (limit 15 s)", firstAt)) } }
        else { f.append("No live text appeared") }
        let lat = stats.latenciesMs.sorted()
        r["live_chunks"] = stats.chunks
        r["live_silent_chunks"] = stats.silentChunks
        if !lat.isEmpty {
            let d: [String: Any] = ["p50": lat[lat.count / 2].rounded(), "max": (lat.last ?? 0).rounded(), "n": lat.count]
            r["live_chunk_latency_ms"] = d
        }
        r["live_chunk_audio_s"] = Double(LiveTranscript.chunkSamples + LiveTranscript.overlapSamples) / 16_000
        // Live text quality (rough; the tail after the last full chunk is not in it).
        let liveCovered = min(audioSeconds, Double(stats.chunks + stats.silentChunks) * Double(LiveTranscript.chunkSamples) / 16_000)
        r["live_covered_audio_s"] = r1(liveCovered)
        r["live_text_words"] = SelfTest.normWords(text).count
        r["live_wer_percent_vs_whole_reference"] = r1(SelfTest.wer(ref: meeting.reference, hyp: text) * 100)

        // Dictation wins: no chunk STARTED inside the simulated dictation.
        if let span = onRun.busySpan {
            let startedInside = stats.chunkSpans.filter { $0.0 > span.0 + 0.05 && $0.0 < span.1 }.count
            r["dictation_window_s"] = r1(span.1 - span.0)
            r["chunks_started_during_dictation"] = startedInside
            r["live_waits_for_dictation"] = stats.skippedForDictation
            if startedInside > 0 { f.append("Dictation wins: \(startedInside) live chunk(s) started while dictation ran") }
            if stats.skippedForDictation == 0 { f.append("Dictation wins: the live loop never waited for the simulated dictation") }
            // The chunk due at ~18 s of audio must wait until the dictation ends.
            let deferred = stats.chunkSpans.contains { $0.0 >= span.1 && $0.0 < span.1 + 3 }
            r["chunk_deferred_until_dictation_ended"] = deferred
            if !deferred { f.append("Dictation wins: no live chunk ran right after the simulated dictation ended") }
        } else { f.append("Simulated dictation window was not set") }

        // Memory cap on the live audio.
        r["live_peak_held_audio_mb"] = r1(Double(stats.peakHeldBytes) / 1_048_576)
        if stats.peakHeldBytes > LiveAudioBuffer.capSamples * 2 * MemoryLayout<Float>.size * 2 {
            f.append("Live audio held \(stats.peakHeldBytes) bytes, over the cap")
        }

        // Recording cost, live on vs off (synthetic real-time feed, no microphone on the runner).
        r["recording_note"] = "synthetic real-time feed, no microphone on the runner; CPU = whole Scribe process during the feed"
        r["recording_off"] = ["cpu_percent_of_one_core": r1(offRun.cpuMs / (offRun.seconds * 1000) * 100),
                              "peak_footprint_mb": offRun.peakMB, "max_main_thread_gap_ms": offRun.maxMainGapMs]
        r["recording_on"] = ["cpu_percent_of_one_core": r1(onRun.cpuMs / (onRun.seconds * 1000) * 100),
                             "peak_footprint_mb": onRun.peakMB, "max_main_thread_gap_ms": onRun.maxMainGapMs]
        if onRun.maxMainGapMs > 250 { f.append("Main thread stalled \(onRun.maxMainGapMs) ms with the live transcript on") }

        // 4) Final pass AFTER the live run: identical to before.
        let finalAfter = try await finalPass(meeting.samples)
        let werAfter = SelfTest.wer(ref: meeting.reference, hyp: finalAfter)
        r["final_wer_percent_before_live"] = r1(werBefore * 100)
        r["final_wer_percent_after_live"] = r1(werAfter * 100)
        r["final_words_identical"] = finalBefore == finalAfter
        if finalBefore != finalAfter || abs(werBefore - werAfter) > 1e-9 {
            f.append(String(format: "Final transcript changed after the live run (WER %.2f%% vs %.2f%%)", werBefore * 100, werAfter * 100))
        }
        log("0.9.0.1 live: first text \(firstAt.map { String(format: "%.1f", $0) } ?? "-") s, \(stats.chunks) chunks, final WER \(r1(werBefore * 100))% / \(r1(werAfter * 100))%")
        try? FileManager.default.removeItem(at: dir)
        return (r, f)
    }
}
