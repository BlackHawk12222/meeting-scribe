// ChorusHost.swift
// Chorus inside the app: loads the family's files (Resources/Family), hands them to the dictation
// path, and runs what comes after a dictation (mic profile, one practice run) in the background.

import Foundation
import OnnxRuntimeBindings

/// The real runtime for the ear and the cleaner: ONNX Runtime (Microsoft, MIT), one thread each.
final class ORTNet: ChorusNet, @unchecked Sendable {
    private static let env = try? ORTEnv(loggingLevel: .error)
    private let session: ORTSession
    /// A session may be used from several threads; the lock keeps practice and live work in turn.
    private let lock = NSLock()

    init(_ url: URL) throws {
        guard let env = Self.env else { throw CocoaError(.featureUnsupported) }
        let o = try ORTSessionOptions()
        try o.setIntraOpNumThreads(1)
        try o.setGraphOptimizationLevel(.all)
        session = try ORTSession(env: env, modelPath: url.path, sessionOptions: o)
    }

    func run(_ inputs: [String: [Float]], outputs: [String]) throws -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        let values = try inputs.mapValues { a in
            try ORTValue(tensorData: a.withUnsafeBytes { NSMutableData(bytes: $0.baseAddress!, length: $0.count) },
                         elementType: .float, shape: [NSNumber(value: a.count)])
        }
        let out = try session.run(withInputs: values, outputNames: Set(outputs), runOptions: nil)
        return try outputs.map { name in
            guard let v = out[name] else { throw CocoaError(.coderValueNotFound) }
            let d = try v.tensorData() as Data
            return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
    }
}

enum ChorusHost {
    static let changed = Notification.Name("ChorusChanged")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: Chorus?

    /// The family, or nil while it loads, when it failed to, or when it is switched off.
    static var active: Chorus? { ChorusSettings.on ? ready : nil }
    static var ready: Chorus? { lock.withLock { loaded } }

    static func files(_ folder: URL) throws -> Chorus.Files {
        func json<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
            try JSONDecoder().decode(type, from: Data(contentsOf: folder.appendingPathComponent(name)))
        }
        for s in [SceneSound.crowd, .fan] {
            SceneMixer.recordings[s] = try SpeechEngine.loadSamples(folder.appendingPathComponent("\(s.rawValue).wav"))
        }
        return Chorus.Files(ear: try ORTNet(folder.appendingPathComponent("ear.onnx")),
                            cleaner: try ORTNet(folder.appendingPathComponent("cleaner.onnx")),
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
