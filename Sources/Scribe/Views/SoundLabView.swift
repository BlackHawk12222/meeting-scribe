// SoundLabView.swift
// Settings › Learning › Sound lab: one main voice, a slider for each background sound, and what
// Scribe makes of the mix. The recording stays in memory and is gone when the window closes.

import AVFoundation
import SwiftUI

@MainActor
final class SoundLabModel: ObservableObject {
    /// 0 = off, 1 = louder than the voice.
    @Published var amount: [SceneSound: Double] = [:]
    @Published var echo = 0.0
    @Published var isRecording = false
    @Published var level: Float = 0
    @Published var ownVoice = false
    @Published var busy = false
    @Published var playing: Which?
    @Published var message = ""
    @Published var result: Result?

    enum Which { case mixed, cleaned }
    struct Result {
        var heard: String
        var plain: String
        var cleaned: String? = nil
        var before: Double
        var after: Double? = nil
    }

    private var voice: [Float] = []
    private var cleaned: (recipe: SceneMixer.Recipe, sound: [Float])?
    private let mic = MicCapture()
    private var player: AVAudioPlayer?
    private var stopWork: Task<Void, Never>?
    static let seconds = 12

    func loadSample() {
        guard voice.isEmpty, let url = Bundle.main.url(forResource: "dictation_sample", withExtension: "wav") else { return }
        voice = Array(((try? SpeechEngine.loadSamples(url)) ?? []).prefix(Self.seconds * SceneMixer.rate))
    }

    var recipe: SceneMixer.Recipe {
        var r = SceneMixer.Recipe()
        for (s, a) in amount where a > 0.01 { r.voiceAboveDB[s] = Self.db(a) }
        r.echo = echo > 0.01 ? Float(0.3 + 1.1 * echo) : 0
        return r
    }
    /// The slider as "voice above the sound": just audible (24 dB) to louder than you (-6 dB).
    static func db(_ amount: Double) -> Float { Float(24 - 30 * amount) }

    func changed() { result = nil; stopPlaying() }

    private func mixed(_ r: SceneMixer.Recipe) async -> [Float] {
        let v = voice
        return await Task.detached(priority: .userInitiated) { SceneMixer.mix(v, r, seed: 7) }.value
    }

    // MARK: Your voice

    func toggleRecording() {
        if isRecording { stopRecording() } else { Task { await startRecording() } }
    }

    private func startRecording() async {
        stopPlaying()
        guard await Recorder.requestPermission() else {
            message = "Scribe needs the microphone (System Settings › Privacy & Security › Microphone)."
            return
        }
        mic.onLevel = { [weak self] l in self?.level = l }
        do {
            try mic.start()
            isRecording = true
            message = ""
            result = nil
            stopWork = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.seconds) * 1_000_000_000)
                if !Task.isCancelled { self?.stopRecording() }
            }
        } catch { message = "Mic error: \(error.localizedDescription)" }
    }

    private func stopRecording() {
        guard isRecording else { return }
        stopWork?.cancel()
        let s = mic.stop()
        isRecording = false
        level = 0
        guard s.count > 2 * SceneMixer.rate else { message = "That was too short. Say one or two sentences."; return }
        voice = Array(s.prefix(Self.seconds * SceneMixer.rate))
        ownVoice = true
        cleaned = nil
    }

    // MARK: Listen

    func play(_ which: Which) {
        if playing == which { stopPlaying(); return }
        stopPlaying()
        let r = recipe
        Task {
            var x = await mixed(r)
            if which == .cleaned, let c = cleaned, c.recipe == r { x = c.sound }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-lab-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            guard CorrectionStore.writeWAV(x, to: url), let d = try? Data(contentsOf: url), let p = try? AVAudioPlayer(data: d) else { return }
            player = p
            playing = which
            p.play()
            while p.isPlaying, player === p { try? await Task.sleep(nanoseconds: 100_000_000) }
            if player === p { playing = nil; player = nil }
        }
    }

    func stopPlaying() { player?.stop(); player = nil; playing = nil }

    // MARK: Try it

    func run() async {
        guard !busy, !voice.isEmpty, let chorus = ChorusHost.ready else { return }
        busy = true
        defer { busy = false }
        message = ""
        let r = recipe, v = voice, x = await mixed(r)
        do {
            let truth = try await SpeechEngine.shared.readForPractice(v)
            let plain = try await SpeechEngine.shared.readForPractice(x)
            let seen = await chorus.inspect(x)
            let m = seen.member.flatMap { ChorusMember(rawValue: $0) }
            var out = Result(heard: m.map { "Chorus hears: \($0.title), \(Int((seen.sure * 100).rounded()))% sure" } ?? "",
                             plain: plain, before: VoiceScoring.score(reference: truth, hypothesis: plain).wer)
            if seen.strength > 0 {
                let text = try await SpeechEngine.shared.readForPractice(seen.cleaned)
                out.cleaned = text
                out.after = VoiceScoring.score(reference: truth, hypothesis: text).wer
                cleaned = (r, seen.cleaned)
            }
            result = out
        } catch { message = "Scribe is busy or still loading. Try again in a moment." }
    }

    var canPlayCleaned: Bool { cleaned?.recipe == recipe }

    func close() {
        stopWork?.cancel()
        if isRecording { _ = mic.stop(); isRecording = false }
        stopPlaying()
        voice = []; cleaned = nil
    }
}

struct SoundLabView: View {
    @StateObject private var model = SoundLabModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Sound lab").font(.nightTitle)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Main voice").font(.nightHeadline)
                    Text(model.isRecording ? "Say one or two sentences" : model.ownVoice ? "Your recording" : "A sample voice")
                        .font(.nightMeta).foregroundStyle(Night.text3)
                }
                Spacer()
                if model.isRecording { CapsuleProgress(fraction: Double(model.level), count: 16, dot: 6, spacing: 2) }
                Button(model.isRecording ? "Stop" : "Record my voice") { model.toggleRecording() }.buttonStyle(.nightSecondary).disabled(model.busy)
            }
            .padding(14)
            .background(NightCardBackground(radius: 14))

            VStack(spacing: 10) {
                ForEach(SceneSound.allCases) { s in
                    slider(s.title, s.icon, Binding(get: { model.amount[s] ?? 0 }, set: { model.amount[s] = $0; model.changed() }))
                }
                slider("Echo", "building.columns", Binding(get: { model.echo }, set: { model.echo = $0; model.changed() }))
            }

            HStack(spacing: 10) {
                Button(model.playing == .mixed ? "Stop" : "Listen") { model.play(.mixed) }.buttonStyle(.nightSecondary)
                if model.canPlayCleaned {
                    Button(model.playing == .cleaned ? "Stop" : "Listen cleaned") { model.play(.cleaned) }.buttonStyle(.nightSecondary)
                }
                Spacer()
                if model.busy { CapsuleSpinner() }
                Button("See what Scribe writes") { Task { await model.run() } }.buttonStyle(.nightPrimary).disabled(model.busy)
            }
            .disabled(model.isRecording)

            if let r = model.result {
                VStack(alignment: .leading, spacing: 10) {
                    if !r.heard.isEmpty { Text(r.heard).font(.nightHeadline) }
                    line("As recorded", r.plain, r.before)
                    if let c = r.cleaned, let a = r.after { line("With Chorus", c, a) }
                    else { Text("No cleaning needed here.").font(.nightMeta).foregroundStyle(Night.text3) }
                }
            }
            if !model.message.isEmpty { Text(model.message).font(.nightMeta).foregroundStyle(Night.warn) }
            Spacer(minLength: 0)
            HStack {
                Text("The recording stays in memory and is gone when you close this.").font(.nightMeta).foregroundStyle(Night.text3)
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(.nightSecondary).keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(minWidth: 560, minHeight: 620)
        .foregroundStyle(Night.text)
        .background(Night.raised)
        .onAppear { model.loadSample() }
        .onDisappear { model.close() }
    }

    private func slider(_ title: String, _ icon: String, _ value: Binding<Double>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.nightIcon()).foregroundStyle(Night.accent).frame(width: 22)
            Text(title).font(.nightBody).frame(width: 110, alignment: .leading)
            Slider(value: value, in: 0...1).tint(Night.accent).accessibilityLabel(title)
            Text(value.wrappedValue <= 0.01 ? "Off" : "\(Int((value.wrappedValue * 100).rounded()))")
                .font(.nightMeta).foregroundStyle(Night.text3).monospacedDigit().frame(width: 30, alignment: .trailing)
        }
        .disabled(model.isRecording || model.busy)
    }

    private func line(_ title: String, _ text: String, _ wrong: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(title) · \(Int((wrong * 100).rounded()))% wrong words").font(.nightMeta).foregroundStyle(Night.text3).monospacedDigit()
            Text(text.isEmpty ? "(nothing)" : text).font(.nightReading).fixedSize(horizontal: false, vertical: true)
        }
    }
}
