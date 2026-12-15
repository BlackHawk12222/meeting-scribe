import AVFoundation
import CoreAudio
import Foundation

/// Same seam as SelfTest082: feed the real capture and WAV writer without a physical microphone.
@MainActor
private final class FakeMeetingMicBackend: AssignedMicInputBackend {
    struct Device {
        var mic: MicDevice
        var channels: Int
        var rate: Double
    }
    private var connected: [String: Device] = [:]
    private var taps: [String: (AVAudioPCMBuffer, AVAudioTime) -> Void] = [:]
    private(set) var opened: [String: Int] = [:]
    private(set) var closed: [String: Int] = [:]
    var seconds = 0.0

    func attach(_ id: AudioDeviceID, _ uid: String, _ transport: UInt32, channels: Int = 1, rate: Double = 16_000) {
        connected[uid] = .init(mic: .init(id: id, uid: uid, name: uid, transport: transport),
                               channels: channels, rate: rate)
    }
    func unplug(_ uid: String) { connected.removeValue(forKey: uid) }
    func devices() -> [MicDevice] { connected.values.map { $0.mic } }
    func channels(_ device: MicDevice) -> Int { connected[device.uid]?.channels ?? 0 }
    func rate(_ device: MicDevice) -> Double? { connected[device.uid]?.rate }
    func uptime() -> Double { 100 + seconds }
    func hostTime() -> UInt64 { AVAudioTime.hostTime(forSeconds: 1_000 + seconds) }

    func open(_ device: MicDevice, consume: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) throws -> () -> Void {
        let uid = device.uid
        guard connected[uid] != nil, taps[uid] == nil else { throw AssignedMicError.disconnected }
        taps[uid] = consume
        opened[uid, default: 0] += 1
        return { [weak self] in
            guard let self else { return }
            self.taps.removeValue(forKey: uid)
            self.closed[uid, default: 0] += 1
        }
    }

    /// Each packet has exactly 100 ms of per-channel samples.
    func emit(_ uid: String, at time: Double, amplitudes: [Float]) {
        guard let device = connected[uid], let tap = taps[uid],
              let format = AVAudioFormat(standardFormatWithSampleRate: device.rate,
                                         channels: AVAudioChannelCount(device.channels)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(device.rate / 10)),
              let data = buffer.floatChannelData else { return }
        buffer.frameLength = buffer.frameCapacity
        for c in 0..<device.channels {
            let amp = amplitudes.indices.contains(c) ? amplitudes[c] : 0
            for n in 0..<Int(buffer.frameLength) {
                data[c][n] = amp * sin(Float(n) * (0.10 + 0.07 * Float(c)))
            }
        }
        seconds = time
        tap(buffer, AVAudioTime(hostTime: hostTime()))
    }
}

@MainActor
enum SelfTest093 {
    private static let room = "fake-room"
    private static let usb = "fake-wireless"
    private static let bt = "fake-headset"

    private static func withCapture(_ body: (FakeMeetingMicBackend, AssignedMicCapture, URL) throws -> Bool) -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Scribe-MicRecovery-Test-\(UUID().uuidString)")
        let fake = FakeMeetingMicBackend()
        let capture = AssignedMicCapture(backend: fake)
        defer { capture.stop(); try? FileManager.default.removeItem(at: folder) }
        do { return try body(fake, capture, folder) }
        catch {
            print("v093 fake capture error: \(error.localizedDescription)")
            return false
        }
    }

    private static func route(_ id: String, _ channel: Int = 0) -> MeetingMicAssignment {
        .init(deviceUID: id, channel: channel, speakerName: "Sample \(channel + 1)")
    }

    private static func read(_ track: AssignedMicTrack) throws -> [Float] {
        let file = try AVAudioFile(forReading: track.url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: buffer)
        guard let ptr = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
    }

    private static func peak(_ signal: [Float], _ a: Int, _ b: Int) -> Float {
        guard signal.count >= b else { return -1 }
        return signal[a..<b].map { abs($0) }.max() ?? -1
    }

    private static func missingAtStart() -> Bool {
        withCapture { fake, recorder, folder in
            fake.attach(1, room, kAudioDeviceTransportTypeBuiltIn)
            try recorder.start([route(usb)], directory: folder, allowMissing: true)
            fake.emit(room, at: 0, amplitudes: [0.3])
            let continues = recorder.hasRoomBackup && recorder.lostInput != nil
            fake.seconds = 0.1
            let tracks = recorder.stop()
            guard let backup = tracks.first, tracks.count == 1 else { return false }
            let samples = try read(backup)
            return continues && backup.assignment.isRoomBackup == true && peak(samples, 80, 800) > 0.1
        }
    }

    private static func reconnectSameTrack() -> Bool {
        withCapture { fake, recorder, folder in
            fake.attach(1, room, kAudioDeviceTransportTypeBuiltIn)
            fake.attach(2, usb, kAudioDeviceTransportTypeUSB)
            let assigned = route(usb)
            try recorder.start([assigned], directory: folder, allowMissing: true)
            fake.emit(room, at: 0, amplitudes: [0.15])
            fake.emit(usb, at: 0, amplitudes: [0.4])
            fake.unplug(usb)
            fake.seconds = 1
            recorder.maintain()
            let stayedUp = recorder.hasRoomBackup && recorder.lostInput != nil
            fake.emit(room, at: 1, amplitudes: [0.2])
            fake.attach(3, usb, kAudioDeviceTransportTypeUSB) // same UID, new Core Audio ID
            fake.seconds = 2
            recorder.maintain()
            fake.emit(room, at: 2, amplitudes: [0.15])
            fake.emit(usb, at: 2, amplitudes: [0.3])
            fake.seconds = 2.8
            recorder.maintain()
            let recovered = recorder.takeRestoration()?.contains(usb) == true
            let tracks = recorder.stop()
            let dedicated = tracks.filter { $0.assignment.id == assigned.id }
            guard dedicated.count == 1, let wireless = dedicated.first,
                  let backup = tracks.first(where: { $0.assignment.isRoomBackup == true }) else { return false }
            let namedAudio = try read(wireless)
            let roomAudio = try read(backup)
            let actualGap = wireless.gaps.contains { $0.contains(1.02) }
            let coverage = MeetingMicRoomCoverage.keepsWord(at: 1.02, assignedTrackGaps: wireless.gaps) &&
                !MeetingMicRoomCoverage.keepsWord(at: 2.02, assignedTrackGaps: wireless.gaps)
            return stayedUp && recovered && fake.opened[usb] == 2 && fake.opened[room] == 1 &&
                actualGap && coverage && peak(namedAudio, 80, 800) > 0.2 &&
                peak(namedAudio, 16_160, 16_800) == 0 && peak(roomAudio, 16_160, 16_800) > 0.1 &&
                peak(namedAudio, 32_160, 32_800) > 0.15
        }
    }

    private static func changedBluetoothFormat() -> Bool {
        withCapture { fake, recorder, folder in
            fake.attach(1, room, kAudioDeviceTransportTypeBuiltIn)
            fake.attach(2, bt, kAudioDeviceTransportTypeBluetooth, channels: 2, rate: 48_000)
            try recorder.start([route(bt)], directory: folder, allowMissing: true)
            fake.emit(bt, at: 0, amplitudes: [0.4, 0.1])
            fake.emit(room, at: 0, amplitudes: [0.2])
            fake.attach(2, bt, kAudioDeviceTransportTypeBluetooth, channels: 1, rate: 16_000)
            fake.seconds = 1
            recorder.maintain()
            fake.emit(bt, at: 1, amplitudes: [0.25])
            fake.emit(room, at: 1, amplitudes: [0.2])
            fake.seconds = 1.1
            let tracks = recorder.stop()
            guard let headset = tracks.first(where: { $0.assignment.deviceUID == bt }) else { return false }
            let audio = try read(headset)
            return tracks.count == 2 && fake.opened[bt] == 2 && fake.opened[room] == 1 &&
                fake.closed[bt] == 2 && peak(audio, 100, 700) > 0.2 &&
                peak(audio, 4000, 8000) == 0 && peak(audio, 16_160, 16_800) > 0.15
        }
    }

    private static func retryCap() -> Bool {
        withCapture { fake, recorder, folder in
            fake.attach(1, room, kAudioDeviceTransportTypeBuiltIn)
            fake.attach(2, bt, kAudioDeviceTransportTypeBluetooth)
            try recorder.start([route(bt)], directory: folder, allowMissing: true)
            for n in 1...4 {
                let time = Double(n * 4)
                let nextRate = n.isMultiple(of: 2) ? 16_000.0 : 48_000.0
                fake.attach(2, bt, kAudioDeviceTransportTypeBluetooth, rate: nextRate)
                fake.emit(room, at: time, amplitudes: [0.2])
                recorder.maintain()
            }
            return fake.opened[bt] == 4 && fake.closed[bt] == 4 &&
                fake.opened[room] == 1 && recorder.hasRoomBackup && recorder.lostInput != nil
        }
    }

    private static func bleed() -> Bool {
        withCapture { fake, recorder, folder in
            fake.attach(2, usb, kAudioDeviceTransportTypeUSB, channels: 2)
            try recorder.start([route(usb), route(usb, 1)], directory: folder)
            fake.emit(usb, at: 0, amplitudes: [0.7, 0.18])
            fake.seconds = 0.1
            let tracks = recorder.stop()
            guard let first = tracks.first(where: { $0.assignment.channel == 0 }),
                  let second = tracks.first(where: { $0.assignment.channel == 1 }) else { return false }
            let a = try peak(read(first), 100, 800)
            let b = try peak(read(second), 100, 800)
            guard a > b, b > 0 else { return false }
            // Recorded samples provide relative strength; transcript tokens are deterministic fixtures.
            let words: [MeetingMicWords.Candidate] = [
                .init(start: 0, end: 0.1, text: "Build", route: 0, strength: a, fromRoom: false),
                .init(start: 0.01, end: 0.11, text: "build!", route: 1, strength: b, fromRoom: false),
                .init(start: 0.012, end: 0.1, text: "Friday", route: 1, strength: b, fromRoom: false),
                .init(start: 1.01, end: 1.1, text: "Build", route: 2, strength: 0.2, fromRoom: true)
            ]
            return MeetingMicWords.keep(words) == [0, 2, 3]
        }
    }

    private static func swappedTransmitters() -> Bool {
        // Replay two channels' expected embeddings using the real scoring, assignment and Undo state.
        var a = Person(name: "Speaker A")
        var b = Person(name: "Speaker B")
        a.samples = [.init(vector: [1, 0], meetingID: nil, clusterKey: nil, addedAt: Date())]
        b.samples = [.init(vector: [0, 1], meetingID: nil, clusterKey: nil, addedAt: Date())]
        let people = [a, b]
        guard let ch0 = MeetingMicVoiceMap.best([0, 1], people: people),
              let ch1 = MeetingMicVoiceMap.best([1, 0], people: people) else { return false }
        let original = ["ch0": a.name, "ch1": b.name]
        let labels = MeetingMicVoiceMap.uniqueLabels([("ch0", ch0.0, ch0.1), ("ch1", ch1.0, ch1.1)])
        var undo = MeetingMicLabels()
        undo.apply(original: original, matches: labels)
        let correctlySwapped = undo.current == ["ch0": b.name, "ch1": a.name]
        undo.undo()
        return correctlySwapped && undo.current == original &&
            MeetingMicVoiceMap.best([0.707, 0.707], people: people) == nil
    }

    private static func syntheticDriftMilliseconds(ppm: Double) -> Double {
        var cursor: Int64 = 0, start: Int64 = 0, cursorBeforeBuffer: Int64 = 0
        // 36,000 fake 100 ms callbacks at ±250 ppm. Count frames instead of writing gigabytes.
        for tick in 0..<36_000 {
            start = Int64((Double(tick * 1_600) * (1 + ppm / 1_000_000)).rounded())
            cursorBeforeBuffer = cursor
            let a = MeetingMicTimeline.adjustment(cursor: cursor, hostStart: start, frameCount: 1_600, resumed: false)
            cursor += Int64(a.frames) + a.gap
        }
        return Double(abs(cursorBeforeBuffer - start)) / 16
    }

    static func run() -> ([String: Bool], [String]) {
        let positive = syntheticDriftMilliseconds(ppm: 250)
        let negative = syntheticDriftMilliseconds(ppm: -250)
        let checks = [
            "missing_mic_start": missingAtStart(),
            "same_track_reconnect_silence_and_room_coverage": reconnectSameTrack(),
            "bluetooth_format_change": changedBluetoothFormat(),
            "format_change_retry_cap": retryCap(),
            "swapped_transmitters_and_undo": swappedTransmitters(),
            "bleed_keeps_distinct_words": bleed(),
            "one_hour_drift_under_50ms": positive < 50 && negative < 50,
            "available_stereo_channel_in_mono_mode": MeetingMicRoutePlanner.available([0, 1], count: 1, toleratesMissing: true) == [0] &&
                MeetingMicRoutePlanner.available([0, 1], count: 1, toleratesMissing: false).isEmpty
        ]
        print("v093 simulated one-hour drift: \(String(format: "%.2f", positive)) ms (+250 ppm), \(String(format: "%.2f", negative)) ms (-250 ppm)")
        let failures = checks.keys.sorted().filter { checks[$0] != true }.map { "v093 \($0)" }
        for key in checks.keys.sorted() { print("v093 \(key): \(checks[key] == true ? "PASS" : "FAIL")") }
        return (checks, failures)
    }
}
