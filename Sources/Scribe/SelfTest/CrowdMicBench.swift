import AVFoundation

/// An explicit acoustic A/B test. Normal dictation never enables this processing.
enum CrowdMicBench {
    static func eligible(_ device: MicDevice?, defaultDevice: MicDevice?) -> Bool {
        guard let device, let defaultDevice else { return false }
        return device.isBuiltIn && defaultDevice.isBuiltIn && device.id == defaultDevice.id
    }

    @MainActor
    static func run(referenceURL: URL, seconds: Double) async throws -> [String: Any] {
        let reference = try String(contentsOf: referenceURL, encoding: .utf8)
        guard !VoiceScoring.tokens(reference).isEmpty, (3...180).contains(seconds) else {
            throw failure("Provide a nonempty reference and a recording duration from 3 to 180 seconds.")
        }
        guard Permissions.microphoneGranted else { throw failure("Scribe needs microphone permission for the acoustic test.") }
        let device = MicDevices.current()
        guard eligible(device, defaultDevice: systemMic()) else {
            throw failure("Select the Mac built-in microphone as both the Scribe and system input.")
        }
        try await SpeechEngine.shared.prepareDictation(model: .english, prewarm: false) { _, _ in }
        var report: [String: Any] = [:]
        for enabled in [false, true] {
            let samples = try await record(device: device, processing: enabled, seconds: seconds)
            let transcript = try await SpeechEngine.shared.dictate(samples: samples)
            let score = VoiceScoring.score(reference: reference, hypothesis: transcript.text)
            report[enabled ? "processed" : "raw"] = [
                "wer": score.wer, "edits": score.wordEdits, "reference_words": score.refWords,
            ]
        }
        return report
    }

    private static func systemMic() -> MicDevice? {
        guard let id = MicDevices.defaultInputID() else { return nil }
        return MicDevices.inputs().first { $0.id == id }
    }

    @MainActor
    private static func record(device: MicDevice?, processing: Bool, seconds: Double) async throws -> [Float] {
        guard eligible(device, defaultDevice: systemMic()) else { throw failure("The system input changed.") }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if processing { try input.setVoiceProcessingEnabled(true) }
        defer {
            engine.stop()
            if processing { try? input.setVoiceProcessingEnabled(false) }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw failure("The built-in input has no audio format.") }
        let converter = Live16kMono(mix: .voice)
        let capture = Capture()
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            guard let out = converter.process(buffer)?.out, let channel = out.floatChannelData?[0] else { return }
            capture.append(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        }
        defer { input.removeTap(onBus: 0) }
        try engine.start()
        SelfTest.log("Crowd mic \(processing ? "processed" : "raw"): start the external playback now.")
        for _ in 0..<Int((seconds * 4).rounded(.up)) {
            try await Task.sleep(nanoseconds: 250_000_000)
            guard eligible(device, defaultDevice: systemMic()) else { throw failure("The system input changed while recording.") }
        }
        engine.stop()
        let samples = capture.snapshot()
        guard samples.count >= 16_000, samples.contains(where: { abs($0) > 0.001 }) else {
            throw failure("The built-in microphone produced insufficient audio.")
        }
        return samples
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "CrowdMicBench", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = []

        func append(_ buffer: UnsafeBufferPointer<Float>) {
            lock.lock()
            defer { lock.unlock() }
            samples.append(contentsOf: buffer)
        }

        func snapshot() -> [Float] {
            lock.lock()
            defer { lock.unlock() }
            return samples
        }
    }
}
