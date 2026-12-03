// SelfTest084.swift
// 0.8.4 "background": numbers from a NORMAL launch of this same app (PerfProbe.swift), started as a
// child process by the self-test: idle cost in the menu bar (CPU, wakeups, memory) and one
// meeting processed while the main thread and the speech engine are watched. GitHub runner =
// virtual Mac (3 cores, no Neural Engine): real Macs will differ.

import Foundation
import AVFoundation
import FluidAudio

enum SelfTest084 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        var fail: [String] = []
        let rc = await MainActor.run { recoveryCheck() }
        out["crash_recovery"] = rc.0; fail += rc.1
        log("v085 crash recovery checked (\(rc.1.count) failed)")
        let perf = await perfChild()
        out["perf_runner"] = perf
        // 0.8.6: a press after idle starts the re-warm pass; the speaker search uses 8-window batches.
        if let press = (perf["dictation_after_idle_with_press"] as? [[String: Any]])?.first,
           press["rewarm_started"] as? Bool != true {
            fail.append("v086: a press after idle didn't start the Parakeet re-warm")
        }
        let cfg = DiarizerSetting.auto.config
        out["v086_segmentation_batch"] = cfg.segmentation.batchSize
        if cfg.segmentation.batchSize != 8 { fail.append("v086: segmentation batch \(cfg.segmentation.batchSize), want 8") }
        do { try cfg.validate() } catch { fail.append("v086: diarizer config invalid: \(error)") }
        return (out, fail)
    }

    static func perfChild() async -> [String: Any] {
        guard let wav = SelfTest.argValue("--meeting-wav") else { return ["skipped": "no --meeting-wav"] }
        guard let exe = Bundle.main.executableURL else { return ["skipped": "no executable"] }
        let tmp = FileManager.default.temporaryDirectory
        let outURL = tmp.appendingPathComponent("scribe-perf-\(UUID().uuidString.prefix(6)).json")
        let errURL = tmp.appendingPathComponent("scribe-perf-\(UUID().uuidString.prefix(6)).err")
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let proc = Process()
        proc.executableURL = exe
        proc.arguments = ["--perf-probe", outURL.path, "--meeting-wav", wav]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = try? FileHandle(forWritingTo: errURL)
        do { try proc.run() } catch { return ["skipped": "couldn't start: \(error.localizedDescription)"] }
        log("v084 perf probe: normal app started (pid \(proc.processIdentifier)), up to 12 min")
        let end = Date().addingTimeInterval(720)
        while proc.isRunning && Date() < end { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        if proc.isRunning {
            proc.terminate()
            return ["skipped": "runner: perf probe didn't finish in 12 min"]
        }
        guard let d = try? Data(contentsOf: outURL),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            let err = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
            log("v084 perf probe: no result (exit \(proc.terminationStatus)); stderr tail: \(err.suffix(1500))")
            return ["skipped": "no result (exit \(proc.terminationStatus))"]
        }
        log("v084 perf (runner, virtual Mac): " + (String(data: d, encoding: .utf8) ?? "").replacingOccurrences(of: "\n", with: " "))
        return j
    }

    /// 0.8.5: a recording whose WAV header was never finished (crash while recording) comes back
    /// as a meeting; a finished file that isn't in the list, and side files, are left alone.
    @MainActor static func recoveryCheck() -> ([String: Any], [String]) {
        var r: [String: Any] = [:]
        var f: [String] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-recover-\(UUID().uuidString.prefix(6))")
        let audio = dir.appendingPathComponent("Audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func tone(_ name: String, seconds: Double) -> URL? {
            let url = audio.appendingPathComponent(name)
            do {
                let file = try AVAudioFile(forWriting: url, settings: MeetingMixer.wavSettings,
                                           commonFormat: .pcmFormatFloat32, interleaved: false)
                let n = AVAudioFrameCount(seconds * file.processingFormat.sampleRate)
                guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n) else { return nil }
                buf.frameLength = n
                if let ch = buf.floatChannelData {
                    for c in 0..<Int(file.processingFormat.channelCount) {
                        for i in 0..<Int(n) { ch[c][i] = 0.2 * sin(Float(i) * 0.05) }
                    }
                }
                try file.write(from: buf)
            } catch { return nil }
            return url        // closed here (the AVAudioFile is released)
        }
        guard let cut = tone("meeting_2026-01-01_10-00-00.wav", seconds: 3),
              tone("meeting_2026-01-02_10-00-00.wav", seconds: 3) != nil,
              tone("meeting_2026-01-01_10-00-00.call.wav", seconds: 3) != nil else {
            return (["skipped": "couldn't write test audio"], [])
        }
        // "Crash": the header sizes a recording has before the file is closed.
        let finishedBefore = Store.wavLayout(cut)?.finished
        if let l = Store.wavLayout(cut), let h = try? FileHandle(forUpdating: cut) {
            let zero = Data(count: 4)
            try? h.seek(toOffset: 4); try? h.write(contentsOf: zero)
            try? h.seek(toOffset: UInt64(l.dataOffset - 4)); try? h.write(contentsOf: zero)
            try? h.close()
        }
        r["closed_file_reads_as_finished"] = finishedBefore ?? false
        r["cut_file_reads_as_finished"] = Store.wavLayout(cut)?.finished ?? true
        let s = Store(folder: dir)
        r["meetings_after_launch"] = s.meetings.map { "\($0.audioFileName) \($0.status.rawValue) \(String(format: "%.2f", $0.duration))s" }
        let frames = (try? AVAudioFile(forReading: cut))?.length ?? -1
        r["repaired_frames"] = frames
        let s2 = Store(folder: dir)
        r["meetings_after_second_launch"] = s2.meetings.count
        if finishedBefore != true { f.append("recovery: a properly closed WAV doesn't read as finished") }
        if s.meetings.count != 1 { f.append("recovery: \(s.meetings.count) meetings recovered, want 1 (only the cut-off one)") }
        if let m = s.meetings.first {
            if m.audioFileName != cut.lastPathComponent { f.append("recovery: recovered the wrong file (\(m.audioFileName))") }
            if m.status != .recorded { f.append("recovery: status \(m.status.rawValue), want recorded") }
            if abs(m.duration - 3) > 0.05 { f.append("recovery: duration \(m.duration) s, want 3") }
        }
        if frames != 48_000 { f.append("recovery: repaired file reads \(frames) frames, want 48000") }
        if s2.meetings.count != 1 { f.append("recovery: second launch has \(s2.meetings.count) meetings (duplicate?)") }
        return (r, f)
    }
}
