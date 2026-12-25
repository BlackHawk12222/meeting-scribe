// SelfTestChorusApp.swift
// Runs ChorusCheck in the app with the real speech model. Part of `--suite targeted`; alone (about a
// minute) with `--suite chorus`.

import Foundation

extension SelfTest {
    static func chorusTest() async -> ([String: Any], [String]) {
        guard let folder = ChorusHost.bundled,
              let a = Bundle.main.url(forResource: "dictation_sample", withExtension: "wav"),
              let b = Bundle.main.url(forResource: "pause_source", withExtension: "wav") else { return ([:], ["chorus: files missing"]) }
        do {
            try await SpeechEngine.shared.prepareDictation { _, _ in }
            let t = Date()
            let files = try ChorusHost.files(folder)
            let ms = Date().timeIntervalSince(t) * 1000
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("chorus-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            // The main voice is one reader; the other person is the second reader of dictation_sample (from 8 s).
            let other = Array(try SpeechEngine.loadSamples(a).dropFirst(8 * SceneMixer.rate))
            var out = await ChorusCheck.run(files: files, voice: try SpeechEngine.loadSamples(b), other: other,
                                            folder: tmp, read: { try await SpeechEngine.shared.readForPractice($0) })
            out.0["load_ms"] = ms
            return out
        } catch { return ([:], ["chorus: \(error.localizedDescription)"]) }
    }
}
