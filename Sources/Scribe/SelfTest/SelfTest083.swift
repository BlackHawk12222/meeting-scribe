// SelfTest083.swift
// `Scribe --selftest --suite targeted`: 0.8.3 "paste everywhere" (TextInserter / FocusTarget).
//   plan        – what Scribe does for each kind of focus: Firefox/Chrome/Electron-style probes
//                 (no element, the window, the app, a web area, a list) must PASTE; only a missing
//                 Accessibility permission copies; only a password field is skipped
//   events      – the ⌘V events: ⌘ + left-⌘ device bit on ⌘↓ V↓ V↑, nothing on ⌘↑, never ⌥
//   modifiers   – the "is a key still held" test used before ⌘V (right ⌥ hold key, ⌃⌥Space)
//   restore     – old clipboard put back after 600 ms (900 ms in browsers/Electron)
//   log         – exactly one "paste:" line per insertion in scribe.log, without the text
//   runner      – the real insert() on the runner (Accessibility can't be granted there, so it
//                 must take the clipboard + "needs Accessibility" path), and a ⌘V posted into a
//                 test NSTextView window in Scribe's own process. GitHub runner = virtual Mac.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

enum SelfTest083 {
    static func log(_ s: String) { SelfTest.log(s) }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = [:]
        var fail: [String] = []
        let p = planCheck(); out["plan"] = p.0; fail += p.1
        let e = eventCheck(); out["events"] = e.0; fail += e.1
        let l = await logCheck(); out["log_and_runner_insert"] = l.0; fail += l.1
        let w = await textViewCheck(); out["textview_runner"] = w.0; fail += w.1
        out["browsers_on_runner"] = browsers()
        for f in fail { log("v083 FAIL: \(f)") }
        log(fail.isEmpty ? "v083 paste-everywhere checks: ALL PASS" : "v083 paste-everywhere: \(fail.count) failed")
        return (out, fail)
    }

    // MARK: Plan

    static func planCheck() -> ([String: Any], [String]) {
        var fail: [String] = []
        var rows: [[String: Any]] = []
        func expect(_ name: String, _ got: TextInserter.Plan, _ want: TextInserter.Plan) {
            rows.append(["case": name, "plan": got.rawValue, "pass": got == want])
            if got != want { fail.append("plan: \(name) → \(got.rawValue), want \(want.rawValue)") }
        }
        func cls(_ role: String?, subrole: String? = nil, sel: Bool = false, val: Bool = false, anc: Bool = false) -> Editability {
            Editability.classify(role: role, subrole: subrole, selectedTextSettable: sel, valueSettable: val, hasEditableAncestor: anc)
        }
        // Firefox / Chrome / Electron probes that used to end in "Copied — no text box selected".
        let probes: [(String, String?, Bool)] = [
            ("firefox: no focused element", nil, false),
            ("firefox: focused = AXWindow", "AXWindow", true),
            ("gecko: focused = AXApplication", "AXApplication", true),
            ("chromium: focused = AXWebArea", "AXWebArea", true),
            ("electron: focused = AXGroup", "AXGroup", true),
            ("any app: focused = AXList", "AXList", true),
            ("any app: focused = AXButton", "AXButton", true),
        ]
        for (name, role, hasEl) in probes {
            for bundle in ["org.mozilla.firefox", "com.example.someapp"] {
                let ed = cls(role)
                let got = TextInserter.plan(trusted: true, editable: ed, hasElement: hasEl, directInsert: true,
                                            pasteOnlyApp: bundle == "org.mozilla.firefox")
                expect("\(name) [\(bundle)] editable=\(ed.rawValue)", got, .paste)
            }
        }
        // Firefox WITH accessibility on (a real text area): still ⌘V (browsers are paste-only).
        expect("firefox: AXTextArea", TextInserter.plan(trusted: true, editable: cls("AXTextArea"), hasElement: true,
                                                        directInsert: true, pasteOnlyApp: true), .paste)
        // Native text box, type mode on → type directly (⌘V if the app ignores it); type mode off → ⌘V.
        expect("native AXTextArea, type mode on", TextInserter.plan(trusted: true, editable: cls("AXTextArea"), hasElement: true,
                                                                    directInsert: true, pasteOnlyApp: false), .typeDirectlyThenPaste)
        expect("native AXTextArea, type mode off", TextInserter.plan(trusted: true, editable: cls("AXTextArea"), hasElement: true,
                                                                     directInsert: false, pasteOnlyApp: false), .paste)
        // Password fields, detected for sure.
        expect("secure subrole", TextInserter.plan(trusted: true, editable: cls("AXTextField", subrole: "AXSecureTextField", sel: true),
                                                   hasElement: true, directInsert: true, pasteOnlyApp: false), .skipSecureField)
        expect("secure role", TextInserter.plan(trusted: true, editable: cls("AXSecureTextField"), hasElement: true,
                                                directInsert: true, pasteOnlyApp: true), .skipSecureField)
        // Only a missing permission means clipboard-only.
        for ed in [Editability.yes, .no, .unknown] {
            expect("Accessibility off, editable=\(ed.rawValue)", TextInserter.plan(trusted: false, editable: ed, hasElement: true,
                                                                                  directInsert: true, pasteOnlyApp: false), .copyNeedsAccessibility)
        }
        return (["cases": rows, "count": rows.count], fail)
    }

    // MARK: Events, modifiers, restore delay

    static func eventCheck() -> ([String: Any], [String]) {
        var fail: [String] = []
        let ev = TextInserter.commandVEvents()
        let codes = ev.map { $0.getIntegerValueField(.keyboardEventKeycode) }
        let flags = ev.map { $0.flags.rawValue }
        let cmdDev = CGEventFlags.maskCommand.rawValue | TextInserter.leftCommandDeviceBit
        if codes != [55, 9, 9, 55] { fail.append("events: key codes \(codes)") }
        if ev.count == 4 {
            for i in 0..<3 where ev[i].flags.rawValue & cmdDev != cmdDev { fail.append("events: event \(i) lacks ⌘ (\(flags[i]))") }
            if ev[3].flags.contains(.maskCommand) { fail.append("events: ⌘↑ still has ⌘") }
            if ev[1].type != .keyDown || ev[2].type != .keyUp { fail.append("events: V not keyDown/keyUp") }
        }
        for (i, e) in ev.enumerated() {
            if e.flags.contains(.maskAlternate) { fail.append("events: event \(i) carries ⌥ (would be ⌥⌘V)") }
            if e.flags.contains(.maskControl) || e.flags.contains(.maskShift) { fail.append("events: event \(i) carries ⌃/⇧") }
        }
        // Modifier test used before posting.
        let held: [(String, CGEventFlags, Bool)] = [
            ("nothing", [], false), ("non-coalesced bit only (idle keyboard)", .maskNonCoalesced, false),
            ("caps lock", .maskAlphaShift, false), ("right ⌥ still down", [.maskAlternate, .maskNonCoalesced], true),
            ("⌃⌥ (toggle shortcut)", [.maskControl, .maskAlternate], true), ("⌘", .maskCommand, true),
            ("fn", .maskSecondaryFn, true),
        ]
        var mods: [String: Bool] = [:]
        for (name, f, want) in held {
            let got = TextInserter.modifiersHeld(f)
            mods[name] = got
            if got != want { fail.append("modifiers: \(name) → \(got)") }
        }
        // Restore delays.
        let ff = TextInserter.restoreDelayMs(bundleID: "org.mozilla.firefox")
        let chrome = TextInserter.restoreDelayMs(bundleID: "com.google.Chrome")
        let native = TextInserter.restoreDelayMs(bundleID: "com.apple.TextEdit")
        if ff < 600 || chrome < 600 { fail.append("restore: browser delay \(ff)/\(chrome) ms < 600") }
        if native < 400 || native > 600 { fail.append("restore: default delay \(native) ms") }
        return (["codes": codes, "flags": flags, "types": ev.map { $0.type.rawValue }, "modifiers_held": mods,
                 "restore_ms": ["firefox": ff, "chrome": chrome, "default": native]], fail)
    }

    // MARK: scribe.log + the real insert() on the runner

    static func scribeLogSize() -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: AppLog.url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    static func newLogLines(since start: Int) -> [String] {
        guard let all = try? Data(contentsOf: AppLog.url) else { return [] }
        let added = String(decoding: all.suffix(from: min(start, all.count)), as: UTF8.self)
        return added.split(separator: "\n").map(String.init)
    }

    static func logCheck() async -> ([String: Any], [String]) {
        var fail: [String] = []
        var r: [String: Any] = [:]
        // Formatting (pure).
        let line = TextInserter.logLine(bundleID: "org.mozilla.firefox", method: "cmdV-hid", trusted: true, postAccess: true,
                                        role: "AXWindow", editable: .no, inFront: true, modifierWaitMs: 40,
                                        secureInput: false, restoreMs: 900, outcome: .pasted, ms: 71)
        r["format_example"] = line
        for part in ["paste: app=org.mozilla.firefox", "method=cmdV-hid", "ax_trusted=true", "focus=AXWindow/no",
                     "mods_wait=40ms", "restore=900ms", "outcome=pasted"] where !line.contains(part) {
            fail.append("log: format lacks \(part)")
        }
        // The real call (Accessibility is off on the runner → clipboard + needs Accessibility).
        let secret = "ScribePasteProbe\(UUID().uuidString.prefix(8))"
        let start = scribeLogSize()
        let trusted = await MainActor.run { Permissions.accessibilityGranted }
        let postAccess = await MainActor.run { TextInserter.postEventAccess }
        r["runner_ax_trusted"] = trusted
        r["runner_post_event_access"] = postAccess
        let rep = await TextInserter.insert(secret, restoreClipboard: false)
        r["runner_outcome"] = rep.outcome.rawValue
        try? await Task.sleep(nanoseconds: 400_000_000)
        let lines = newLogLines(since: start).filter { $0.contains(" paste: ") }
        r["runner_log_lines"] = lines.map { $0.split(separator: " ", maxSplits: 1).last.map(String.init) ?? "" }
        if lines.count != 1 { fail.append("log: \(lines.count) paste lines for one insertion") }
        if newLogLines(since: start).contains(where: { $0.contains(secret) }) { fail.append("log: dictated text leaked into scribe.log") }
        if !trusted {
            let onClip = await MainActor.run { NSPasteboard.general.string(forType: .string) }
            if rep.outcome != .needsAccessibility { fail.append("runner: no Accessibility but outcome \(rep.outcome.rawValue)") }
            if onClip != secret { fail.append("runner: no Accessibility but text not on the clipboard") }
            if let l = lines.first, !(l.contains("method=clipboard-only") && l.contains("ax_trusted=false") && l.contains("outcome=needsAccessibility")) {
                fail.append("log: runner line wrong (\(l))")
            }
        } else if rep.outcome == .needsAccessibility || rep.outcome == .copiedOnly {
            fail.append("runner: Accessibility on but outcome \(rep.outcome.rawValue)")
        }
        return (r, fail)
    }

    // MARK: ⌘V into a test NSTextView (Scribe's own process, runner)

    @MainActor static var testWindow: NSWindow?

    static func textViewCheck() async -> ([String: Any], [String]) {
        let probe = "Scribe textview probe \(UUID().uuidString.prefix(6))"
        let setup: Bool = await MainActor.run {
            let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 420, height: 160),
                             styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 160))
            tv.isEditable = true
            tv.isRichText = false
            w.contentView = tv
            NSApp.activate()
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(tv)
            testWindow = w
            return w.firstResponder === tv
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let (keyWin, front, access): (Bool, Bool, Bool) = await MainActor.run {
            (testWindow?.isKeyWindow ?? false, NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
             TextInserter.postEventAccess)
        }
        // Clipboard + the same ⌘V events dictation posts, once to the HID stream and once to our pid.
        var landed: [String: Bool] = [:]
        for route in ["hid", "pid"] {
            let text = "\(probe) \(route)"
            await MainActor.run {
                _ = TextInserter.write(text, to: .general)
                (testWindow?.contentView as? NSTextView)?.string = ""
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
            await TextInserter.pressCommandV(pid: route == "pid" ? ProcessInfo.processInfo.processIdentifier : nil)
            try? await Task.sleep(nanoseconds: 500_000_000)
            landed[route] = await MainActor.run { (testWindow?.contentView as? NSTextView)?.string.contains(text) ?? false }
        }
        await MainActor.run { testWindow?.orderOut(nil); testWindow = nil }
        var fail: [String] = []
        // Only a failure when macOS says we may post events (it never does on GitHub's runner).
        if access, !(landed["hid"] ?? false) && !(landed["pid"] ?? false) {
            fail.append("textview: post-event access granted but ⌘V never landed")
        }
        let note = access ? "post-event access granted on this runner"
            : "runner has no Accessibility/post-event access: macOS drops synthetic keys, so 'landed' is expected false here (informational)"
        log("v083 textview (runner/virtual Mac): first responder \(setup), key window \(keyWin), Scribe in front \(front), post access \(access), landed \(landed)")
        return (["machine": "GitHub runner (virtual Mac)", "first_responder": setup, "key_window": keyWin,
                 "scribe_in_front": front, "post_event_access": access, "landed": landed, "note": note], fail)
    }

    static func browsers() -> [String: Any] {
        var out: [String: Any] = [:]
        for (name, id) in [("firefox", "org.mozilla.firefox"), ("chrome", "com.google.Chrome"), ("safari", "com.apple.Safari")] {
            out[name] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
        }
        out["paste_into_browser"] = "not run: posting keys into another app needs Accessibility, which GitHub's runner can't grant to Scribe"
        return out
    }
}
