// MyVoiceBench.swift (0.9.4)
// `Scribe --bench-my-voice <clip>` (run by scripts/bench-my-voice.sh on YOUR Mac): transcribes one of
// your own recordings with "Skip other voices" off, Auto and Always, using the My voice voiceprint
// saved on this Mac, and prints the texts before/after. Local only: nothing is uploaded, nothing is
// saved (the app's data folder is only read), and no audio is copied anywhere.

import Foundation
import AppKit

enum MyVoiceBench {
    static func runAndExit() -> Never {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            Task.detached {
                let code = await run()
                exit(code)
            }
            app.run()
        }
        exit(0)
    }

    static func say(_ s: String) { print(s); fflush(stdout) }

    /// Your voiceprint, read straight from the app's files (no Store, so nothing is written).
    static func myVoice(folder: URL) -> [[Float]]? {
        guard let pd = try? Data(contentsOf: folder.appendingPathComponent("profile.json")),
              let pj = try? JSONSerialization.jsonObject(with: pd) as? [String: Any],
              let idString = pj["myPersonID"] as? String, let id = UUID(uuidString: idString),
              let vd = try? Data(contentsOf: folder.appendingPathComponent("voices.json")) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let people = try? dec.decode([Person].self, from: vd) else { return nil }
        return DictationVoiceFilter.enrollment(enabled: true, person: people.first { $0.id == id })
    }

    static func run() async -> Int32 {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--bench-my-voice"), i + 1 < args.count else {
            say("usage: Scribe --bench-my-voice <audio file>"); return 2
        }
        let clip = URL(fileURLWithPath: args[i + 1])
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard let voice = myVoice(folder: support.appendingPathComponent("Scribe", isDirectory: true)) else {
            say("No trained My voice on this Mac. Open Scribe › Settings › Meetings › My voice and set it up first.")
            return 3
        }
        do {
            let ms = await MainActor.run { ModelStore.shared }
            let needed = await MainActor.run { ms.dictationComponents(.current) + ms.meetingComponents }
            try await ms.ensure(needed)
            try await SpeechEngine.shared.prepareDictation(model: .current, prewarm: true) { _, _ in }
            let samples = try SpeechEngine.loadSamples(clip)
            say(String(format: "Clip: %.1f s. Voiceprint: %d clips. Everything stays on this Mac.", Double(samples.count) / 16_000, voice.count))
            let noisy = RoomNoise.estimate(samples)
            if let noisy { say(String(format: "Room: floor %.0f dBFS, speech %.0f dBFS (%@)", noisy.floorDB, noisy.speechDB, noisy.isLoud ? "noisy" : "quiet")) }
            for mode in WordVoiceMode.allCases {
                let req = WordVoiceCheck.Request(enrolled: voice, mode: mode, noisy: false)
                let t = try await SpeechEngine.shared.dictate(samples: samples, wordCheck: mode == .off ? nil : req)
                say("\n== \(mode.title) ==")
                say(t.text.isEmpty ? "(nothing)" : t.text)
                if let r = t.voiceCheck {
                    say(String(format: "   %@ · you %.2f vs other %.2f · %.0f ms after the speech model (whole clip at once here, not live)",
                               r.summary, r.userScore, r.otherScore, r.addedMs))
                }
            }
            return 0
        } catch {
            say("Failed: \(error.localizedDescription)")
            return 1
        }
    }
}
