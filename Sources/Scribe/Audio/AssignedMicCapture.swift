// Named meeting routes: one device tap, one isolated track per selected hardware channel.
// Unlike the dictation engine, this never falls back to a different device.
import AVFoundation
import CoreAudio
import Darwin
import Foundation

struct MeetingMicAssignment: Codable, Hashable, Identifiable, Sendable {
    var deviceUID: String
    var channel: Int
    var speakerName: String
    var voiceIsolation: Bool = false

    var id: String { "\(deviceUID.utf8.count):\(deviceUID):\(channel)" }
    var device: MicDevice? { MicDevices.inputs().first { $0.uid == deviceUID } }
}

struct AssignedMicTrack: Sendable {
    var assignment: MeetingMicAssignment
    var url: URL
}

enum AssignedMicError: LocalizedError {
    case invalidSelection, disconnected, wrongFormat(String), channelsMissing(String, Int, Int), voiceIsolationUnsupported, permission, alreadyRunning
    var errorDescription: String? {
        switch self {
        case .invalidSelection: return "Select each microphone channel only once."
        case .disconnected: return "An assigned microphone is disconnected. Check your meeting microphone assignments."
        case .wrongFormat(let name): return "\(name) isn't delivering the selected input channel."
        // 0.9.1.0: say how many channels the device really sends and how to fix it.
        case .channelsMissing(let name, let have, let want):
            return "\(name) is sending \(have) channel\(have == 1 ? "" : "s"), so Channel \(want) isn't there. For a LARK A1, set the receiver to Stereo in LarkSound, then tap Refresh inputs. Or pick Channel 1 only."
        case .voiceIsolationUnsupported: return "Apple Voice Isolation can't be selected per input in an assigned-mic meeting. Use the raw input."
        case .permission: return "Allow Scribe under Privacy & Security › Microphone before listening."
        case .alreadyRunning: return "Wait until the current recording has stopped and been saved."
        }
    }
}

@MainActor
final class AssignedMicCapture {
    private var engines: [AVAudioEngine] = []
    private var writers: [AssignedMicWriter] = []
    private var observers: [NSObjectProtocol] = []
    private var channelChecks: [AssignedChannelCheck] = []
    private(set) var startedAt = Date()
    private(set) var lastIssues: [String] = []
    private var startedHostTime: UInt64 = 0

    func start(_ assignments: [MeetingMicAssignment], directory: URL) throws {
        guard engines.isEmpty else { throw AssignedMicError.alreadyRunning }
        guard !assignments.isEmpty, Set(assignments.map(\.id)).count == assignments.count,
              assignments.allSatisfy({ $0.channel >= 0 }) else { throw AssignedMicError.invalidSelection }
        guard !assignments.contains(where: \.voiceIsolation) else { throw AssignedMicError.voiceIsolationUnsupported }

        let deviceByUID = Dictionary(MicDevices.inputs().map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var devices: [(MicDevice, [MeetingMicAssignment])] = []
        for assignment in assignments {
            guard let device = deviceByUID[assignment.deviceUID] else { throw AssignedMicError.disconnected }
            let streamChannels = MicDevices.inputChannels(device.id)
            guard assignment.channel < streamChannels else {
                AppLog.log("assigned mic: \(MicDevices.safeName(device.name)) has \(streamChannels) input channel(s); channel \(assignment.channel + 1) was selected")
                throw AssignedMicError.channelsMissing(MicDevices.safeName(device.name), streamChannels, assignment.channel + 1)
            }
            if let i = devices.firstIndex(where: { $0.0.uid == assignment.deviceUID }) {
                devices[i].1.append(assignment)
            } else {
                devices.append((device, [assignment]))
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        startedAt = Date()
        startedHostTime = mach_absolute_time()
        lastIssues = []
        do {
            for (device, assignments) in devices {
                try startDevice(device, assignments: assignments, directory: directory)
            }
        } catch {
            let urls = writers.map { $0.track.url }
            _ = stop()
            for url in urls { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private func startDevice(_ device: MicDevice, assignments: [MeetingMicAssignment], directory: URL) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // Set the physical device before preparing/starting this engine. The raw tap preserves
        // stereo input. Audio modes that replace the input graph could remap or collapse it.
        if input.auAudioUnit.deviceID != device.id { try input.auAudioUnit.setDeviceID(device.id) }
        guard input.auAudioUnit.deviceID == device.id else { throw AssignedMicError.disconnected }
        // 0.9.1.0: after a device switch the node's output format can still be the old default
        // mic's (often 1 channel). Read the hardware side too and tap with whichever has more channels.
        let name = MicDevices.safeName(device.name)
        let hw = input.inputFormat(forBus: 0)
        let out = input.outputFormat(forBus: 0)
        let streams = MicDevices.inputChannels(device.id)
        AppLog.log("assigned mic: \(name) streams \(streams) ch, hw \(hw.channelCount) ch \(Int(hw.sampleRate)) Hz, out \(out.channelCount) ch \(Int(out.sampleRate)) Hz, wants \(assignments.map { $0.channel + 1 })")
        var tapFormat: AVAudioFormat? = nil
        var have = Int(out.channelCount)
        if hw.sampleRate > 0, hw.channelCount > out.channelCount || hw.sampleRate != out.sampleRate,
           let f = AVAudioFormat(standardFormatWithSampleRate: hw.sampleRate, channels: hw.channelCount) {
            tapFormat = f
            have = Int(hw.channelCount)
        }
        let rate = tapFormat?.sampleRate ?? out.sampleRate
        guard rate > 0 else { throw AssignedMicError.wrongFormat(name) }
        if let missing = assignments.first(where: { $0.channel >= have }) {
            throw AssignedMicError.channelsMissing(name, have, missing.channel + 1)
        }

        var routes: [AssignedMicWriter] = []
        for assignment in assignments {
            let track = AssignedMicTrack(assignment: assignment,
                url: directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav"))
            let writer = try AssignedMicWriter(track: track, routeName: MicDevices.safeName(device.name),
                                               hostOrigin: startedHostTime)
            writers.append(writer)
            routes.append(writer)
        }
        let enabledRoutes = routes
        let channelCheck = AssignedChannelCheck(assignments)
        channelChecks.append(channelCheck)
        input.installTap(onBus: 0, bufferSize: 2048, format: tapFormat) { buffer, when in
            channelCheck.feed(buffer)
            for writer in enabledRoutes { writer.feed(buffer, at: when) }
        }
        engine.prepare()
        do {
            try engine.start()
            guard input.auAudioUnit.deviceID == device.id else { throw AssignedMicError.disconnected }
            engines.append(engine)
            let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                    object: engine, queue: .main) { _ in
                // Do not resume a named route after Core Audio invalidates or remaps its graph.
                for writer in enabledRoutes { writer.markReconfigured() }
            }
            observers.append(observer)
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
    }

    var level: Float { writers.map(\.meter).max() ?? 0 }

    var lostInput: String? {
        writers.compactMap { writer -> String? in
            if let failure = writer.failureMessage { return failure }
            let state = writer.monitor.snapshot()
            guard state.sinceLastBuffer > 3 || state.silentRun > 10 else { return nil }
            return "\(writer.routeName) · channel \(writer.track.assignment.channel + 1)"
        }.first
    }

    @discardableResult
    func stop() -> [AssignedMicTrack] {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for engine in engines {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engines.removeAll()
        for writer in writers { writer.close() }
        lastIssues = writers.compactMap { writer in
            let state = writer.monitor.snapshot()
            if let failure = writer.failureMessage { return failure }
            if state.buffers == 0 || state.sinceLastBuffer > 3 || state.silentRun > 10 {
                return "\(writer.routeName) · channel \(writer.track.assignment.channel + 1) stopped sending audio."
            }
            return nil
        }
        var tracks = writers.filter { $0.monitor.snapshot().buffers > 0 }.map(\.track)
        for writer in writers where writer.monitor.snapshot().buffers == 0 {
            try? FileManager.default.removeItem(at: writer.track.url)
        }
        let mirrored = channelChecks.flatMap(\.duplicatedRoutes)
        channelChecks.removeAll()
        if !mirrored.isEmpty {
            lastIssues.append("Two or more channels carried the same signal. The combined input is kept without a speaker name. For a LARK A1, select Stereo in LarkSound and preview each channel.")
            for (a, b) in mirrored {
                guard let i = tracks.firstIndex(where: { $0.assignment.id == a }),
                      let j = tracks.firstIndex(where: { $0.assignment.id == b }) else { continue }
                tracks[i].assignment.speakerName = ""
                try? FileManager.default.removeItem(at: tracks.remove(at: j).url)
            }
        }
        writers.removeAll()
        return tracks
    }

    /// Captures only the selected channel, never plays through the live microphone, and removes
    /// the short-lived sample before returning in-memory WAV data to the setup UI.
    static func preview(_ assignment: MeetingMicAssignment, seconds: Double = 3) async throws -> Data {
        guard await Recorder.requestPermission() else { throw AssignedMicError.permission }
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Scribe-MicCheck-\(UUID().uuidString)", isDirectory: true)
        let recorder = AssignedMicCapture()
        defer {
            recorder.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        var raw = assignment
        raw.voiceIsolation = false
        try recorder.start([raw], directory: folder)
        try await Task.sleep(nanoseconds: UInt64(min(3, max(1, seconds)) * 1_000_000_000))
        guard let first = recorder.stop().first else {
            throw AssignedMicError.wrongFormat(assignment.device.map { MicDevices.safeName($0.name) } ?? "The microphone")
        }
        return try Data(contentsOf: first.url)
    }
}

/// An exact-signal check, not a speaker recognition model. A stereo device may send the same
/// mono mix in both channels. Never use silence alone (or ambient acoustic spill) as evidence.
private final class AssignedChannelCheck: @unchecked Sendable {
    private struct Pair {
        let a: MeetingMicAssignment
        let b: MeetingMicAssignment
        var identicalSoundSeconds = 0.0
        var differed = false
    }
    private let lock = NSLock()
    private var pairs: [Pair] = []

    init(_ assignments: [MeetingMicAssignment]) {
        for (i, a) in assignments.enumerated() {
            for b in assignments.dropFirst(i + 1) { pairs.append(Pair(a: a, b: b)) }
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        let n = Int(buffer.frameLength)
        let ch = Int(buffer.format.channelCount)
        guard n > 0, buffer.format.sampleRate > 0, let p = buffer.floatChannelData else { return }
        let interleaved = buffer.format.isInterleaved
        lock.lock()
        defer { lock.unlock() }
        for i in pairs.indices where !pairs[i].differed {
            let a = pairs[i].a.channel, b = pairs[i].b.channel
            guard a < ch, b < ch else { pairs[i].differed = true; continue }
            var peak: Float = 0
            for k in 0..<n {
                let x = interleaved ? p[0][k * ch + a] : p[a][k]
                let y = interleaved ? p[0][k * ch + b] : p[b][k]
                if x != y { pairs[i].differed = true; break }
                peak = max(peak, abs(x))
            }
            if !pairs[i].differed && peak > 0.001 {
                pairs[i].identicalSoundSeconds += Double(n) / buffer.format.sampleRate
            }
        }
    }

    var duplicatedRoutes: [(String, String)] {
        lock.lock()
        defer { lock.unlock() }
        return pairs.filter { !$0.differed && $0.identicalSoundSeconds >= 0.8 }
            .map { ($0.a.id, $0.b.id) }
    }
}

private final class AssignedMicWriter: @unchecked Sendable {
    let track: AssignedMicTrack
    let routeName: String
    let monitor = SourceMonitor(name: "assigned mic")
    private let lock = NSLock()
    private let hostOrigin: UInt64
    private var file: AVAudioFile?
    private var converter: To16kMono?
    private var cursor: Int64 = 0
    private var latestPeak: Float = 0
    private var failure: String?

    init(track: AssignedMicTrack, routeName: String, hostOrigin: UInt64) throws {
        self.track = track
        self.routeName = routeName
        self.hostOrigin = hostOrigin
        file = try AVAudioFile(forWriting: track.url, settings: MeetingMixer.wavSettings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
        monitor.reset()
    }

    var failureMessage: String? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }
    var meter: Float {
        lock.lock()
        defer { lock.unlock() }
        return To16kMono.level(peakOrRMS: latestPeak)
    }

    func feed(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, failure == nil else { return }
        let f = buffer.format
        let ch = Int(f.channelCount)
        let n = Int(buffer.frameLength)
        let k = track.assignment.channel
        guard n > 0 else { return }
        guard k >= 0, k < ch, f.sampleRate > 0,
              let samples = buffer.floatChannelData,
              let monoFormat = AVAudioFormat(standardFormatWithSampleRate: f.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = mono.floatChannelData?[0] else {
            failure = AssignedMicError.wrongFormat(routeName).localizedDescription
            return
        }

        mono.frameLength = buffer.frameLength
        var peak: Float = 0
        for i in 0..<n {
            let v = f.isInterleaved ? samples[0][i * ch + k] : samples[k][i]
            dst[i] = v
            peak = max(peak, abs(v))
        }
        if converter?.inFormat.sampleRate != f.sampleRate { converter = To16kMono(inFormat: monoFormat, mix: .firstChannel) }
        guard let converter else {
            failure = AssignedMicError.wrongFormat(routeName).localizedDescription
            return
        }
        guard let output = converter.convert(mono) else { return }
        let elapsed: Double
        if time.isHostTimeValid {
            elapsed = time.hostTime >= hostOrigin ? AVAudioTime.seconds(forHostTime: time.hostTime - hostOrigin) : 0
        } else {
            let now = mach_absolute_time()
            elapsed = max(0, AVAudioTime.seconds(forHostTime: now - hostOrigin) - Double(n) / f.sampleRate)
        }
        let targetStart = Int64((elapsed * 16_000).rounded())
        do {
            // Fill start delays and real gaps. Avoid turning normal converter latency/clock jitter
            // into clicks. Every track starts at the same host-clock tick.
            let gap = targetStart - cursor
            if gap > (cursor == 0 ? 0 : 1_600) {
                try AssignedMicMix.silence(gap, into: file)
                cursor += gap
            }
            try file.write(from: output)
            cursor += Int64(output.frameLength)
            latestPeak = peak
            monitor.feed(peak: peak, duration: Double(n) / f.sampleRate)
        } catch {
            failure = "Couldn't save audio from \(routeName)."
        }
    }

    func markReconfigured() {
        lock.lock()
        failure = "\(routeName) changed while recording. Check the input before the next meeting."
        latestPeak = 0
        lock.unlock()
    }

    func close() {
        lock.lock()
        file = nil
        lock.unlock()
    }
}

enum AssignedMicMix {
    static func silence(_ frames: Int64, into file: AVAudioFile) throws {
        guard frames > 0, let block = AVAudioPCMBuffer(pcmFormat: To16kMono.out16k, frameCapacity: 16_000),
              let p = block.floatChannelData?[0] else { return }
        for i in 0..<16_000 { p[i] = 0 }
        var left = frames
        while left > 0 {
            block.frameLength = AVAudioFrameCount(min(16_000, left))
            try file.write(from: block)
            left -= Int64(block.frameLength)
        }
    }

    /// Align the system tap to the same origin as the assigned microphone files.
    static func alignSystem(_ source: URL, offset: Double, to destination: URL) throws {
        let track = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let file = try AVAudioFile(forWriting: destination, settings: MeetingMixer.wavSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let shift = Int64((offset * 16_000).rounded())
        if shift > 0 { try silence(shift, into: file) }
        if shift < 0 { track.framePosition = min(track.length, -shift) }
        guard let block = AVAudioPCMBuffer(pcmFormat: To16kMono.out16k, frameCapacity: 16_000) else {
            throw AssignedMicError.invalidSelection
        }
        while track.framePosition < track.length {
            block.frameLength = 0
            try track.read(into: block)
            guard block.frameLength > 0 else { break }
            try file.write(from: block)
        }
    }

    /// Bounded-memory playback mix. These inputs are already aligned 16-kHz mono WAVs.
    /// The transcript must use the originals, not this sum.
    static func playback(_ urls: [URL], to destination: URL) throws {
        let files = try urls.map { try AVAudioFile(forReading: $0, commonFormat: .pcmFormatFloat32, interleaved: false) }
        guard let frames = files.map(\.length).max(), frames > 0 else { throw AssignedMicError.disconnected }
        let fmt = To16kMono.out16k
        let size: AVAudioFrameCount = 16_000
        guard let input = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: size),
              let output = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: size),
              let out = output.floatChannelData?[0] else { throw AssignedMicError.invalidSelection }
        let file = try AVAudioFile(forWriting: destination, settings: MeetingMixer.wavSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        var pos: Int64 = 0
        while pos < frames {
            let n = AVAudioFrameCount(min(Int64(size), frames - pos))
            output.frameLength = n
            for i in 0..<Int(n) { out[i] = 0 }
            for track in files where track.framePosition < track.length {
                input.frameLength = 0
                try track.read(into: input, frameCount: n)
                if let src = input.floatChannelData?[0] {
                    for i in 0..<Int(input.frameLength) { out[i] += src[i] }
                }
            }
            for i in 0..<Int(n) where abs(out[i]) > 0.95 {
                let sign: Float = out[i] >= 0 ? 1 : -1
                out[i] = sign * (0.95 + 0.05 * tanh((abs(out[i]) - 0.95) * 20))
            }
            try file.write(from: output)
            pos += Int64(n)
        }
    }
}
