import AppKit
import AVFoundation
import CoreAudio
import SwiftUI

/// Used in Settings for a saved setup and before Record for this meeting's assignments.
struct MeetingMicSetup: View {
    @Binding var assignments: [MeetingMicAssignment]
    var unavailable = false
    var stopRequested = false
    var onPreviewActivity: (Bool) -> Void = { _ in }
    var onInputCounts: ([String: Int]) -> Void = { _ in }
    @State private var devices: [MicDevice] = []
    @State private var counts: [String: Int] = [:]
    @State private var unwatch: (() -> Void)?
    @State private var previewTask: Task<Void, Never>?
    @State private var player: AVAudioPlayer?
    @State private var previewStatus = ""
    @State private var previewing = false
    @State private var meters: [String: Float] = [:]
    @State private var meterTask: Task<Void, Never>?
    @State private var profileName = ""
    @State private var activeProfile: String?
    @State private var profileStatus = ""
    @State private var profiles = MeetingMicProfile.load()

    private var suggestions: [MeetingMicAssignment] {
        var result: [MeetingMicAssignment] = []
        for device in devices {
            let count = counts[device.uid, default: 0]
            guard count > 0 else { continue }
            if device.isBuiltIn && !result.contains(where: { $0.isRoomBackup == true }) {
                result.append(.init(deviceUID: device.uid, channel: 0, speakerName: "", isRoomBackup: true))
            } else if device.isBluetooth && !result.contains(where: { $0.speakerName == "Me" }) {
                result.append(.init(deviceUID: device.uid, channel: 0, speakerName: "Me", suggestedRole: true))
            } else if device.transport == kAudioDeviceTransportTypeUSB && count > 1 {
                for channel in 0..<min(count, 4) {
                    result.append(.init(deviceUID: device.uid, channel: channel, speakerName: "Speaker \(channel + 1)",
                                        suggestedRole: true))
                }
            }
        }
        return Array(result.filter { suggestion in !assignments.contains { $0.id == suggestion.id } }
            .prefix(max(0, 8 - assignments.count)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add each microphone or receiver channel, then use Listen to check who it picks up.")
                .font(.nightBody).foregroundStyle(Night.text2)
            if !suggestions.isEmpty {
                HStack(alignment: .top) {
                    Text("Suggested: " + suggestions.map {
                        $0.isRoomBackup == true ? "Room backup" : $0.speakerName
                    }.joined(separator: ", "))
                    .font(.nightMeta).foregroundStyle(Night.text2)
                    Spacer()
                    Button("Accept") { assignments += suggestions }
                        .disabled(unavailable || previewing)
                }
            }
            HStack {
                TextField("Setup name", text: $profileName)
                    .textFieldStyle(.roundedBorder)
                Button("Save setup") { saveProfile() }
                    .disabled(assignments.isEmpty || unavailable || profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Menu("Saved setups") {
                    if profiles.isEmpty { Text("No saved setups") }
                    ForEach(profiles) { profile in
                        Button(profile.name) { useProfile(profile) }
                    }
                }
                .disabled(unavailable || previewing)
            }
            if let activeProfile, profiles.first(where: { $0.name == activeProfile })?.routes == assignments {
                Text("Active setup: \(activeProfile)").font(.nightMeta).foregroundStyle(Night.text2)
            } else if !profileStatus.isEmpty {
                Text(profileStatus).font(.nightMeta).foregroundStyle(Night.text2)
            }
            if assignments.isEmpty {
                Text("No assigned inputs. Scribe uses your usual microphone and detects speakers as before.")
                    .font(.nightSecondary).foregroundStyle(Night.text2)
            }
            ForEach($assignments) { $assignment in
                let device = devices.first { $0.uid == assignment.deviceUID }
                let channels = counts[assignment.deviceUID, default: 0]
                let canListen = device != nil && assignment.channel >= 0 && assignment.channel < channels
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text(device?.name ?? "Disconnected microphone").font(.nightBody)
                        if device != nil {
                            Text("Channel \(assignment.channel + 1) · \(channelCount(channels))")
                                .font(.nightMeta).foregroundStyle(Night.text2)
                        }
                        Spacer()
                        Button("Listen") { listen(assignment) }
                            .disabled(unavailable || previewing || !canListen)
                        Button(role: .destructive) {
                            let id = assignment.id
                            assignments.removeAll { $0.id == id }
                        } label: {
                            Image(systemName: "minus.circle").accessibilityLabel("Remove input")
                        }
                        .disabled(unavailable || previewing)
                    }
                    if device == nil {
                        Text("This microphone is disconnected. You can still start recording.")
                            .foregroundStyle(Night.warn).font(.nightMeta)
                    } else if !canListen {
                        Text("This channel is unavailable. For LARK A1, select Stereo in LarkSound and refresh the inputs.")
                            .foregroundStyle(Night.warn).font(.nightMeta)
                    }
                    if let device, device.isBluetooth {
                        Text("Using these as a mic lowers their sound quality. Use them for listening and the Mac mic for recording?")
                            .font(.nightMeta).foregroundStyle(Night.warn)
                        if let room = devices.first(where: { $0.isBuiltIn && counts[$0.uid, default: 0] > 0 }) {
                            Button("Use Mac mic; keep earbuds for listening") {
                                let uid = device.uid
                                assignments.removeAll { $0.deviceUID == uid }
                                if !assignments.contains(where: { $0.deviceUID == room.uid && $0.channel == 0 }) {
                                    assignments.append(.init(deviceUID: room.uid, channel: 0, speakerName: "", isRoomBackup: true))
                                }
                            }.disabled(unavailable || previewing)
                        } else {
                            Text("No built-in mic is available. You can choose another connected input.")
                                .font(.nightMeta).foregroundStyle(Night.text2)
                        }
                    }
                    if let peak = meters[assignment.id] {
                        ProgressView(value: Double(peak)).accessibilityLabel("Microphone level")
                        if peak >= 0.98 { Text("Clipping: lower this mic’s gain.").font(.nightMeta).foregroundStyle(Night.warn) }
                    }
                    TextField("Speaker name (blank = room backup)", text: Binding(
                        get: { assignment.speakerName },
                        set: { newName in
                            assignment.speakerName = newName
                            assignment.suggestedRole = nil
                            assignment.isRoomBackup = newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? true : nil
                        }
                    ))
                        .accessibilityLabel("Speaker name for \(device?.name ?? "disconnected microphone"), channel \(assignment.channel + 1)")
                        .textFieldStyle(.roundedBorder)
                        .disabled(unavailable)
                }
                .padding(10)
                .background(Night.raised, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Menu("Add microphone") {
                    ForEach(devices) { device in
                        let channels = counts[device.uid, default: 0]
                        ForEach(0..<channels, id: \.self) { channel in
                            let input = MeetingMicAssignment(deviceUID: device.uid, channel: channel, speakerName: "")
                            let title = "\(device.name) · Channel \(channel + 1) of \(channels)"
                            Button(title) { assignments.append(input) }
                                .disabled(assignments.contains { $0.id == input.id })
                        }
                    }
                    if devices.isEmpty { Text("No connected microphones") }
                }
                .disabled(unavailable || previewing || assignments.count >= 8)
                Button("Refresh inputs") { refreshInputs() }.disabled(previewing)
                Spacer()
            }
            if !devices.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(devices) { device in
                        Text("\(device.name): \(channelCount(counts[device.uid, default: 0]))")
                            .font(.nightMeta).foregroundStyle(Night.text2)
                    }
                }
                .accessibilityLabel("Connected microphone channel counts")
            }
            if !assignments.isEmpty {
                HStack {
                    Button("Check levels") { checkInputs(matchName: false) }
                    Button("Say your name") { checkInputs(matchName: true) }
                }.disabled(unavailable || previewing || stopRequested)
            }
            if !previewStatus.isEmpty {
                HStack {
                    Text(previewStatus).font(.nightMeta).foregroundStyle(Night.text2)
                    if previewTask != nil || player != nil || meterTask != nil {
                        Button("Stop preview") { stopPreview() }
                    }
                }
            }
            Divider()
            Text("Microphone modes").font(.nightSmallStrong)
            Text("Assigned inputs use their original channels. Apple’s Standard, Voice Isolation, and Wide Spectrum are system Mic Modes, not switches Scribe can set per microphone. If macOS offers Mic Mode for your active route, choose it from the menu bar.")
                .font(.nightSecondary).foregroundStyle(Night.text2)
            Button("Mac Mic Mode help") {
                if let url = URL(string: "https://support.apple.com/en-gb/guide/mac-help/mchle82b42f0/mac") {
                    NSWorkspace.shared.open(url)
                }
            }
            Text("For a LARK A1 pair, set the receiver to Stereo and listen to each channel. A blank name records a room backup without adding another voice to the transcript.")
                .font(.nightMeta).foregroundStyle(Night.text2)
        }
        .onAppear {
            refreshInputs()
            unwatch = MicDevices.watchRoutes(.main) {
                MainActor.assumeIsolated { refreshInputs() }
            }
        }
        .onDisappear {
            unwatch?()
            unwatch = nil
            stopPreview()
        }
        .onChange(of: unavailable || stopRequested) { _, on in if on { stopPreview() } }
    }

    private func refreshInputs() {
        let connected = MicDevices.inputs()
        let layout = Dictionary(connected.map { ($0.uid, MicDevices.inputChannels($0.id)) },
                                uniquingKeysWith: { first, _ in first })
        devices = connected
        counts = layout
        onInputCounts(layout)
        // An existing manual or edited configuration always wins.
        if assignments.isEmpty, let profile = profiles.first(where: {
            $0.devices == MeetingMicProfile.fingerprint(connected, counts: layout)
        }) { useProfile(profile) }
    }

    private func saveProfile() {
        let name = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !assignments.isEmpty else { return }
        profiles.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        profiles.insert(.init(name: name, devices: MeetingMicProfile.fingerprint(devices, counts: counts),
                              routes: assignments), at: 0)
        MeetingMicProfile.save(profiles)
        activeProfile = name
        profileStatus = ""
    }

    private func useProfile(_ profile: MeetingMicProfile) {
        assignments = profile.routes
        activeProfile = profile.name
        profileName = profile.name
        profileStatus = ""
    }

    private func checkInputs(matchName: Bool) {
        stopPreview()
        let input = assignments.filter { counts[$0.deviceUID, default: 0] > $0.channel }.map {
            var route = $0
            route.suggestedRole = matchName
            return route
        }
        guard !input.isEmpty else {
            previewStatus = "No selected microphones are connected."
            return
        }
        previewing = true
        previewStatus = matchName ? "Say your name into the mic you’re using." : "Speak normally to check levels."
        meterTask = Task { @MainActor in
            guard await Recorder.requestPermission(), !Task.isCancelled else {
                if !Task.isCancelled { previewStatus = "Allow microphone access to run this check."; meterTask = nil; previewing = false }
                return
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Scribe-LevelCheck-\(UUID().uuidString)")
            let capture = AssignedMicCapture()
            defer {
                capture.stop()
                try? FileManager.default.removeItem(at: folder)
                if !Task.isCancelled { meterTask = nil; previewing = false }
            }
            do {
                try capture.start(input, directory: folder, allowMissing: true)
                for _ in 0..<36 {
                    try await Task.sleep(nanoseconds: 125_000_000)
                    meters = capture.peakLevels()
                }
                let voices = capture.openingTracks()
                capture.stop()
                if matchName {
                    if AppModel.shared.store.people.isEmpty {
                        previewStatus = "No saved voices yet. Add a voice to verify the speaker."
                    } else {
                        let mapped = await MeetingMicVoiceMap.resolve(voices, people: AppModel.shared.store.people)
                        try Task.checkCancellation()
                        let matches = input.compactMap { route in
                            mapped[route.id].map { "Channel \(route.channel + 1): \($0)" }
                        }
                        previewStatus = matches.isEmpty ? "No confident voice match. Your mic labels did not change." : matches.joined(separator: " · ")
                    }
                } else {
                    previewStatus = meters.isEmpty ? "No signal received." : "Level check finished."
                }
            } catch is CancellationError {
            } catch {
                previewStatus = "Couldn’t check levels: \(error.localizedDescription)"
            }
        }
    }

    private func channelCount(_ count: Int) -> String {
        "\(count) input channel\(count == 1 ? "" : "s")"
    }

    private func listen(_ input: MeetingMicAssignment) {
        stopPreview()
        previewStatus = "Talk into this microphone for three seconds."
        previewing = true
        onPreviewActivity(true)
        previewTask = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    previewing = false
                    previewTask = nil
                    onPreviewActivity(false)
                }
            }
            do {
                guard await Recorder.requestPermission() else {
                    previewStatus = "Allow Scribe under System Settings › Privacy & Security › Microphone."
                    return
                }
                try Task.checkCancellation()
                let clip = try await AssignedMicCapture.preview(input)
                try Task.checkCancellation()
                let sample = try AVAudioPlayer(data: clip)
                sample.volume = 0.65
                guard sample.play() else { throw CocoaError(.fileReadUnknown) }
                player = sample
                previewStatus = "Playing the preview. It isn’t saved with your meeting."
            } catch is CancellationError {
                return
            } catch {
                previewStatus = error.localizedDescription
            }
        }
    }

    private func stopPreview() {
        meterTask?.cancel()
        meterTask = nil
        meters = [:]
        previewTask?.cancel()
        previewTask = nil
        player?.stop()
        player = nil
        previewing = false
        onPreviewActivity(false)
    }
}

struct MeetingMicPreflight: View {
    @Environment(\.dismiss) private var dismiss
    @State var inputs: [MeetingMicAssignment]
    let start: ([MeetingMicAssignment]) -> Void
    @State private var starting = false
    @State private var previewCapturing = false
    @State private var inputCounts: [String: Int] = [:]
    @State private var includeSystem = UserDefaults.standard.object(forKey: "meetingSystemAudio") as? Bool ?? true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Before you record").font(.pageTitle)
            Text("Check who is using each microphone and let everyone know you’re recording.")
                .font(.nightBody).foregroundStyle(Night.text2)
            ScrollView {
                MeetingMicSetup(assignments: $inputs, stopRequested: starting,
                                onPreviewActivity: { previewCapturing = $0 },
                                onInputCounts: { inputCounts = $0 })
                    .padding(.trailing, 12)
            }
            Toggle("Also record the Mac’s sound", isOn: $includeSystem)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if !inputs.isEmpty {
                    Button("Use usual mic instead") {
                        begin([])
                    }.disabled(previewCapturing || starting)
                }
                Button("Start Recording") {
                    begin(inputs)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(previewCapturing || starting)
            }
        }
        .padding(24)
        .frame(width: 590, height: 520)
        .background(Night.canvas)
    }

    private func begin(_ selected: [MeetingMicAssignment]) {
        guard !starting else { return }
        starting = true
        // Yield so the child view cancels an in-progress preview before opening real inputs.
        Task { @MainActor in
            await Task.yield()
            UserDefaults.standard.set(includeSystem, forKey: "meetingSystemAudio")
            dismiss()
            let model = AppModel.shared
            if !selected.isEmpty, !model.savedMeetingMics.isEmpty {
                let selectedByID = Dictionary(selected.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                model.savedMeetingMics = model.savedMeetingMics.map { selectedByID[$0.id] ?? $0 }
            }
            start(selected)
        }
    }

}

private struct MeetingMicProfile: Codable, Identifiable {
    var id: String { name }
    let name: String
    let devices: [String]
    let routes: [MeetingMicAssignment]
    private static let key = "meetingMicSetups093"

    static func fingerprint(_ devices: [MicDevice], counts: [String: Int]) -> [String] {
        devices.map { "\($0.uid):\(counts[$0.uid, default: 0])" }.sorted()
    }

    static func load() -> [Self] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    static func save(_ profiles: [Self]) {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: key) }
    }
}
