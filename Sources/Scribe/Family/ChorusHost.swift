// ChorusHost.swift
// Chorus inside the app: loads the family's files (Resources/Family), hands them to the dictation
// path, and runs what comes after a dictation (mic profile, one practice run) in the background.

import Foundation

enum ChorusHost {
    static let changed = Notification.Name("ChorusChanged")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: Chorus?

    /// The family, or nil while it loads, when it failed to, or when it neither trains nor cleans.
    static var active: Chorus? { ChorusSettings.apply || ChorusSettings.practice ? ready : nil }
    static var ready: Chorus? { lock.withLock { loaded } }

    static func files(_ folder: URL) throws -> Chorus.Files {
        func json<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
            try JSONDecoder().decode(type, from: Data(contentsOf: folder.appendingPathComponent(name)))
        }
        for s in [SceneSound.crowd, .fan] {
            SceneMixer.recordings[s] = try SpeechEngine.loadSamples(folder.appendingPathComponent("\(s.rawValue).wav"))
        }
        return Chorus.Files(ear: try SmallNet(folder.appendingPathComponent("ear.net")),
                            cleaner: try SmallNet(folder.appendingPathComponent("cleaner.net")),
                            head: try json(SceneHead.self, "head.json"), voice: try json(VoiceRule.self, "voice.json"),
                            shipped: try json([String: ChorusTally].self, "members.json"))
    }

    static var bundled: URL? { Bundle.main.resourceURL?.appendingPathComponent("Family") }

    /// Once, in the background, after the speech models are ready. Dictation works without it.
    static func load(store folder: URL) {
        guard ready == nil, let bundled else { return }
        Task.detached(priority: .utility) {
            let t = Date()
            do {
                let c = Chorus(files: try files(bundled), file: folder.appendingPathComponent("chorus.json"))
                lock.withLock { if loaded == nil { loaded = c } }
                AppLog.log("chorus: ready in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
                await MainActor.run { NotificationCenter.default.post(name: changed, object: nil) }
            } catch {
                AppLog.log("chorus: not loaded, dictation goes on without it (\(error.localizedDescription))")
            }
        }
    }

    /// After the text is in. `samples` is the recording as it was made.
    static func after(_ take: Chorus.Take, chorus: Chorus, samples: [Float], mic: MicDevice?, words: Bool, busy: @escaping @Sendable () async -> Bool) {
        Task.detached(priority: .utility) {
            AppLog.log("chorus: \(take.summary)")
            await chorus.learn(take, mic: mic?.uid, micName: mic?.name ?? "Microphone", words: words)
            await MainActor.run { NotificationCenter.default.post(name: changed, object: nil) }
            guard words, ChorusSettings.practice, Chorus.canPractise(take), !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
            // Give you the first moments: the next dictation often follows right away.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let t = Date()
            let m = await chorus.practise(samples, read: { try await SpeechEngine.shared.readForPractice($0) },
                                          free: { if await busy() { return false }; return await SpeechEngine.shared.isFreeForPractice })
            AppLog.log("chorus: practice \(m?.rawValue ?? "skipped") in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
            if m != nil { await MainActor.run { NotificationCenter.default.post(name: changed, object: nil) } }
        }
    }
}
