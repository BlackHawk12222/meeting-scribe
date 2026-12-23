// TextInserter.swift
// Types the dictated text into the text box you were in when you started talking.
//
// 0.8.3 "paste everywhere" order (one line per insertion in scribe.log, see `logLine`):
//  0. No Accessibility permission (AXIsProcessTrusted false) → the ONLY case Scribe can't press
//     ⌘V for you: copy to the clipboard, capsule "Copied · needs Accessibility to type" + Fix.
//  1. A password field, detected for sure (role/subrole AXSecureTextField) → nothing is typed.
//  2. Bring the app you started in back to the front and re-focus its text box.
//  3. "Type straight into the text field" (Settings, on by default): kAXSelectedText, only when
//     the probe found a real text box in a non-browser app, and only if its value really changed.
//  4. Everything else: clipboard + a real ⌘V posted to the HID event stream (or to the app's
//     process if macOS wouldn't bring it forward), after every modifier (the right ⌥ hold key)
//     is released. Your old clipboard comes back 600 ms later (900 ms in browsers/Electron), only
//     if nothing else touched it.
//
// Before 0.8.3, step 1 was "the focused thing is clearly not a text box → copy only". Firefox
// (Gecko) — and Chrome/Electron until something turns their accessibility on — report the
// window or the app itself as the focused element, which that check read as "not a text box", so
// dictation in Firefox only copied ("Copied — no text box selected"). The probe now never stops a
// paste: it's only used for the password check and for typing directly.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import os

/// What happened on the last paste (Settings › Permissions shows it).
struct PasteReport: Sendable, Equatable {
    var outcome: TextInserter.Outcome
    var method: String
    var app: String
    var milliseconds: Int
    var verified: Bool?
    var date = Date()
    /// Stage times for the TIMING dictation line (not kept in PasteLog).
    var timing: PasteTiming?

    var line: String {
        let v = verified.map { $0 ? " · checked ✓" : " · not confirmed" } ?? ""
        return "\(method) → \(app) in \(milliseconds) ms\(v)"
    }
}

/// Where an insertion's time went (DictationTiming.swift). Measured only, never waited for.
struct PasteTiming: Sendable, Equatable {
    /// Bringing the app and its text box back.
    var refocusMs: Double?
    /// Typing straight into the text box, whether or not it worked.
    var directMs: Double?
    /// Saving the old clipboard + putting the text on it.
    var clipboardMs: Double?
    /// Waiting for modifier keys to come up, plus the fixed settle time after.
    var modifiersMs: Double?
    /// V went down (⌘V), or the Accessibility call began (direct typing).
    var sentAt: Date?
    /// Direct typing only: the text box was read back and holds the text.
    var directDoneAt: Date?
    /// ⌘V with clipboard restore on: when an app reads the text (known once `readWatch` ends).
    var provider: PasteProvider?
    var readWatch: Task<String, Never>?
}

@MainActor
final class PasteLog: ObservableObject {
    static let shared = PasteLog()
    @Published var last: PasteReport?
}

@MainActor
enum TextInserter {
    enum Outcome: String, Sendable { case typedDirectly, pasted, copiedOnly, secureField, needsAccessibility }

    static let log = Logger(subsystem: "com.blackhawk12222.Scribe", category: "paste")

    /// Whether to try typing straight into the text field (no clipboard) first. Settings key "directInsert".
    static var directInsert: Bool { UserDefaults.standard.object(forKey: "directInsert") as? Bool ?? true }

    /// 0.8.3: what to do, decided from facts only (pure, unit-tested in SelfTest083).
    enum Plan: String, Sendable, Equatable {
        /// No Accessibility: macOS drops synthetic key events, so the clipboard is all we can do.
        case copyNeedsAccessibility
        /// A password field (detected for sure): never type dictation into it.
        case skipSecureField
        /// Try kAXSelectedText first; ⌘V if the app ignores it.
        case typeDirectlyThenPaste
        /// Clipboard + ⌘V.
        case paste
    }

    nonisolated static func plan(trusted: Bool, editable: Editability, hasElement: Bool,
                                 directInsert: Bool, pasteOnlyApp: Bool) -> Plan {
        guard trusted else { return .copyNeedsAccessibility }
        if editable == .secure { return .skipSecureField }
        // .no / .unknown / no element at all (Firefox, Chrome, Electron): paste anyway. A probe
        // that can't see a text box is not proof there isn't one.
        if directInsert, hasElement, editable == .yes, !pasteOnlyApp { return .typeDirectlyThenPaste }
        return .paste
    }

    /// 0.8.3: the one scribe.log line per insertion. No text, no names: bundle id, method, AX trust,
    /// what the probe saw (role + editability), outcome, timings.
    nonisolated static func logLine(bundleID: String?, method: String, trusted: Bool, postAccess: Bool,
                                    role: String?, editable: Editability?, inFront: Bool?, modifierWaitMs: Int?,
                                    secureInput: Bool, restoreMs: Int?, outcome: Outcome, ms: Int) -> String {
        var parts = ["paste: app=\(bundleID ?? "unknown")", "method=\(method)", "ax_trusted=\(trusted)",
                     "post_events=\(postAccess)", "focus=\(role ?? "none")/\(editable?.rawValue ?? "none")"]
        if let inFront { parts.append("front=\(inFront)") }
        if let modifierWaitMs { parts.append("mods_wait=\(modifierWaitMs)ms") }
        if secureInput { parts.append("secure_input=on") }
        if let restoreMs { parts.append("restore=\(restoreMs)ms") }
        parts.append("outcome=\(outcome.rawValue)")
        parts.append("\(ms)ms")
        return parts.joined(separator: " ")
    }

    /// Insert `text` where `target` says (nil = whatever is in front now).
    /// `verify`: wait ~0.25 s after ⌘V and check the text box changed (Settings test, self-test).
    @discardableResult
    static func insert(_ text: String, target: FocusTarget? = nil, restoreClipboard: Bool,
                       verify: Bool = false) async -> PasteReport {
        let t0 = Date()
        let target = target ?? FocusTracker.capture()
        let appName = target?.appName ?? "front app"
        let bundle = target?.bundleID
        let trusted = Permissions.accessibilityGranted
        var inFrontSeen: Bool?
        var pasteInfo: PasteInfo?
        var timing = PasteTiming()
        func timedRefocus() async -> Bool {
            let t = Date()
            defer { timing.refocusMs = Date().timeIntervalSince(t) * 1000 }
            return await refocus(target)
        }
        func report(_ o: Outcome, _ method: String, logMethod: String, verified: Bool? = nil) -> PasteReport {
            var r = PasteReport(outcome: o, method: method, app: appName,
                                milliseconds: Int(Date().timeIntervalSince(t0) * 1000), verified: verified)
            log.info("paste method: \(method, privacy: .public) outcome=\(o.rawValue, privacy: .public) app=\(appName, privacy: .public) target=\(target?.summary ?? "none", privacy: .public) \(r.milliseconds)ms")
            let line = logLine(bundleID: bundle, method: logMethod, trusted: trusted,
                               postAccess: Self.postEventAccess, role: target?.role, editable: target?.editable,
                               inFront: inFrontSeen, modifierWaitMs: pasteInfo?.modifierWaitMs,
                               secureInput: IsSecureEventInputEnabled(), restoreMs: pasteInfo?.restoreMs,
                               outcome: o, ms: r.milliseconds)
            if let watch = pasteInfo?.readWatch {
                // The line waits for the clipboard decision (≤ 3 s) so it can say when the app
                // took the text ("read=…") — the one thing that tells a missed ⌘V from a slow app.
                Task.detached(priority: .utility) { let tail = await watch.value; AppLog.log(line + " " + tail) }
            } else {
                DispatchQueue.global(qos: .utility).async { AppLog.log(line) }
            }
            PasteLog.shared.last = r
            r.timing = timing            // after PasteLog: it must not keep the dictated text alive
            return r
        }

        switch plan(trusted: trusted, editable: target?.editable ?? .unknown, hasElement: target?.element != nil,
                    directInsert: directInsert, pasteOnlyApp: pasteOnlyApps.contains(bundle ?? "")) {
        case .copyNeedsAccessibility:
            _ = write(text, to: .general, transient: false)
            return report(.needsAccessibility, "copied (Accessibility is off)", logMethod: "clipboard-only")
        case .skipSecureField:
            return report(.secureField, "not typed (password field)", logMethod: "none")
        case .typeDirectlyThenPaste:
            let inFront = await timedRefocus()
            inFrontSeen = inFront
            let directAt = Date()
            let typed = target?.element.map { insertViaAccessibility(text, into: $0) } ?? false
            timing.directMs = Date().timeIntervalSince(directAt) * 1000
            if typed {
                timing.sentAt = directAt
                timing.directDoneAt = Date()
                return report(.typedDirectly, "typed directly (Accessibility)", logMethod: "ax-insert", verified: true)
            }
        case .paste:
            inFrontSeen = await timedRefocus()
        }

        // Clipboard + ⌘V.
        let inFront = inFrontSeen ?? true
        let before = target?.element.flatMap { valueOf($0) }
        let info = await paste(text, restoreClipboard: restoreClipboard,
                               pid: inFront ? nil : target?.pid, bundleID: bundle)
        pasteInfo = info
        timing.clipboardMs = info.clipboardMs
        timing.modifiersMs = info.modifiersMs
        timing.sentAt = info.sentAt
        timing.provider = info.provider
        timing.readWatch = info.readWatch
        let viaPid = !inFront && target?.pid != nil
        guard info.outcome == .pasted else {
            return report(info.outcome, "copied (clipboard write failed)", logMethod: "clipboard-only")
        }
        var verified: Bool?
        if verify, let el = target?.element {
            // 0.8.3: look for up to 1.5 s (was one look at 250 ms, too early on a busy Mac).
            let want = text.trimmingCharacters(in: .whitespaces)
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let after = valueOf(el) {
                    verified = after != before && after.contains(want)
                    if verified == true { break }
                }
            }
        }
        return report(.pasted, viaPid ? "pasted (⌘V sent to the app's process)" : "pasted (⌘V to the front app)",
                      logMethod: viaPid ? "cmdV-pid" : "cmdV-hid", verified: verified)
    }

    /// Whether macOS lets Scribe post key events (granted together with Accessibility).
    static var postEventAccess: Bool { CGPreflightPostEventAccess() }

    /// Bring the target app forward and focus its text box. Returns whether it's in front.
    static func refocus(_ target: FocusTarget?) async -> Bool {
        guard let target, let app = target.app, !app.isTerminated else { return true }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
            log.info("refocus: bringing \(target.appName, privacy: .public) back to the front")
            app.activate()
            for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        if let el = target.element, target.editable == .yes {
            // Ask the app to focus that text box again (harmless if it already is). Only for a real
            // text box: re-focusing a window/web area could move focus away from the field inside it.
            AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
    }

    // MARK: Clipboard + ⌘V

    struct PasteInfo: Sendable {
        var outcome: Outcome
        var modifierWaitMs: Int?
        var restoreMs: Int?
        /// 0.8.3: finishes when the clipboard decision is made; its value is the log tail
        /// ("read=812ms", "read=none kept=dictation", …).
        var readWatch: Task<String, Never>? = nil
        // For PasteTiming.
        var clipboardMs: Double? = nil
        var modifiersMs: Double? = nil
        var sentAt: Date? = nil
        var provider: PasteProvider? = nil
    }

    /// Longest Scribe waits for the app to take the pasted text before deciding (0.8.3).
    nonisolated static let restoreMaxSeconds: Double = 3
    /// 0.8.6: after the app first reads the promised text, wait at least this long before the old
    /// clipboard goes back (it may read again while it finishes the paste).
    nonisolated static let afterReadGraceMs = 600

    /// Modifier keys a real person can still be holding (⌘ ⌥ ⌃ ⇧ fn). Pure, unit-tested.
    nonisolated static func modifiersHeld(_ flags: CGEventFlags) -> Bool {
        !flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty
    }

    /// The keyboard itself (HID) plus the session's view (includes keys other software posted).
    nonisolated static func currentModifierFlags() -> CGEventFlags {
        CGEventFlags(rawValue: CGEventSource.flagsState(.hidSystemState).rawValue
                     | CGEventSource.flagsState(.combinedSessionState).rawValue)
    }

    /// How long to wait before putting the old clipboard back. Browsers and Electron apps read the
    /// pasteboard later (Firefox on a busy page especially), so they get longer. The restore is also
    /// skipped if anything wrote to the clipboard in between (changeCount).
    nonisolated static func restoreDelayMs(bundleID: String?) -> Int {
        slowPasteApps.contains(bundleID ?? "") ? 900 : 600
    }

    nonisolated static let slowPasteApps: Set<String> = [
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "app.zen-browser.zen",
        "net.waterfox.waterfox", "com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser",
        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92",
        "notion.id", "com.figma.Desktop", "com.microsoft.teams2", "md.obsidian", "com.spotify.client",
    ]

    /// v0.2 bug ("it pasted my PREVIOUS dictation"): the old clipboard was put back 350 ms after
    /// ⌘V. Some apps read the clipboard later than that. So: write and CHECK the pasteboard
    /// holds the text before pressing ⌘V; restore only later and only if untouched.
    /// `pid`: send ⌘V straight to that process instead of the system event stream.
    static func paste(_ text: String, restoreClipboard: Bool, pid: pid_t? = nil,
                      bundleID: String? = nil) async -> PasteInfo {
        let began = Date()
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        // 0.8.3: with "restore my clipboard" on, the text is PROMISED (PasteProvider) so Scribe
        // knows when the app actually reads it. The old clipboard came back on a fixed timer, and
        // a slow app (Chrome on a busy Mac, run 47116399989) read AFTER it → pasted the old
        // clipboard instead of the dictation.
        var provider: PasteProvider?
        func put() -> Bool {
            if restoreClipboard, let p = writePromised(text, to: pb) { provider = p; return true }
            provider = nil
            return write(text, to: pb)
        }
        guard put() else { return PasteInfo(outcome: .copiedOnly) }
        let ourChange = pb.changeCount
        let clipboardMs = Date().timeIntervalSince(began) * 1000

        guard Permissions.accessibilityGranted else { return PasteInfo(outcome: .copiedOnly) }

        // Wait until every modifier is really up (the hold key is right ⌥ by default; the toggle
        // shortcut is ⌃⌥Space): otherwise the app sees ⌥⌘V, which Firefox treats as a different
        // command. Read the HID + session state, up to 1 s, then 30 ms more so the
        // key-up has reached the app before our ⌘V.
        let waitStart = Date()
        for _ in 0..<50 where modifiersHeld(currentModifierFlags()) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let waited = Int(Date().timeIntervalSince(waitStart) * 1000)
        try? await Task.sleep(nanoseconds: 30_000_000)
        let modifiersMs = Date().timeIntervalSince(waitStart) * 1000
        // Still ours? (A clipboard manager or another app may have written in between.) Only the
        // change count is checked: reading our own promised text would count as the app's read.
        if pb.changeCount != ourChange {
            guard put() else { return PasteInfo(outcome: .copiedOnly, modifierWaitMs: waited) }
        }
        let pastedChange = pb.changeCount
        let pressed = Date()             // read= is measured from the ⌘V key going down
        let sentAt = await pressCommandV(pid: pid)

        var restoreMs: Int?
        var watch: Task<String, Never>?
        if restoreClipboard {
            let restore = saved
            let delay = restoreDelayMs(bundleID: bundleID)
            restoreMs = delay
            if let provider {
                // Old clipboard back after `delay` if the app has read the text by then, else as
                // soon as it does (+150 ms to finish its paste). Nobody read it in 3 s → the ⌘V
                // never arrived: the dictation stays on the clipboard so ⌘V by hand still works.
                watch = Task { @MainActor () -> String in
                    try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                    while provider.firstRead == nil, pb.changeCount == pastedChange,
                          Date().timeIntervalSince(pressed) < Self.restoreMaxSeconds {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    let readMs = provider.firstRead.map { max(0, Int($0.timeIntervalSince(pressed) * 1000)) }
                    guard pb.changeCount == pastedChange else {
                        return readMs.map { "read=\($0)ms clipboard=changed" } ?? "read=none clipboard=changed"
                    }
                    guard let readMs else {
                        _ = Self.write(text, to: pb, transient: false)
                        return "read=none kept=dictation"
                    }
                    // 0.8.6: the first read only STARTS the app's paste; give it time to finish.
                    // Run 47135153658: Chrome's first read came at 621 ms, the old clipboard went
                    // back at 900 ms, and the page got the OLD text (Chrome read again after the
                    // restore). Now the restore waits until at least readMs + 600 ms.
                    let readyAt = readMs + Self.afterReadGraceMs
                    let waitedMs = Int(Date().timeIntervalSince(pressed) * 1000)
                    if readyAt > waitedMs { try? await Task.sleep(nanoseconds: UInt64(readyAt - waitedMs) * 1_000_000) }
                    if pb.changeCount == pastedChange {
                        pb.clearContents()
                        if !restore.isEmpty { pb.writeObjects(restore) }
                    }
                    return "read=\(readMs)ms"
                }
            } else {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                    if pb.changeCount == pastedChange {
                        pb.clearContents()
                        if !restore.isEmpty { pb.writeObjects(restore) }
                    }
                }
            }
        }
        return PasteInfo(outcome: .pasted, modifierWaitMs: waited, restoreMs: restoreMs, readWatch: watch,
                         clipboardMs: clipboardMs, modifiersMs: modifiersMs, sentAt: sentAt, provider: provider)
    }

    /// Copy every item, every format (text, images, files…) so it can be put back.
    static func snapshot(_ pb: NSPasteboard) -> [NSPasteboardItem] {
        (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
    }

    /// Put `text` on the pasteboard and confirm it's really there. With `transient`, two marker
    /// types ask clipboard-history apps (Raycast, Paste, Maccy…) not to save this temporary copy.
    @discardableResult
    static func write(_ text: String, to pb: NSPasteboard, transient: Bool = true) -> Bool {
        let before = pb.changeCount
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient {
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        }
        pb.writeObjects([item])
        return pb.changeCount != before && pb.string(forType: .string) == text
    }

    /// 0.8.3: put `text` on the pasteboard as a promise: the data is handed over (PasteProvider)
    /// the moment another app reads it, which is how Scribe knows the paste really happened.
    /// Same marker types as `write(…, transient: true)`. nil = couldn't (caller writes plainly).
    static func writePromised(_ text: String, to pb: NSPasteboard) -> PasteProvider? {
        let before = pb.changeCount
        pb.clearContents()
        let item = NSPasteboardItem()
        let provider = PasteProvider(text: text)
        guard item.setDataProvider(provider, forTypes: [.string]) else { return nil }
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        guard pb.writeObjects([item]), pb.changeCount != before,
              pb.types?.contains(.string) == true else { return nil }
        return provider
    }

    // MARK: Accessibility (direct)

    /// Apps whose text fields say "OK" to an Accessibility insert but ignore it, or handle it
    /// badly (browsers, Electron apps, terminals). They always get the ⌘V path.
    static let pasteOnlyApps: Set<String> = [
        "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "org.mozilla.firefox",
        "com.apple.Safari", "company.thebrowser.Browser", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "notion.id", "com.figma.Desktop",
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.microsoft.teams2",
        "com.openai.chat", "md.obsidian", "com.spotify.client",
    ]

    nonisolated static func valueOf(_ el: AXUIElement) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return v as? String
    }

    /// Replace the selection (or insert at the cursor) in `element`. True only if the element's
    /// value afterwards actually changed and contains the new text (some apps answer "OK"
    /// without doing anything).
    nonisolated static func insertViaAccessibility(_ text: String, into element: AXUIElement) -> Bool {
        guard FocusTracker.settable(element, kAXSelectedTextAttribute) else { return false }
        guard let before = valueOf(element), before.count < 200_000 else { return false }   // huge docs: just paste
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success,
              let after = valueOf(element) else { return false }
        return after != before && after.contains(text)
    }

    /// The four key events of a real ⌘V (left ⌘ down, V down, V up, ⌘ up). Pure (no posting), so
    /// the self-test can check them. Flags are set on every event: ⌘ (plus the left-⌘ device bit a
    /// real keyboard sends) on the first three, none on the last, so a still-held ⌥ can't leak in.
    nonisolated static func commandVEvents() -> [CGEvent] {
        let source = CGEventSource(stateID: .hidSystemState)
        let cmd = CGKeyCode(kVK_Command), v = CGKeyCode(kVK_ANSI_V)
        let down = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | leftCommandDeviceBit)
        let specs: [(CGKeyCode, Bool, CGEventFlags)] = [
            (cmd, true, down), (v, true, down), (v, false, down), (cmd, false, []),
        ]
        return specs.compactMap { key, isDown, flags in
            let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
            e?.flags = flags
            return e
        }
    }

    /// NX_DEVICELCMDKEYMASK: "the LEFT ⌘ is down", as a real key press reports it.
    nonisolated static let leftCommandDeviceBit: UInt64 = 0x08

    /// Press ⌘V: to the system event stream (front app), or to one process.
    /// Returns when V went down (the second event), for the TIMING line.
    @discardableResult
    static func pressCommandV(pid: pid_t? = nil) async -> Date? {
        var vDown: Date?
        for (i, e) in commandVEvents().enumerated() {
            if let pid { e.postToPid(pid) } else { e.post(tap: .cghidEventTap) }
            if i == 1 { vDown = Date() }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return vDown
    }
}

/// 0.8.3: hands the dictated text to the app that pastes it, and notes when that happened.
/// AppKit calls it on the main thread when another app (or a clipboard manager) reads the text.
final class PasteProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    let text: String
    private(set) var firstRead: Date?
    init(text: String) { self.text = text }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if firstRead == nil { firstRead = Date() }
        item.setString(text, forType: type)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
}
