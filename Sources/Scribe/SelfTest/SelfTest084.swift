// SelfTest084.swift
// 0.8.4 "background": numbers from a NORMAL launch of this same app (PerfProbe.swift), started as a
// child process by the self-test: idle cost in the menu bar (CPU, wakeups, memory) and one
// meeting processed while the main thread and the speech engine are watched. GitHub runner =
// virtual Mac (3 cores, no Neural Engine): real Macs will differ.

import Foundation

enum SelfTest084 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        let fail: [String] = []
        out["perf_runner"] = await perfChild()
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
        log("v084 perf probe: normal app started (pid \(proc.processIdentifier)), up to 9 min")
        let end = Date().addingTimeInterval(540)
        while proc.isRunning && Date() < end { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        if proc.isRunning {
            proc.terminate()
            return ["skipped": "runner: perf probe didn't finish in 9 min"]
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
}
