// ScribeApp.swift
// Entry point. Normally it starts the app (window + menu bar icon + hotkeys).
// If launched with --selftest (used by the GitHub Actions Mac runner) it runs a
// headless test and quits.

import SwiftUI
import Combine
import AVFoundation

@main
enum Main {
    static func main() {
        ScribeFonts.register()               // the bundled Manrope (Resources/Fonts, SIL OFL 1.1)
        if CommandLine.arguments.contains("--selftest") {
            SelfTest.runAndExit()            // never returns
        } else if CommandLine.arguments.contains("--bench-my-voice") {
            MyVoiceBench.runAndExit()        // 0.9.4: scripts/bench-my-voice.sh, local only, never returns
        } else if CommandLine.arguments.contains("--snapshot") {
            Snapshot.runAndExit()            // renders the UI to PNGs (CI screenshots), never returns
        } else {
            LegacyMigration.runOnce()        // settings + sync token from an older bundle id, once
            // Tachys: start loading the dictation models now, before the window is built.
            MainActor.assumeIsolated {
                TachysEngine.startEarlyLoad()
                PerfProbe.armIfRequested()       // 0.8.4: CI-only measurement run (--perf-probe), else nothing
            }
            ScribeApp.main()
        }
    }
}

/// Everything the app shares between the window, the menu bar and the hotkeys.
/// It's created once, when the app launches (not when a window opens), so
/// dictation works even if you close the window.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let store = Store()
    let recorder = Recorder()
    let dictation = DictationController()
    let permissions = Permissions()
    let models = ModelStore.shared
    let updater = Updater()
    /// 0.7.3.1: "Let everyone know you're recording" notice on the live meeting view.
    let consent = ConsentReminder()
    /// 0.9.0.1: the rough live transcript on the Meetings live page (LiveTranscript.swift).
    let live = LiveTranscript()
    /// Set when a meeting recording stops, so the window can jump to it.
    @Published var justRecordedMeeting: UUID?
    /// Set by the menu bar ("open this meeting"); the main window selects it.
    @Published var openMeetingRequest: UUID?
    /// 0.7.5: a sign-in link opened Scribe → show Profile (where the account card is).
    @Published var openProfileRequest = false

    /// The meeting capsule (red dot + level bars + timer) while a meeting records.
    private let meetingOverlay = OverlayPanel()
    let meetingTape = LevelTape()
    private var bag: Set<AnyCancellable> = []
    @Published var alertText: String?

    @Published var showMeetingMicPreflight = false
    @Published var savedMeetingMics: [MeetingMicAssignment] = {
        guard let data = UserDefaults.standard.data(forKey: "savedMeetingMicrophones") else { return [] }
        return (try? JSONDecoder().decode([MeetingMicAssignment].self, from: data)) ?? []
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(savedMeetingMics) {
                UserDefaults.standard.set(data, forKey: "savedMeetingMicrophones")
            }
        }
    }

    private var startingMeeting = false
    private var finishingMeeting = false

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        AppearanceChoice.apply()
        DockPolicy.apply()               // Settings › General › Show in Dock
        dictation.attach(store: store, recorder: recorder)
        // 0.9.0.1: live transcript. Dictation always wins (no live chunk starts while it runs).
        recorder.liveBuffer = live.buffer
        live.dictationBusy = { [weak self] in self?.dictation.state.isBusy ?? false }
        Learning.startup()              // 0.7.6: migrate 0.7.3 learned fixes once; counts to scribe.log
        // Meeting capsule: the bars follow the recorder's mic level.
        recorder.$level.sink { [weak self] l in
            guard let self, self.recorder.isRecording else { return }
            self.meetingTape.add(l)
        }.store(in: &bag)
        recorder.$isRecording.removeDuplicates().sink { [weak self] on in
            guard let self else { return }
            self.consent.recordingChanged(on)
            // 0.9.1.0: the live transcript is part of Pro (assigned-input meetings skip it).
            if on && !self.recorder.usesAssignedInputs && ProModel.shared.isPro { self.live.start() } else { self.live.cancel() }
            if on && UserDefaults.standard.object(forKey: "showMeetingScroll") as? Bool ?? true {
                self.meetingTape.reset()
                self.meetingOverlay.show(MeetingOverlayView(recorder: self.recorder, tape: self.meetingTape))
            } else {
                self.meetingOverlay.hide()
            }
        }.store(in: &bag)
        AppLog.logVersion("launch")       // 0.8.1: which build wrote this log
        Task { await store.prepareEngine() }
        // Updates never restart Scribe while a meeting records or you're dictating.
        updater.isBusy = { [weak self] in
            guard let self else { return false }
            return self.recorder.isRecording || self.dictation.state.isBusy || self.startingMeeting || self.finishingMeeting
        }
        updater.launchHousekeeping()     // "Updated to X" / failed-install note, stale staged update
        updater.startAutomatic()
        // 0.7.5: log the signature macOS keys permissions to + the real permission states.
        Permissions.launchAudit()
        // Typing permission lost (e.g. after an update)? Explain how to fix it, once per build.
        permissions.refresh()
        AccessibilityHelp.showAtLaunchIfNeeded()
        GitHubSync.shared.kick()          // send anything left in the queue from last time
        ProModel.shared.start()          // 0.9.1.0: read this account's plan (Pro preview, Stripe test mode)
    }

    /// 0.7.5: scribe://auth-callback… (the sign-in email's link).
    func openURL(_ url: URL) {
        AppLog.log("opened URL scribe://\(url.host ?? "")")      // never the tokens/code
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true || $0.title == "Scribe" }?.makeKeyAndOrderFront(nil)
        // 0.9.1.0: scribe://checkout?status=… (back from Stripe Checkout / the billing portal).
        if ProModel.shared.handleCallback(url) { return }
        openProfileRequest = true
        Task { await AccountModel.shared.handleCallback(url) }
    }

    /// Menu bar → "open this meeting in the main window".
    func openMeeting(_ id: UUID) {
        openMeetingRequest = id
    }

    /// Record / Stop a meeting (window button, ⌘R, or the menu bar).
    func toggleMeetingRecording() {
        if recorder.isRecording {
            guard !finishingMeeting else { return }
            finishingMeeting = true
            Task {
                // 0.7.5: finish() mixes the Mac's sound (calls) into the meeting file off the main thread.
                let finished = await recorder.finish()
                let tracks = recorder.finishedAssignedTracks
                let issues = recorder.finishedAssignedIssues
                // 0.9.0.1: a live chunk still on the meeting model ends before the final pass starts;
                // the final notes then replace the live text (the final pipeline itself is unchanged).
                await live.finish()
                live.clear()
                finishingMeeting = false
                if !issues.isEmpty { alertText = issues.joined(separator: "\n") }
                if let (url, duration) = finished {
                    let m = store.addMeeting(audioURL: url, duration: duration, assignedMicTracks: tracks)
                    justRecordedMeeting = m.id
                    await store.process(m.id)
                }
            }
        } else if !startingMeeting && !finishingMeeting {
            // 0.9.1.0: Free includes 3 meetings a week (limits are off until real payments). A running recording is never stopped.
            guard ProModel.shared.canStartMeeting(store.meetings) else {
                ProModel.shared.ask(.unlimitedMeetings)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            showMeetingMicPreflight = true
        }
    }

    func startReviewedMeeting(_ assignments: [MeetingMicAssignment]) {
        guard !startingMeeting, !finishingMeeting, !recorder.isRecording else { return }
        guard !dictation.state.isBusy else { alertText = "Finish dictating before you start the meeting."; return }
        startingMeeting = true
        Task {
            defer { startingMeeting = false }
            guard await Recorder.requestPermission() else {
                alertText = "Scribe needs the microphone. Turn it on in System Settings → Privacy & Security → Microphone."
                Permissions.open(.microphone)
                return
            }
            guard !dictation.state.isBusy else { alertText = "Finish dictating before you start the meeting."; return }
            do {
                let cleanup = UserDefaults.standard.object(forKey: "noiseCleanup") as? Bool ?? false
                try recorder.start(to: store.newRecordingURL(), noiseCleanup: cleanup, assignments: assignments,
                                   voicePeople: store.people)
            } catch {
                alertText = "Couldn't start recording: \(error.localizedDescription)"
            }
        }
    }

}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 0.7.5: the scribe:// URL scheme (sign-in links). An Apple Event handler works whether or not
    /// the main window is open (SwiftUI's onOpenURL needs a window and may open a new one).
    func applicationWillFinishLaunching(_ notification: Notification) {
        let gurl = AEEventClass(0x4755_524C)              // 'GURL' = kInternetEventClass / kAEGetURL
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReply:)),
                                                     forEventClass: gurl, andEventID: AEEventID(gurl))
    }

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(0x2D2D_2D2D))?.stringValue,   // keyDirectObject '----'
              let url = URL(string: s) else { return }
        MainActor.assumeIsolated { AppModel.shared.openURL(url) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
    }
    /// A downloaded update is swapped in when Scribe quits.
    func applicationWillTerminate(_ notification: Notification) {
        Store.flushSaves()               // 0.8.4: the last save (it runs in the background) lands first
        MainActor.assumeIsolated { AppModel.shared.updater.installOnQuitIfReady() }
    }
    /// Closing the window keeps Scribe running in the menu bar (dictation keeps working).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct ScribeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Scribe", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.recorder)
                .environmentObject(model.dictation)
                .environmentObject(model.permissions)
                .environmentObject(model.models)
                .environmentObject(model.updater)
                .frame(minWidth: 960, minHeight: 600)
                .background(WindowChrome())
                .onAppear { model.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 800)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { model.updater.check(userInitiated: true) }
            }
        }

        MenuBarExtra {
            MenuBarView()
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.recorder)
                .environmentObject(model.dictation)
                .environmentObject(model.models)
                .environmentObject(model.permissions)
                .environmentObject(model.updater)
        } label: {
            MenuBarIcon(dictation: model.dictation, recorder: model.recorder)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .background(WindowChrome())
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.dictation)
                .environmentObject(model.permissions)
                .environmentObject(model.models)
                .environmentObject(model.updater)
        }
    }
}

/// The menu bar icon: the capsule wave, drawn in code as a template image (Theme.swift).
/// A dot appears while listening/recording, three dots while transcribing.
struct MenuBarIcon: View {
    @ObservedObject var dictation: DictationController
    @ObservedObject var recorder: Recorder
    var body: some View {
        if dictation.state == .listening || recorder.isRecording {
            Image(nsImage: MenuBarGlyph.live)
        } else if dictation.state == .transcribing {
            Image(nsImage: MenuBarGlyph.busy)
        } else {
            Image(nsImage: MenuBarGlyph.idle)
        }
    }
}

/// The speaker palette (indigo, coral, green, yellow, blue, cyan), so each person keeps the same
/// color everywhere. Avatars put a white letter on top (Night.onSpeaker).
enum Palette {
    static let colors: [Color] = Night.speakers
    static func color(_ i: Int) -> Color { colors[abs(i) % colors.count] }
}

/// Custom window chrome: no title bar, content under the transparent titlebar, the traffic lights
/// floating over the rail's top-left, and the window movable by its background.
struct WindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ChromeView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ChromeView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            guard let w = window else { return }
            WindowChrome.configure(w)
            let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                                              NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification]
            for n in names {
                observers.append(NotificationCenter.default.addObserver(forName: n, object: w, queue: .main) { note in
                    guard let win = note.object as? NSWindow else { return }
                    MainActor.assumeIsolated { WindowChrome.placeTrafficLights(win) }
                })
            }
        }

        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
    }

    @MainActor
    static func configure(_ w: NSWindow) {
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.styleMask.insert(.fullSizeContentView)
        w.isMovableByWindowBackground = true
        w.titlebarSeparatorStyle = .none
        w.backgroundColor = NSColor.night(0xFFFFFF, 0x111112)
        placeTrafficLights(w)
    }

    /// Nudges the close/minimize/zoom buttons toward 12/18 from the window's top-left corner
    /// (as far down as the titlebar view allows, so they stay clickable).
    @MainActor
    static func placeTrafficLights(_ w: NSWindow) {
        guard !w.styleMask.contains(.fullScreen) else { return }
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for (i, kind) in kinds.enumerated() {
            guard let b = w.standardWindowButton(kind), let sv = b.superview else { continue }
            let h = b.frame.height
            let y = max(0, sv.bounds.height - 18 - h + 2)
            b.setFrameOrigin(NSPoint(x: 12 + CGFloat(i) * 20, y: y))
        }
    }
}
