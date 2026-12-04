import AppKit
import AVFoundation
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add each microphone or receiver channel, then use Listen to check who it picks up.")
                .font(.nightBody).foregroundStyle(Night.text2)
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
                        Text("Reconnect this input or remove it before recording.")
                            .foregroundStyle(Night.warn).font(.nightMeta)
                    } else if !canListen {
                        Text("This channel is no longer available. For LARK A1, select Stereo in LarkSound and refresh, or remove this assignment.")
                            .foregroundStyle(Night.warn).font(.nightMeta)
                    }
                    TextField("Speaker name (blank = room backup)", text: $assignment.speakerName)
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
            if !previewStatus.isEmpty {
                HStack {
                    Text(previewStatus).font(.nightMeta).foregroundStyle(Night.text2)
                    if previewTask != nil || player != nil {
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

    private var canStart: Bool {
        inputs.isEmpty || (
            inputs.contains { !$0.speakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && inputs.allSatisfy { $0.channel >= 0 && $0.channel < inputCounts[$0.deviceUID, default: 0] }
        )
    }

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
                .disabled(!canStart || previewCapturing || starting)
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
            start(selected)
        }
    }

}
