// Named meeting routes: one device tap, one isolated track per selected hardware channel.
// Every named route keeps its device identity; a separate room route covers gaps.
import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

struct MeetingMicAssignment: Codable, Hashable, Identifiable, Sendable {
    var deviceUID: String
    var channel: Int
    var speakerName: String
    var voiceIsolation: Bool = false
    var suggestedRole: Bool? = nil
    var isRoomBackup: Bool? = nil

    var id: String { "\(deviceUID.utf8.count):\(deviceUID):\(channel)" }
    var device: MicDevice? { MicDevices.inputs().first { $0.uid == deviceUID } }
}

struct AssignedMicTrack: Sendable {
    var assignment: MeetingMicAssignment
    var url: URL
    var gaps: [MeetingMicGap] = []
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

/// A hardware boundary for replaying fake devices through the production meeting recorder.
@MainActor
protocol AssignedMicInputBackend {
    func devices() -> [MicDevice]
    func channels(_ device: MicDevice) -> Int
    func rate(_ device: MicDevice) -> Double?
    func open(_ device: MicDevice, consume: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) throws -> () -> Void
    func hostTime() -> UInt64
    func uptime() -> Double
}

@MainActor
final class AssignedMicCapture {
    private struct RouteIO {
        var engine: AVAudioEngine? = nil
        var hal: AssignedHALInput? = nil
        var observer: NSObjectProtocol? = nil
        var closeBackend: (() -> Void)? = nil
        let deviceID: AudioDeviceID
        let channels: Int
        let activeChannels: Set<Int>
        let rate: Double?
    }
    private var inputs: [String: RouteIO] = [:]
    private var routes: [String: [MeetingMicAssignment]] = [:]
    private var writers: [AssignedMicWriter] = []
    private var channelChecks: [AssignedChannelCheck] = []
    private var retry: [String: MeetingMicRetry] = [:]
    private var unavailable: [String: String] = [:]
    private var recovering: Set<String> = []
    private var directory: URL?
    private var tolerant = false
    private var lastPoll = 0.0
    private(set) var restoration: String?
    private(set) var startedAt = Date()
    private(set) var lastIssues: [String] = []
    private var startedHostTime: UInt64 = 0
    private let backend: AssignedMicInputBackend?

    init(backend: AssignedMicInputBackend? = nil) { self.backend = backend }

    private func devices() -> [MicDevice] { backend?.devices() ?? MicDevices.inputs() }
    private func channels(_ device: MicDevice) -> Int {
        backend?.channels(device) ?? MicDevices.inputChannels(device.id)
    }
    private func rate(_ device: MicDevice) -> Double? {
        if let backend { return backend.rate(device) }
        return MicDevices.nominalSampleRate(device.id)
    }
    private func hostTime() -> UInt64 { backend?.hostTime() ?? mach_absolute_time() }

    func start(_ assignments: [MeetingMicAssignment], directory: URL, allowMissing: Bool = false) throws {
        guard self.directory == nil else { throw AssignedMicError.alreadyRunning }
        guard !assignments.isEmpty, Set(assignments.map(\.id)).count == assignments.count,
              assignments.allSatisfy({ $0.channel >= 0 }) else { throw AssignedMicError.invalidSelection }
        if !allowMissing, assignments.contains(where: \.voiceIsolation) {
            throw AssignedMicError.voiceIsolationUnsupported
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        startedAt = Date()
        startedHostTime = hostTime()
        tolerant = allowMissing
        restoration = nil
        lastPoll = 0
        lastIssues = []
        let devices = devices()
        var planned = assignments.map { route in
            var route = route
            // A stale per-route isolation preference must not abort the meeting.
            route.voiceIsolation = false
            if route.speakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                route.isRoomBackup = true
            }
            return route
        }
        // Keep the room on its own track, even when all named routes work.
        if allowMissing, let room = devices.first(where: \.isBuiltIn),
           !planned.contains(where: { $0.deviceUID == room.uid && $0.channel == 0 }) {
            planned.append(MeetingMicAssignment(deviceUID: room.uid, channel: 0, speakerName: "",
                                               isRoomBackup: true))
        }
        routes = Dictionary(grouping: planned, by: \.deviceUID)
        var mostRecent: Error = AssignedMicError.disconnected
        for uid in routes.keys.sorted() {
            do {
                guard let device = devices.first(where: { $0.uid == uid }) else { throw AssignedMicError.disconnected }
                try connectAvailable(device)
            } catch {
                mostRecent = error
                unavailable[uid] = devices.first(where: { $0.uid == uid }).map { MicDevices.safeName($0.name) }
                    ?? (routes[uid]?.first?.speakerName.isEmpty == false ? routes[uid]?.first?.speakerName : nil) ?? "An assigned mic"
                if !allowMissing {
                    _ = stop()
                    throw error
                }
            }
        }
        if inputs.isEmpty, allowMissing {
            // Try an unassigned channel even without an internal mic (for example on a Mac mini).
            for device in devices.sorted(by: { ($0.isBluetooth ? 1 : 0) < ($1.isBluetooth ? 1 : 0) }) {
                guard channels(device) > 0 else { continue }
                let fallback = MeetingMicAssignment(deviceUID: device.uid, channel: 0, speakerName: "", isRoomBackup: true)
                if !(routes[device.uid] ?? []).contains(where: { $0.id == fallback.id }) {
                    routes[device.uid, default: []].append(fallback)
                }
                do { try connectAvailable(device); break } catch { mostRecent = error }
            }
        }
        guard !inputs.isEmpty else {
            _ = stop()
            throw mostRecent
        }
    }

    private func connectAvailable(_ device: MicDevice) throws {
        guard let directory, let assignments = routes[device.uid] else { throw AssignedMicError.disconnected }
        let count = channels(device)
        let available = MeetingMicRoutePlanner.available(assignments.map(\.channel), count: count,
                                                       toleratesMissing: tolerant)
        let active = assignments.filter { available.contains($0.channel) }
        guard !active.isEmpty else {
            throw AssignedMicError.channelsMissing(MicDevices.safeName(device.name), count,
                                                  (assignments.map(\.channel).min() ?? 0) + 1)
        }
        let selected = try startDevice(device, assignments: active, directory: directory)
        inputs[device.uid] = selected
        if active.count < assignments.count {
            unavailable[device.uid] = "\(MicDevices.safeName(device.name)) is missing a selected channel"
        } else {
            unavailable.removeValue(forKey: device.uid)
        }
    }

    private func disconnect(_ uid: String) {
        guard let io = inputs.removeValue(forKey: uid) else { return }
        if let observer = io.observer { NotificationCenter.default.removeObserver(observer) }
        if let engine = io.engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        io.hal?.stop()
        io.closeBackend?()
    }

    func maintain() {
        guard tolerant, directory != nil else { return }
        let now = backend?.uptime() ?? ProcessInfo.processInfo.systemUptime
        guard now - lastPoll >= 0.75 else { return }
        lastPoll = now
        let devices = devices()
        for uid in routes.keys.sorted() {
            let device = devices.first(where: { $0.uid == uid })
            if let io = inputs[uid] {
                let broken = writers.contains { writer in
                    writer.track.assignment.deviceUID == uid && io.activeChannels.contains(writer.track.assignment.channel) && writer.isInterrupted
                }
                if let device, !broken, io.deviceID == device.id,
                   io.channels == channels(device), io.rate == rate(device) { continue }
                disconnect(uid)
                writers.filter { $0.track.assignment.deviceUID == uid }.forEach { $0.noteInterruption() }
                recovering.insert(uid)
                unavailable[uid] = (device.map { MicDevices.safeName($0.name) }
                    ?? writers.first(where: { $0.track.assignment.deviceUID == uid })?.routeName
                    ?? "An assigned mic") + " stopped sending audio"
            }
            guard let device else { continue } // do not spend retries while unplugged
            var policy = retry[uid] ?? MeetingMicRetry()
            guard policy.consume(at: now) else { continue }
            retry[uid] = policy
            do {
                try connectAvailable(device)
                recovering.insert(uid)
            } catch {
                unavailable[uid] = MicDevices.safeName(device.name)
            }
        }
        for uid in Array(recovering) {
            if inputs[uid] != nil, writers.contains(where: {
                $0.track.assignment.deviceUID == uid && $0.monitor.snapshot().buffers > 0 && !$0.isInterrupted
            }) {
                recovering.remove(uid)
                if unavailable[uid] == nil && restoration == nil {
                    restoration = "\(devices.first(where: { $0.uid == uid }).map { MicDevices.safeName($0.name) } ?? "Microphone") is recording again."
                }
            }
        }
    }

    private func startDevice(_ device: MicDevice, assignments: [MeetingMicAssignment], directory: URL) throws -> RouteIO {
        let name = MicDevices.safeName(device.name)
        let streams = channels(device)
        let wanted = assignments.map { $0.channel + 1 }
        let required = wanted.max() ?? 1
        guard streams >= required else { throw AssignedMicError.channelsMissing(name, streams, required) }
        var selected: [AssignedMicWriter] = []
        for assignment in assignments {
            if let old = writers.first(where: { $0.track.assignment.id == assignment.id }) {
                old.prepareResume()
                selected.append(old)
            } else {
                let track = AssignedMicTrack(assignment: assignment,
                    url: directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav"))
                let writer = try AssignedMicWriter(track: track, routeName: name, hostOrigin: startedHostTime)
                writers.append(writer)
                selected.append(writer)
            }
        }
        let enabledRoutes = selected
        let channelCheck = AssignedChannelCheck(assignments)
        let nominalRate = rate(device)
        if let backend {
            let close = try backend.open(device) { buffer, when in
                channelCheck.feed(buffer)
                for writer in enabledRoutes { writer.feed(buffer, at: when) }
            }
            channelChecks.append(channelCheck)
            return RouteIO(closeBackend: close, deviceID: device.id, channels: streams,
                           activeChannels: Set(assignments.map { $0.channel }), rate: nominalRate)
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // Set the physical device before preparing/starting this engine. The raw tap preserves
        // stereo input. Audio modes that replace the input graph could remap or collapse it.
        if input.auAudioUnit.deviceID != device.id { try input.auAudioUnit.setDeviceID(device.id) }
        guard input.auAudioUnit.deviceID == device.id else { throw AssignedMicError.disconnected }
        var hw = input.inputFormat(forBus: 0)
        var out = input.outputFormat(forBus: 0)
        // Reset once before installing a tap. Never trust a reset that changed the device.
        if Int(out.channelCount) != streams || hw.channelCount != out.channelCount || out.sampleRate <= 0 {
            engine.reset()
            guard input.auAudioUnit.deviceID == device.id else { throw AssignedMicError.disconnected }
            hw = input.inputFormat(forBus: 0)
            out = input.outputFormat(forBus: 0)
        }
        let nativeUSB = device.transport == kAudioDeviceTransportTypeUSB &&
            (Int(out.channelCount) != streams || Int(hw.channelCount) != streams || out.sampleRate <= 0 ||
             out.commonFormat != .pcmFormatFloat32 || (hw.sampleRate > 0 && hw.sampleRate != out.sampleRate))
        AppLog.log("assigned mic: \(name) streams \(streams) ch, hw \(hw.channelCount) ch \(Int(hw.sampleRate)) Hz, out \(out.channelCount) ch \(Int(out.sampleRate)) Hz, wants \(wanted), path=\(nativeUSB ? "HAL" : "engine")")

        var tapFormat: AVAudioFormat? = nil
        if !nativeUSB {
            if Int(out.channelCount) != streams || out.sampleRate <= 0 || out.commonFormat != .pcmFormatFloat32 {
                // Only apply an explicit format if the selected hardware corroborates it.
                // A rate difference alone can be a valid conversion; the writer resamples.
                if Int(hw.channelCount) == streams, hw.sampleRate > 0 {
                    tapFormat = AVAudioFormat(standardFormatWithSampleRate: hw.sampleRate, channels: hw.channelCount)
                }
                guard tapFormat != nil else { throw AssignedMicError.wrongFormat(name) }
            }
        }

        if nativeUSB {
            // The graph has stale or converted formats: open the same USB receiver directly,
            // without changing the system default or padding missing channels.
            let hal = try AssignedHALInput(device: device, maxChannel: required - 1) { buffer, when in
                channelCheck.feed(buffer)
                for writer in enabledRoutes { writer.feed(buffer, at: when) }
            }
            try hal.start()
            channelChecks.append(channelCheck)
            return RouteIO(hal: hal, deviceID: device.id, channels: streams, activeChannels: Set(assignments.map(\.channel)), rate: nominalRate)
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: tapFormat) { buffer, when in
            channelCheck.feed(buffer)
            for writer in enabledRoutes { writer.feed(buffer, at: when) }
        }
        engine.prepare()
        do {
            try engine.start()
            guard input.auAudioUnit.deviceID == device.id else { throw AssignedMicError.disconnected }
            let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                    object: engine, queue: .main) { _ in
                for writer in enabledRoutes { writer.noteInterruption() }
            }
            channelChecks.append(channelCheck)
            return RouteIO(engine: engine, observer: observer, deviceID: device.id, channels: streams, activeChannels: Set(assignments.map(\.channel)), rate: nominalRate)
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
    }

    var level: Float { writers.map(\.meter).max() ?? 0 }

    func takeRestoration() -> String? {
        defer { restoration = nil }
        return restoration
    }

    var lostInput: String? {
        let missed = unavailable.sorted { $0.key < $1.key }.first?.value
        if let missed { return missed + (missed.hasSuffix("channel") || missed.hasSuffix("audio") ? "." : " is not available.") }
        return writers.first(where: {
            inputs[$0.track.assignment.deviceUID]?.activeChannels.contains($0.track.assignment.channel) == true && $0.isInterrupted
        }).map { "\($0.routeName) stopped sending audio." }
    }

    var hasRoomBackup: Bool {
        writers.contains { writer in
            writer.track.assignment.isRoomBackup == true &&
            inputs[writer.track.assignment.deviceUID] != nil && !writer.isInterrupted
        }
    }

    func peakLevels() -> [String: Float] {
        Dictionary(uniqueKeysWithValues: writers.map { ($0.track.assignment.id, $0.rawPeak) })
    }

    func openingTracks() -> [(MeetingMicAssignment, [Float])] {
        writers.compactMap { writer in
            guard writer.track.assignment.suggestedRole == true,
                  writer.track.assignment.isRoomBackup != true else { return nil }
            return (writer.track.assignment, writer.voiceSample())
        }
    }

    @discardableResult
    func stop() -> [AssignedMicTrack] {
        guard directory != nil else { return [] }
        for uid in Array(inputs.keys) { disconnect(uid) }
        let now = hostTime()
        let endFrame = Int64((AVAudioTime.seconds(forHostTime: now - startedHostTime) * 16_000).rounded())
        let recorded = writers.filter { $0.everRecorded }
        var tracks = recorded.map { $0.finish(at: endFrame) }
        for writer in writers where !writer.everRecorded {
            writer.close()
            try? FileManager.default.removeItem(at: writer.track.url)
        }
        lastIssues = recorded.flatMap { writer in
            writer.track.assignment.isRoomBackup == true ? [] : writer.gapNotice
        }
        if !unavailable.isEmpty {
            lastIssues.append("Some mic channels were unavailable. Available tracks were kept.")
        }
        let mirrored = channelChecks.flatMap(\.duplicatedRoutes)
        channelChecks.removeAll()
        if !mirrored.isEmpty {
            lastIssues.append("Two or more channels carried the same signal. The combined input is kept without a speaker name. For a LARK A1, select Stereo in LarkSound and preview each channel.")
            for (a, b) in mirrored {
                guard let i = tracks.firstIndex(where: { $0.assignment.id == a }),
                      let j = tracks.firstIndex(where: { $0.assignment.id == b }) else { continue }
                tracks[i].assignment.speakerName = ""
                tracks[i].assignment.isRoomBackup = true
                try? FileManager.default.removeItem(at: tracks.remove(at: j).url)
            }
        }
        writers.removeAll()
        routes.removeAll()
        retry.removeAll()
        unavailable.removeAll()
        recovering.removeAll()
        directory = nil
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
            if let issue = recorder.lastIssues.first {
                throw NSError(domain: "Scribe.AssignedMic", code: 1, userInfo: [NSLocalizedDescriptionKey: issue])
            }
            throw AssignedMicError.wrongFormat(assignment.device.map { MicDevices.safeName($0.name) } ?? "The microphone")
        }
        return try Data(contentsOf: first.url)
    }
}

/// Core Audio HAL input with no output or shared voice-processing graph. The supplied format
/// uses the receiver's physical channel count and native rate; AUHAL converts only sample type.
private final class AssignedHALInput {
    private var unit: AudioUnit?
    private var pcm: AVAudioPCMBuffer?
    private var running = false
    private let consume: (AVAudioPCMBuffer, AVAudioTime) -> Void
    private let name: String

    init(device: MicDevice, maxChannel: Int, consume: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        self.consume = consume
        self.name = MicDevices.safeName(device.name)
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw AssignedMicError.disconnected }
        var instance: AudioUnit?
        try verify(AudioComponentInstanceNew(component, &instance), "create input")
        guard let instance else { throw AssignedMicError.disconnected }
        unit = instance
        do {
            var enable: UInt32 = 1
            var disable: UInt32 = 0
            var selected = device.id
            try verify(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input, 1, &enable, UInt32(MemoryLayout<UInt32>.size)), "enable input")
            try verify(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Output, 0, &disable, UInt32(MemoryLayout<UInt32>.size)), "disable output")
            try verify(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global, 0, &selected, UInt32(MemoryLayout<AudioDeviceID>.size)), "select receiver")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try verify(AudioUnitGetProperty(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                1, &hardware, &size), "read channel layout")
            guard hardware.mSampleRate > 0, Int(hardware.mChannelsPerFrame) > maxChannel,
                  let client = AVAudioFormat(standardFormatWithSampleRate: hardware.mSampleRate,
                                             channels: hardware.mChannelsPerFrame),
                  let pcm = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: 16_384) else {
                throw AssignedMicError.channelsMissing(name, Int(hardware.mChannelsPerFrame), maxChannel + 1)
            }
            self.pcm = pcm
            var stream = client.streamDescription.pointee
            try verify(AudioUnitSetProperty(instance, kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output, 1, &stream, size), "configure native-rate recording")
            var callback = AURenderCallbackStruct(inputProc: { context, flags, stamp, _, frames, _ in
                let pointer: UnsafeMutableRawPointer? = context
                guard let pointer else { return kAudio_ParamError }
                return Unmanaged<AssignedHALInput>.fromOpaque(pointer).takeUnretainedValue().render(flags, stamp, frames)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try verify(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_SetInputCallback,
                kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "install input callback")
            try verify(AudioUnitInitialize(instance), "initialize")
            AppLog.log("assigned mic HAL: \(name), \(hardware.mChannelsPerFrame) channels at \(Int(hardware.mSampleRate)) Hz")
        } catch {
            AudioComponentInstanceDispose(instance)
            unit = nil
            throw error
        }
    }

    func start() throws {
        guard let unit else { throw AssignedMicError.disconnected }
        try verify(AudioOutputUnitStart(unit), "start receiver")
        running = true
    }

    func stop() {
        guard let unit else { return }
        if running { AudioOutputUnitStop(unit) }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        running = false
    }

    deinit { stop() }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ timestamp: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        guard let unit, let pcm, frames <= pcm.frameCapacity else { return kAudioUnitErr_TooManyFramesToProcess }
        pcm.frameLength = frames
        let status = AudioUnitRender(unit, flags, timestamp, 1, frames, pcm.mutableAudioBufferList)
        guard status == noErr else { return status }
        let stamp = timestamp.pointee
        let time = stamp.mFlags.rawValue & 2 != 0
            ? AVAudioTime(hostTime: stamp.mHostTime) : AVAudioTime(sampleTime: 0, atRate: pcm.format.sampleRate)
        consume(pcm, time)
        return noErr
    }

    private func verify(_ result: OSStatus, _ operation: String) throws {
        guard result == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(result), userInfo: [
                NSLocalizedDescriptionKey: "Couldn't \(operation) on \(name) (\(result))."
            ])
        }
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
    private var hardFailure = false
    private var recorded = false
    private var interrupted = false
    private var gaps: [MeetingMicGap] = []
    private var opening: [Float] = []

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
    var rawPeak: Float {
        lock.lock(); defer { lock.unlock() }
        return latestPeak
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
        if k < 0 || k >= ch {
            failure = AssignedMicError.channelsMissing(routeName, ch, k + 1).localizedDescription
            return
        }
        guard f.sampleRate > 0, let samples = buffer.floatChannelData,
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
        let adjustment = MeetingMicTimeline.adjustment(cursor: cursor, hostStart: targetStart,
                                                     frameCount: Int(output.frameLength), resumed: interrupted)
        do {
            if adjustment.gap > 0 {
                try AssignedMicMix.silence(adjustment.gap, into: file)
                gaps.append(MeetingMicGap(start: Double(cursor) / 16_000,
                                         end: Double(cursor + adjustment.gap) / 16_000))
                cursor += adjustment.gap
            }
            let aligned = adjustment.frames == Int(output.frameLength) ? output :
                Self.resize(output, frames: adjustment.frames) ?? output
            try file.write(from: aligned)
            cursor += Int64(aligned.frameLength)
            recorded = true
            interrupted = false
            if track.assignment.suggestedRole == true, elapsed < 20, opening.count < 320_000,
               peak > 0.005, let p = aligned.floatChannelData?[0] {
                opening.append(contentsOf: UnsafeBufferPointer(start: p,
                    count: min(Int(aligned.frameLength), 320_000 - opening.count)))
            }
            latestPeak = peak
            monitor.feed(peak: peak, duration: Double(n) / f.sampleRate)
        } catch {
            hardFailure = true
            failure = "Couldn't save audio from \(routeName)."
        }
    }

    private static func resize(_ input: AVAudioPCMBuffer, frames: Int) -> AVAudioPCMBuffer? {
        guard frames > 1, input.frameLength > 1, let src = input.floatChannelData?[0],
              let out = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: AVAudioFrameCount(frames)),
              let dst = out.floatChannelData?[0] else { return nil }
        out.frameLength = AVAudioFrameCount(frames)
        let last = Int(input.frameLength) - 1
        let scale = Double(last) / Double(frames - 1)
        for n in 0..<frames {
            let x = Double(n) * scale
            let i = min(last, Int(x))
            dst[n] = src[i] + (src[min(last, i + 1)] - src[i]) * Float(x - Double(i))
        }
        return out
    }

    var isInterrupted: Bool {
        lock.lock(); defer { lock.unlock() }
        return failure != nil || monitor.snapshot().sinceLastBuffer > 3
    }

    var everRecorded: Bool {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    var gapNotice: [String] {
        lock.lock(); defer { lock.unlock() }
        guard !gaps.isEmpty, gaps.contains(where: { $0.end - $0.start > 0.25 }) else { return [] }
        return ["\(routeName) · channel \(track.assignment.channel + 1) had an audio gap."]
    }

    func voiceSample() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return opening
    }

    func noteInterruption() {
        lock.lock()
        if !hardFailure { failure = "\(routeName) changed or disconnected." }
        interrupted = true
        latestPeak = 0
        lock.unlock()
    }

    func prepareResume() {
        lock.lock()
        if !hardFailure { failure = nil }
        converter = nil
        monitor.reset()
        lock.unlock()
    }

    func finish(at end: Int64) -> AssignedMicTrack {
        lock.lock()
        defer { file = nil; lock.unlock() }
        if end > cursor, let file {
            if (try? AssignedMicMix.silence(end - cursor, into: file)) != nil, end - cursor > 4_000 {
                gaps.append(.init(start: Double(cursor) / 16_000, end: Double(end) / 16_000))
            }
        }
        var saved = track
        saved.gaps = gaps
        return saved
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
