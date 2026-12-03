// PerfProbe.swift
// 0.8.4 test hook (CI only): `Scribe --perf-probe <out.json> --meeting-wav <file.wav>`.
// Starts the NORMAL app (window, menu bar, hotkeys, warm-up), waits for the models, closes its
// windows so only the menu bar icon is left, and then measures from the app's own counters:
//   idle        – 60 s sitting in the menu bar: CPU time, wakeups per second, memory footprint
//   processing  – one meeting processed in a scratch library (never the real one) while a 10 ms
//                 main-thread heartbeat records how long the UI could have been frozen, and the
//                 speech engine (which dictation needs) is pinged every 100 ms to see how long a
//                 dictation would have waited to get in
//   save        – how long saving a library of 20 meetings blocks the main thread
// Writes one JSON file and quits. Nothing in a normal launch passes this flag.

import AppKit
import AVFoundation
import Darwin
import QuartzCore

@MainActor
enum PerfProbe {
    static var armed: Bool { CommandLine.arguments.contains("--perf-probe") }

    static func arg(after name: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    static func armIfRequested() {
        guard armed else { return }
        Task { @MainActor in await run() }
    }

    // MARK: Counters

    struct Usage {
        var cpuMs: Double
        var interruptWakeups: UInt64
        var idleWakeups: UInt64
        var footprintMB: Double
        /// 0.8.6: the most memory this process has used since it started (macOS's own counter).
        var lifetimePeakMB: Double = 0
        /// 0.8.6: macOS's "billed energy" for this process (what Activity Monitor's Energy tab adds up).
        var billedEnergyNJ: UInt64 = 0
    }

    nonisolated static func usage() -> Usage {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let cpu = Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1000
            + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1000
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard rc == 0 else { return Usage(cpuMs: cpu, interruptWakeups: 0, idleWakeups: 0, footprintMB: 0) }
        return Usage(cpuMs: cpu, interruptWakeups: info.ri_interrupt_wkups, idleWakeups: info.ri_pkg_idle_wkups,
                     footprintMB: Double(info.ri_phys_footprint) / 1_048_576,
                     lifetimePeakMB: Double(info.ri_lifetime_max_phys_footprint) / 1_048_576,
                     billedEnergyNJ: info.ri_billed_energy)
    }

    static func stats(_ xs: [Double]) -> [String: Any] {
        guard !xs.isEmpty else { return ["count": 0] }
        let s = xs.sorted()
        func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        return ["count": s.count, "max_ms": r(s.last!), "p99_ms": r(s[min(s.count - 1, Int(Double(s.count) * 0.99))]),
                "median_ms": r(s[s.count / 2]), "over_50ms": s.filter { $0 > 50 }.count,
                "over_100ms": s.filter { $0 > 100 }.count]
    }

    /// Main-thread heartbeat: a 10 ms timer; each gap beyond that is time the UI couldn't react.
    final class Beat {
        var last = CACurrentMediaTime()
        var gaps: [Double] = []
        var timer: Timer?
        func start() {
            last = CACurrentMediaTime()
            let t = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
                guard let self else { return }
                let n = CACurrentMediaTime()
                self.gaps.append((n - self.last) * 1000)
                self.last = n
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        func stop() -> [Double] { timer?.invalidate(); timer = nil; return gaps }
    }

    /// 0.8.6: memory sampled every 100 ms (the real peak while something runs; the old
    /// "peak_footprint_mb" was the footprint at the END of processing, not the peak).
    final class MemSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var maxMB = 0.0
        private var series: [(Double, Double)] = []
        private var task: Task<Void, Never>?
        func start() {
            task = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    let mb = PerfProbe.usage().footprintMB
                    let t = ProcessInfo.processInfo.systemUptime
                    self?.lock.lock(); if mb > self?.maxMB ?? 0 { self?.maxMB = mb }; self?.series.append((t, mb)); self?.lock.unlock()
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
        func stop() -> Double {
            task?.cancel(); task = nil
            lock.lock(); defer { lock.unlock() }
            return (maxMB * 10).rounded() / 10
        }
        /// Peak per meeting phase (PhaseClock marks: speakers, transcript, words-first, then the rest).
        func phasePeaks(_ marks: [(String, Double)], start: Double) -> [String: Double] {
            lock.lock(); let xs = series; lock.unlock()
            var out: [String: Double] = [:]
            var from = start
            for (name, end) in marks + [("notes+save", Double.infinity)] {
                let peak = xs.filter { $0.0 >= from && $0.0 < end }.map(\.1).max() ?? 0
                out[name] = (peak * 10).rounded() / 10
                from = end
            }
            return out
        }
    }

    /// One dictation through the app's own pipeline (Dictation.run: voice detector, Parakeet,
    /// vocabulary helper, text rules), with where the time went.
    static func dictationDetail(_ samples: [Float]) async -> [String: Any] {
        func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        let t = CACurrentMediaTime()
        guard let res = try? await Dictation.run(samples: samples, useAI: false, removeFillers: true) else {
            return ["error": "dictation failed"]
        }
        let total = (CACurrentMediaTime() - t) * 1000
        return ["clip_s": r(Double(samples.count) / 16_000), "total_ms": r(total),
                "vad_ms": r(res.transcript.vadSeconds * 1000), "asr_ms": r(res.transcript.asrSeconds * 1000),
                "vocab_ms": r(res.transcript.boostSeconds * 1000), "text_ms": r(res.cleanupSeconds * 1000),
                "words": res.text.split(separator: " ").count]
    }

    static func dictationClip() async -> [Float] {
        guard let url = Bundle.main.url(forResource: "dictation_sample", withExtension: "wav") else { return [] }
        return await Task.detached { (try? SpeechEngine.loadSamples(url)) ?? [] }.value
    }

    static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

    // MARK: Run

    static func run() async {
        let outPath = arg(after: "--perf-probe") ?? "/tmp/scribe-perf.json"
        var out: [String: Any] = ["machine": "GitHub Actions macOS runner (virtual Mac, 3 cores, no Neural Engine)",
                                  "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"]
        let started = Date()
        // 1. Wait for the normal startup (dictation models, then meeting models + warm-up).
        let app = AppModel.shared
        for _ in 0..<480 where !app.store.engineReady { await sleep(0.5) }
        out["launch_to_dictation_ready_s"] = (Date().timeIntervalSince(started) * 10).rounded() / 10
        // 0.8.6: the first dictations right after launch (what you feel on your first press).
        let clip = await dictationClip()
        if !clip.isEmpty {
            let onset = clip.firstIndex { abs($0) > 0.02 }.map { max(0, $0 - 1600) } ?? 0
            let clip3 = Array(clip[onset..<min(clip.count, onset + 48_000)])
            var firsts: [[String: Any]] = []
            firsts.append(await dictationDetail(clip3))
            firsts.append(await dictationDetail(clip))
            firsts.append(await dictationDetail(clip3))
            firsts.append(await dictationDetail(clip))
            out["first_dictations_after_launch"] = firsts       // 3 s, 16 s, 3 s, 16 s
        }
        _ = await app.store.prepareMeetingModels()
        await sleep(20)                                     // let the background warm-ups finish
        // 2. Menu bar only: close every normal window.
        for w in NSApp.windows where w.isVisible && w.canBecomeMain { w.close() }
        await sleep(10)
        // 3. Idle.
        let idleSeconds = Double(arg(after: "--idle-seconds") ?? "") ?? 60
        let u0 = usage(), t0 = CACurrentMediaTime()
        await sleep(idleSeconds)
        let u1 = usage(), dt = CACurrentMediaTime() - t0
        func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        let idle: [String: Any] = [
            "seconds": r2(dt),
            "cpu_ms_per_minute": r2((u1.cpuMs - u0.cpuMs) / dt * 60),
            "cpu_percent": r2((u1.cpuMs - u0.cpuMs) / (dt * 1000) * 100),
            "interrupt_wakeups_per_s": r2(Double(u1.interruptWakeups - u0.interruptWakeups) / dt),
            "idle_wakeups_per_s": r2(Double(u1.idleWakeups - u0.idleWakeups) / dt),
            "footprint_mb": r2(u1.footprintMB),
            "windows_open": NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }.count,
            "library_meetings": app.store.meetings.count,
            "library_meetings_waiting": app.store.meetings.filter { $0.status == .recorded || $0.status == .processing }.count,
        ]
        out["idle_menu_bar"] = idle
        // 0.8.6: the first dictation after sitting idle a minute, then once more.
        if !clip.isEmpty {
            out["dictation_after_idle"] = [await dictationDetail(clip), await dictationDetail(clip)]
            // 0.8.6: idle again, then a PRESS (what the hotkey does: live detector start, which
            // re-warms Parakeet after a quiet spell), 2 s of "talking", release → dictation.
            await sleep(idleSeconds)
            let rewarmsBefore = await SpeechEngine.shared.rewarmsStarted
            await SpeechEngine.shared.liveVadStart(session: UUID(), earlyParts: true, rewarm: true)
            await sleep(2)
            var d = await dictationDetail(clip)
            d["rewarm_started"] = await SpeechEngine.shared.rewarmsStarted > rewarmsBefore
            out["dictation_after_idle_with_press"] = [d, await dictationDetail(clip)]
        }
        // 4. Processing one meeting in a scratch library.
        if let wav = arg(after: "--meeting-wav") {
            out["processing"] = await processing(wav: URL(fileURLWithPath: wav))
            // 0.8.6: a long meeting (the same 300 s played 4 times = 20 min) for memory and battery.
            let copies = Int(arg(after: "--long-copies") ?? "") ?? 4
            if copies > 0 { out["long_meeting"] = await longMeeting(wav: URL(fileURLWithPath: wav), copies: copies) }
        }
        if let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .prettyPrinted]) {
            try? d.write(to: URL(fileURLWithPath: outPath))
            print("PERF_JSON:" + (String(data: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), encoding: .utf8) ?? ""))
        }
        exit(0)
    }

    static func processing(wav: URL) async -> [String: Any] {
        var r: [String: Any] = [:]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-perf-\(UUID().uuidString.prefix(6))")
        let s = Store(folder: dir)
        s.engineReady = await SpeechEngine.shared.isDictationReady   // the app already loaded the models
        guard s.engineReady, await s.prepareMeetingModels() else { r["skipped"] = "engine not ready"; return r }
        let name = "meeting_perf.wav"
        try? FileManager.default.copyItem(at: wav, to: s.audioFolder.appendingPathComponent(name))
        let m = s.addMeeting(audioURL: s.audioFolder.appendingPathComponent(name), duration: 0, title: "Perf probe")
        // Dictation (the bundled 16 s clip, straight through the dictation engine) with nothing
        // else going on, then twice while the meeting processes.
        var clip: [Float] = []
        if let url = Bundle.main.url(forResource: "dictation_sample", withExtension: "wav") {
            clip = await Task.detached { (try? SpeechEngine.loadSamples(url)) ?? [] }.value
        }
        let sample = clip
        @Sendable func dictationMs() async -> Double? {
            guard !sample.isEmpty else { return nil }
            let t = CACurrentMediaTime()
            guard (try? await SpeechEngine.shared.dictate(samples: sample)) != nil else { return nil }
            return ((CACurrentMediaTime() - t) * 10000).rounded() / 10
        }
        var idleDictation: [Double] = []
        for _ in 0..<2 { if let v = await dictationMs() { idleDictation.append(v) } }
        r["dictation_16s_clip_ms_idle"] = idleDictation
        let during = Task.detached { () -> [Double] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var xs: [Double] = []
            for _ in 0..<2 { if let v = await dictationMs() { xs.append(v) } }
            return xs
        }
        let beat = Beat()
        let hops = Task.detached(priority: .userInitiated) { () -> [Double] in
            var xs: [Double] = []
            while !Task.isCancelled {
                let t = CACurrentMediaTime()
                _ = await SpeechEngine.shared.isDictationReady
                xs.append((CACurrentMediaTime() - t) * 1000)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return xs
        }
        let u0 = usage()
        let mem = MemSampler()
        _ = PhaseClock.take()
        let up0 = ProcessInfo.processInfo.systemUptime
        mem.start()
        beat.start()
        let t0 = CACurrentMediaTime()
        await s.process(m.id)
        let wall = CACurrentMediaTime() - t0
        r["peak_sampled_mb"] = mem.stop()
        r["peak_by_phase_mb"] = mem.phasePeaks(PhaseClock.take(), start: up0)
        let gaps = beat.stop().map { max(0, $0 - 10) }
        hops.cancel()
        let hopTimes = await hops.value
        r["dictation_16s_clip_ms_during_processing"] = await during.value
        let u1 = usage()
        let done = s.meetings.first { $0.id == m.id }
        r["audio_seconds"] = done.map { ($0.duration * 10).rounded() / 10 } ?? 0
        r["status"] = done?.status.rawValue ?? "missing"
        r["words"] = done?.words?.count ?? 0
        r["notes"] = done?.notes != nil
        r["wall_seconds"] = (wall * 100).rounded() / 100
        r["main_thread_stall"] = stats(gaps)
        r["speech_engine_wait"] = stats(hopTimes)
        r["peak_footprint_mb"] = (u1.footprintMB * 10).rounded() / 10
        r["cpu_seconds"] = ((u1.cpuMs - u0.cpuMs) / 100).rounded() / 10
        r["energy_billed_j"] = (Double(u1.billedEnergyNJ &- u0.billedEnergyNJ) / 1e8).rounded() / 10
        r["footprint_before_mb"] = (u0.footprintMB * 10).rounded() / 10
        // Saving: a library of 20 copies of this meeting (main-thread time per save()).
        if let done {
            s.meetings = (0..<20).map { _ -> Meeting in var x = done; x.id = UUID(); return x }
            var times: [Double] = []
            for _ in 0..<5 {
                let t = CACurrentMediaTime()
                s.save()
                times.append((CACurrentMediaTime() - t) * 1000)
            }
            r["save_20_meetings_main_ms"] = stats(times)
            await sleep(3)                                  // a background save has landed by now
            let size = (try? FileManager.default.attributesOfItem(atPath: s.folder.appendingPathComponent("meetings.json").path)[.size] as? Int) ?? 0
            r["meetings_json_kb"] = size / 1024
        }
        try? FileManager.default.removeItem(at: dir)
        return r
    }

    /// 0.8.6: `copies` × the test meeting back to back, processed in its own scratch library, with
    /// memory sampled every 100 ms, main-thread stalls, CPU and billed energy.
    static func longMeeting(wav: URL, copies: Int) async -> [String: Any] {
        var r: [String: Any] = [:]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-perf-long-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = Store(folder: dir)
        s.engineReady = await SpeechEngine.shared.isDictationReady
        guard s.engineReady, await s.prepareMeetingModels() else { r["skipped"] = "engine not ready"; return r }
        let url = s.audioFolder.appendingPathComponent("meeting_perf_long.wav")
        let ok: Bool = await Task.detached { () -> Bool in
            guard let one = try? SpeechEngine.loadSamples(wav), !one.isEmpty,
                  let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
                  let file = try? AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                                                                         AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                                                         AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false],
                                              commonFormat: .pcmFormatFloat32, interleaved: false),
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(one.count)) else { return false }
            buf.frameLength = AVAudioFrameCount(one.count)
            one.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: one.count) }
            for _ in 0..<copies { do { try file.write(from: buf) } catch { return false } }
            return true
        }.value
        guard ok else { r["skipped"] = "couldn't write the long test audio"; return r }
        let m = s.addMeeting(audioURL: url, duration: 0, title: "Perf probe (long)")
        let beat = Beat()
        let mem = MemSampler()
        let u0 = usage()
        _ = PhaseClock.take()
        let up0 = ProcessInfo.processInfo.systemUptime
        mem.start()
        beat.start()
        let t0 = CACurrentMediaTime()
        await s.process(m.id)
        let wall = CACurrentMediaTime() - t0
        let gaps = beat.stop().map { max(0, $0 - 10) }
        r["peak_sampled_mb"] = mem.stop()
        r["peak_by_phase_mb"] = mem.phasePeaks(PhaseClock.take(), start: up0)
        let u1 = usage()
        let done = s.meetings.first { $0.id == m.id }
        r["audio_seconds"] = done.map { ($0.duration * 10).rounded() / 10 } ?? 0
        r["status"] = done?.status.rawValue ?? "missing"
        r["words"] = done?.words?.count ?? 0
        r["speakers"] = done?.clusters.count ?? 0
        r["notes"] = done?.notes != nil
        r["wall_seconds"] = (wall * 100).rounded() / 100
        r["cpu_seconds"] = ((u1.cpuMs - u0.cpuMs) / 100).rounded() / 10
        r["energy_billed_j"] = (Double(u1.billedEnergyNJ &- u0.billedEnergyNJ) / 1e8).rounded() / 10
        r["footprint_before_mb"] = (u0.footprintMB * 10).rounded() / 10
        r["footprint_after_mb"] = (u1.footprintMB * 10).rounded() / 10
        r["main_thread_stall"] = stats(gaps)
        return r
    }
}
