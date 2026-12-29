// ChorusView.swift
// Settings › Learning, the Chorus part: the head model and its members, what practice on your voice
// has shown, and the microphones it knows. Every number is counted on this Mac; before the first
// practice run a member shows what was measured before shipping, and says so.

import SwiftUI

@MainActor
final class ChorusModel: ObservableObject {
    @Published var state = ChorusState()
    @Published var shipped: [String: ChorusTally] = [:]
    @Published var loaded = false
    /// `Scribe --snapshot` only: invented numbers to show instead of yours.
    static var sample: (state: ChorusState, shipped: [String: ChorusTally])?

    func reload() {
        if let s = Self.sample { (state, shipped, loaded) = (s.state, s.shipped, true); return }
        Task {
            guard let c = ChorusHost.ready else { return }
            state = await c.state
            shipped = await c.shipped
            loaded = true
        }
    }

    struct Row: Identifiable {
        var member: ChorusMember
        var heard: Int
        var before: Double, after: Double
        /// Practice runs on your voice; 0 = the numbers are the shipped ones.
        var runs: Int
        var strength: Float
        var id: String { member.rawValue }
    }
    var rows: [Row] {
        ChorusMember.allCases.map { m in
            let base = shipped[m.rawValue] ?? ChorusTally(), mine = state.practice[m.rawValue] ?? ChorusTally()
            let k = ChorusTally.best(shipped: base, yours: mine), t = mine.runs > 0 ? mine : base
            return Row(member: m, heard: state.heard[m.rawValue] ?? 0, before: t.rate(0), after: t.rate(k), runs: mine.runs,
                       strength: m == .quiet ? 0 : ChorusTally.strengths[k])
        }
    }
    var mics: [MicProfile] { state.mics.values.sorted { $0.takes > $1.takes } }
}

private func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }

/// The poster tile: wrong words in noise, on your voice.
struct ChorusTile: View {
    @ObservedObject var model: ChorusModel
    var body: some View {
        let o = model.state.overall(shipped: model.shipped)
        PosterTile(color: Night.posterIndigo, label: "Wrong words in noise", value: o.map { "\(Int(($0.after * 100).rounded()))" } ?? "–",
                   unit: o == nil ? nil : "%",
                   caption: o.map { "\(pct($0.before)) without Chorus · \(model.state.practiceRuns) practice runs" } ?? "Practises after a clear dictation",
                   height: Night.tileHeightCompact, valueSize: 54) {
            Image(systemName: "waveform").font(.system(size: 20, weight: .semibold))
        }
    }
}

struct ChorusCards: View {
    @ObservedObject var model: ChorusModel
    @AppStorage(ChorusSettings.applyKey) private var on = false
    @AppStorage(ChorusSettings.practiceKey) private var practice = ChorusSettings.on
    @AppStorage(ChorusSettings.othersKey) private var others = true
    @State private var lab = false

    var body: some View {
        Group {
            SettingsCard(title: "Chorus",
                         footer: "Chorus is a family. The head listens while you talk, works out where you are, and hands your voice to the member for that place, which can clean the sound before Scribe's speech model reads it. That part is off until you turn it on, because it can cost words. After a clear dictation, Chorus mixes noise into it, tries again, and keeps what gives your voice the fewest wrong words. The audio is thrown away after that; only the counts are kept, on this Mac.") {
                ToggleRow(title: "Use Chorus on dictations", detail: on ? headLine : "Off: it only trains, and your sound is used as recorded", isOn: $on)
                NightDivider()
                ToggleRow(title: "Practise after dictations", detail: "Trains on your voice in the background. Pauses in Low Power Mode", isOn: $practice)
                ForEach(model.rows) { r in
                    NightDivider()
                    row(r)
                }
            }
            SettingsCard(title: "Your microphones",
                         footer: "Scribe learns how loud, how close and how clear you sound on each microphone. In a quiet room it uses that to leave out someone further away who talks while you pause. It starts after 3 clear dictations on a microphone. If words of yours go missing, turn it off.") {
                ToggleRow(title: "Leave out other voices", detail: "Skips someone else talking while you pause", isOn: $others).disabled(!on)
                NightDivider()
                if model.mics.isEmpty {
                    CardNote(text: "Nothing learned yet. It starts with your next clear dictation.")
                } else {
                    ForEach(Array(model.mics.enumerated()), id: \.offset) { i, m in
                        if i > 0 { NightDivider() }
                        SettingRow(title: m.name) {
                            Text(m.takes == 1 ? "1 dictation" : "\(m.takes) dictations").font(.nightMeta).foregroundStyle(Night.text3).monospacedDigit()
                        }
                    }
                    NightDivider()
                    SettingRow(title: "Other voices left out") {
                        Text("\(model.state.othersSkipped)").font(.nightMeta).foregroundStyle(Night.text3).monospacedDigit()
                    }
                }
            }
            SettingsCard(title: "Sound lab") {
                SettingRow(title: "Mix your voice with noise", detail: "Add wind, birds, rain or a crowd, hear it, and see what Scribe writes") {
                    Button("Open") { lab = true }.buttonStyle(NightButtonStyle(kind: .secondary, height: 28)).disabled(!model.loaded)
                }
            }
            .sheet(isPresented: $lab) { SoundLabView() }
        }
    }

    private var headLine: String {
        if !model.loaded { return "Getting ready…" }
        guard let l = model.state.last, let m = ChorusMember(rawValue: l.condition) else { return "Picks the right member for where you are" }
        return "Last dictation: \(m.title), \(Int((l.sure * 100).rounded()))% sure"
    }

    private func row(_ r: ChorusModel.Row) -> some View {
        HStack(spacing: 12) {
            Image(systemName: r.member.icon).font(.nightIcon(Night.iconRegular)).foregroundStyle(Night.accent).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text("Chorus \(r.member.title)").font(.nightHeadline).foregroundStyle(Night.text)
                Text(r.heard == 0 ? r.member.detail : "\(r.member.detail) · heard \(r.heard)×").font(.nightMeta).foregroundStyle(Night.text3)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(result(r)).font(.nightSmallStrong).foregroundStyle(r.after < r.before ? Night.ok : Night.text2).monospacedDigit()
                Text(source(r)).font(.nightMeta).foregroundStyle(Night.text3).monospacedDigit()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
        .opacity(on ? 1 : 0.45)
        .accessibilityElement(children: .combine)
    }

    private func result(_ r: ChorusModel.Row) -> String {
        if r.member == .quiet { return "Used as recorded" }
        return r.strength > 0 ? "\(pct(r.before)) → \(pct(r.after)) wrong words" : "\(pct(r.before)) wrong words"
    }
    private func source(_ r: ChorusModel.Row) -> String {
        if r.member == .quiet { return "Nothing to clean" }
        let what = r.strength > 0 ? "" : "No cleaning: it didn't help · "
        return what + (r.runs == 0 ? "measured on test voices" : "your voice, \(r.runs) run\(r.runs == 1 ? "" : "s")")
    }
}
