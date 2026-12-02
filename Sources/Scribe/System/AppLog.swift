// AppLog.swift
// 0.7.5: one plain-text log for things that only go wrong on a real Mac (permissions, the code
// signature macOS sees, meeting audio sources, sign-in links). ~/Library/Logs/Scribe/scribe.log,
// trimmed to the last ~1 MB. Never logs audio, transcripts, tokens or keys.

import Foundation

enum AppLog {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Scribe/scribe.log")
    }
    private static let lock = NSLock()
    private static let maxBytes = 1_000_000

    /// 0.8.1: "Scribe 0.8.1 (build 90)", from the app's Info.plist (the version is compiled in).
    static var versionTag: String {
        let i = Bundle.main.infoDictionary
        let v = i?["CFBundleShortVersionString"] as? String ?? "?"
        let b = i?["CFBundleVersion"] as? String ?? "?"
        return "Scribe \(v) (build \(b))"
    }

    /// 0.8.1: one line with the version, so a log sent from a real Mac says which build wrote it.
    /// `event` is "launch", "dictation start" or "meeting start".
    static func logVersion(_ event: String) {
        log("\(event): \(versionTag), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    /// 0.9: one plain line per speed measurement, easy to find in a log sent from a real Mac:
    /// "TIMING launch→ready 1834 ms (process start → dictation models loaded) · Scribe 0.9.0 (build 95)".
    /// Only what this Mac measured; nothing is compared or judged here.
    static func timingLine(_ name: String, ms: Double, detail: String) -> String {
        "TIMING \(name) \(Int(ms.rounded())) ms (\(detail)) · \(versionTag)"
    }

    static func timing(_ name: String, ms: Double, detail: String) {
        guard ms.isFinite, ms >= 0 else { return }
        log(timingLine(name, ms: ms, detail: detail))
    }

    static func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        lock.lock(); defer { lock.unlock() }
        let u = url
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.intValue,
           size > maxBytes, let old = try? Data(contentsOf: u) {
            try? old.suffix(maxBytes / 2).write(to: u)
        }
        if let h = try? FileHandle(forWritingTo: u) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: u)
        }
    }
}
