// SelfTest083.swift
// `Scribe --selftest --suite targeted`: 0.8.3 "paste everywhere" (TextInserter / FocusTarget).
//   plan        – what Scribe does for each kind of focus: Firefox/Chrome/Electron-style probes
//                 (no element, the window, the app, a web area, a list) must PASTE; only a missing
//                 Accessibility permission copies; only a password field is skipped
//   events      – the ⌘V events: ⌘ + left-⌘ device bit on ⌘↓ V↓ V↑, nothing on ⌘↑, never ⌥
//   modifiers   – the "is a key still held" test used before ⌘V (right ⌥ hold key, ⌃⌥Space)
//   restore     – old clipboard put back after 600 ms (900 ms in browsers/Electron)
//   log         – exactly one "paste:" line per insertion in scribe.log, without the text
//   runner      – the real insert() on the runner, and (when the runner trusts Scribe for
//                 Accessibility, as macos-26 did) real pastes into TextEdit (⌘V and type mode),
//                 Firefox (also with right ⌥ still held) and Chrome. GitHub runner = virtual Mac.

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
        // The pasted text is promised to the pasteboard, so Scribe sees when it's read.
        let pr = await MainActor.run { () -> [String: Any] in
            let pb = NSPasteboard(name: NSPasteboard.Name("com.blackhawk12222.Scribe.selftest083"))
            guard let p = TextInserter.writePromised("promise probe", to: pb) else { return ["promised": false] }
            let unread = p.firstRead == nil
            let got = pb.string(forType: .string)
            return ["promised": true, "unread_before_read": unread, "read_noted": p.firstRead != nil, "text_ok": got == "promise probe"]
        }
        out["promise"] = pr
        if (pr["promised"] as? Bool) == true, (pr["text_ok"] as? Bool) != true { fail.append("promise: the promised text didn't read back") }
        log("v083: plan + events checked (\(fail.count) failed)")
        let l = await logCheck(); out["log_and_runner_insert"] = l.0; fail += l.1
        log("v083: log + runner insert checked (outcome \(l.0["runner_outcome"] ?? "?"))")
        let w = await appPasteCheck(); out["real_apps_runner"] = w.0; fail += w.1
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

    /// Results crossing tasks ([String: Any] isn't Sendable).
    final class Box: @unchecked Sendable {
        var out: [String: Any] = [:]
        var fail: [String] = []
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    /// Run `body`, but return after `seconds` even if it never finishes (a launched app showing a
    /// dialog must not hang the whole self-test). Returns false on timeout.
    static func withDeadline(_ seconds: Double, _ body: @escaping @Sendable () async -> Void) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let once = Once()
            Task { await body(); if once.first() { c.resume(returning: true) } }
            Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); if once.first() { c.resume(returning: false) } }
        }
    }

    // MARK: Real apps on the runner (TextEdit, Firefox, Chrome)
    //
    // The macos-26 runner turned out to trust Scribe for Accessibility (run 46998367297), so the
    // real thing can run: the app in front, the real FocusTracker probe, TextInserter.insert, a real
    // ⌘V. TextEdit (an NSTextView) is read back through Accessibility. The browsers load a local
    // page whose full-window <textarea> copies its value into the page title on every input, and
    // the window title is read through Accessibility (works even when the page's own
    // accessibility is off). Firefox also runs with right ⌥ held when insert() starts and released
    // 300 ms later, like letting go of the hold key.

    static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    static func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func window(of pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        if let w = axElement(app, kAXFocusedWindowAttribute) ?? axElement(app, kAXMainWindowAttribute) { return w }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
              let list = v as? [AXUIElement] else { return nil }
        return list.first
    }

    static func title(of pid: pid_t) -> String? { window(of: pid).flatMap { axString($0, kAXTitleAttribute) } }

    /// Click the middle of the app's window (the page's textarea fills it).
    static func clickCenter(of pid: pid_t) -> Bool {
        guard let w = window(of: pid) else { return false }
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success else { return false }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)
        let p = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height * 0.6)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(60_000)
        }
        return true
    }

    static func waitUntil(_ seconds: Double, _ cond: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await cond() { return true }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return await cond()
    }

    static func launch(_ appURL: URL, args: [String], open urls: [URL] = []) async -> NSRunningApplication? {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        cfg.arguments = args
        cfg.createsNewApplicationInstance = urls.isEmpty
        if urls.isEmpty { return try? await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) }
        return try? await NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: cfg)
    }

    static func pastePage(in dir: URL) -> URL {
        let page = dir.appendingPathComponent("paste.html")
        try? Data("""
        <!doctype html><html><head><meta charset="utf-8"><title>scribe-ready</title>
        <style>html,body{margin:0;height:100%}textarea{position:fixed;inset:0;width:100%;height:100%;font-size:20px}</style></head>
        <body><textarea id="t" autofocus></textarea><script>
        const t=document.getElementById('t');t.focus();let ev=[];
        function upd(){document.title=(t.value.trim()?'got:'+t.value.trim():'scribe-ready')+' |'+ev.join(',')}
        function mark(s){ev.push(s);if(ev.length>10)ev.shift();upd()}
        t.addEventListener('input',()=>upd());
        document.addEventListener('keydown',e=>mark('kd'+(e.metaKey?'M':'')+(e.altKey?'A':'')+(e.ctrlKey?'C':'')+e.key.slice(0,3)),true);
        document.addEventListener('paste',()=>mark('P'),true);
        t.addEventListener('focus',()=>mark('F'));t.addEventListener('blur',()=>mark('B'));
        window.addEventListener('focus',()=>mark('wf'));window.addEventListener('blur',()=>mark('wb'));
        document.addEventListener('mousedown',()=>mark('md'+(document.activeElement===t?'t':'x')),true);
        </script></body></html>
        """.utf8).write(to: page)
        return page
    }

    static func appPasteCheck() async -> ([String: Any], [String]) {
        let trusted = await MainActor.run { Permissions.accessibilityGranted }
        let access = await MainActor.run { TextInserter.postEventAccess }
        var out: [String: Any] = ["machine": "GitHub runner (virtual Mac)", "ax_trusted": trusted, "post_event_access": access]
        guard trusted, access else {
            out["skipped"] = "runner doesn't trust Scribe for Accessibility: real paste into other apps can't run"
            return (out, [])
        }
        var fail: [String] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scribe-paste-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let page = pastePage(in: dir)
        let parts: [(String, Double, @Sendable (Box) async -> Void)] = [
            ("textedit", 60, { box in await textEditPart(box) }),
            ("chrome", 110, { box in await browserPart("chrome", "com.google.Chrome", page: page, dir: dir, box: box) }),
            ("firefox", 120, { box in await browserPart("firefox", "org.mozilla.firefox", page: page, dir: dir, box: box) }),
        ]
        for (name, limit, part) in parts {
            log("v083 apps: \(name) start (front: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"))")
            let box = Box()
            let finished = await withDeadline(limit) { await part(box) }
            if finished {
                for (k, v) in box.out { out[k] = v }
                fail += box.fail
                log("v083 apps: \(name) done\(box.fail.isEmpty ? "" : " — " + box.fail.joined(separator: "; "))")
            } else {
                // A runner-side hang (a first-launch dialog, an app that never loads) is reported, not
                // counted as a paste failure; the remaining apps are skipped so the suite can finish.
                out[name] = ["not_completed": "runner: \(name) step didn't finish in \(Int(limit)) s", "partial": box.out]
                log("v083 apps: \(name) did NOT finish in \(Int(limit)) s (runner) — skipping the rest")
                for id in ["com.apple.TextEdit", "org.mozilla.firefox", "com.google.Chrome"] {
                    for a in NSRunningApplication.runningApplications(withBundleIdentifier: id) { a.forceTerminate() }
                }
                break
            }
        }
        try? FileManager.default.removeItem(at: dir)
        return (out, fail)
    }

    /// TextEdit: ⌘V (type mode off), then type mode on (the Settings test path).
    static func textEditPart(_ box: Box) async {
        let defaults = UserDefaults.standard
        let savedDirect = defaults.object(forKey: "directInsert")
        defer {
            if let savedDirect { defaults.set(savedDirect, forKey: "directInsert") } else { defaults.removeObject(forKey: "directInsert") }
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit") { app.terminate() }
        }
        defaults.set(false, forKey: "directInsert")
        log("v083 apps: textedit ⌘V")
        let te = await TypingTest.run()
        box.out["textedit_cmdV"] = ["ok": te.ok, "method": te.report?.method ?? "none", "message": te.message]
        if !te.ok || te.report?.outcome != .pasted {
            // Does ANY key reach TextEdit right now? On the runner, an app opened by the test is
            // sometimes in front without its window taking keys (Firefox never does). Then the
            // miss is recorded, not counted; if a typed key lands but ⌘V didn't, it counts.
            let typed = await typedKeyReaches()
            box.out["textedit_typed_key_check"] = typed
            if typed == "landed" {
                // 0.8.5: the typed-key check proves TextEdit takes keys NOW; the first ⌘V can come
                // before the new window does (run 47132378829: miss, then the typed key landed).
                // One more real ⌘V; it counts if that misses too. Both results are kept.
                let again = await TypingTest.run()
                box.out["textedit_cmdV_retry"] = ["ok": again.ok, "method": again.report?.method ?? "none", "message": again.message]
                if !again.ok || again.report?.outcome != .pasted {
                    box.fail.append("apps: TextEdit ⌘V didn't land, twice (\(te.message) / \(again.message))")
                } else {
                    log("v083 apps: TextEdit ⌘V landed on the retry (first try came before the window took keys)")
                }
            }
            else { log("v083 apps: TextEdit ⌘V miss not counted (runner: a typed key \(typed) too)") }
        }
        defaults.set(true, forKey: "directInsert")
        log("v083 apps: textedit type mode")
        let te2 = await TypingTest.run()
        box.out["textedit_type_mode"] = ["ok": te2.ok, "method": te2.report?.method ?? "none", "message": te2.message]
        if !te2.ok {
            // 0.8.5: same runner rule as ⌘V above. Type mode fell back to ⌘V because no text box had
            // focus (the runner's system Accessibility window in front, run 47128150650): if a typed
            // key doesn't reach TextEdit either, the miss is recorded, not counted.
            let typedDirect = te2.report?.method.hasPrefix("typed") == true
            var typed = "landed"
            if !typedDirect { typed = await typedKeyReaches() }
            box.out["textedit_type_mode_typed_key_check"] = typed
            if typed == "landed" { box.fail.append("apps: TextEdit type mode didn't land (\(te2.message))") }
            else { log("v083 apps: TextEdit type-mode miss not counted (runner: a typed key \(typed) too)") }
        }
    }

    /// Types "x" into whatever has focus and reads the focused text box back through Accessibility.
    @MainActor static func typedKeyReaches() async -> String {
        guard let t = FocusTracker.capture(), let el = t.element else { return "no focused element" }
        let before = TextInserter.valueOf(el) ?? ""
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_X), keyDown: down)?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if let after = TextInserter.valueOf(el), after != before { return "landed" }
        }
        return "didn't land"
    }

    static func browserArgs(_ name: String, page: URL, profile prof: URL) -> [String] {
        if name == "firefox" {
            try? FileManager.default.createDirectory(at: prof, withIntermediateDirectories: true)
            let prefs = [
                "browser.shell.checkDefaultBrowser\", false", "browser.aboutwelcome.enabled\", false",
                "startup.homepage_welcome_url\", \"\"", "browser.startup.homepage_override.mstone\", \"ignore\"",
                "datareporting.policy.dataSubmissionEnabled\", false", "toolkit.telemetry.reportingpolicy.firstRun\", false",
                "trailhead.firstrun.didSeeAboutWelcome\", true", "browser.tabs.warnOnClose\", false",
                "app.update.disabledForTesting\", true",
            ].map { "user_pref(\"\($0));" }.joined(separator: "\n")
            try? Data(prefs.utf8).write(to: prof.appendingPathComponent("user.js"))
            return ["-no-remote", "-new-instance", "-profile", prof.path, page.absoluteString]
        }
        return ["--user-data-dir=\(prof.path)", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain",
                "--password-store=basic", "--disable-features=Translate,ChromeWhatsNewUI", "--new-window", page.absoluteString]
    }

    static func browserPart(_ name: String, _ bundle: String, page: URL, dir: URL, box: Box) async {
        var row: [String: Any] = [:]
        defer { box.out[name] = row }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
            row["skipped"] = "not installed on this runner"; return
        }
        log("v083 apps: \(name) launching")
        // Started as a plain process: NSWorkspace.openApplication never returned for Firefox on the
        // runner (run 47004589810), so don't wait on LaunchServices.
        guard let exe = Bundle(url: appURL)?.executableURL else { row["skipped"] = "no executable"; return }
        let proc = Process()
        proc.executableURL = exe
        proc.arguments = browserArgs(name, page: page, profile: dir.appendingPathComponent("\(name)-profile"))
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { row["skipped"] = "couldn't start: \(error.localizedDescription)"; return }
        let procPid = proc.processIdentifier
        _ = await waitUntil(20) { NSRunningApplication(processIdentifier: procPid) != nil }
        guard let app = NSRunningApplication(processIdentifier: procPid) else {
            proc.terminate(); row["skipped"] = "process started but never became an app"; return
        }
        let pid = app.processIdentifier
        defer { app.terminate(); let a = app; DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if !a.isTerminated { a.forceTerminate() } } }
        let loaded = await waitUntil(40) { (title(of: pid) ?? "").contains("scribe-ready") }
        row["page_loaded"] = loaded
        log("v083 apps: \(name) page loaded \(loaded) (title \(String((title(of: pid) ?? "none").prefix(40))))")
        if !loaded { row["skipped"] = "page never loaded (title \(title(of: pid) ?? "none"))"; return }
        app.activate()
        let front = await waitUntil(8) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        row["in_front"] = front
        if !front { row["skipped"] = "couldn't bring \(name) to the front"; return }
        _ = clickCenter(of: pid)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let strict = name != "firefox"
        if !strict { row["runner_note"] = "recorded only: the runner's Firefox receives no keyboard or mouse input" }
        for attempt in (name == "firefox" ? ["plain", "right_option_held"] : ["plain"]) {
            let probe = "scribe paste probe \(attempt) \(Int.random(in: 1000...9999))"
            let before = "previous clipboard \(UUID().uuidString.prefix(6))"
            await MainActor.run { _ = TextInserter.write(before, to: .general, transient: false) }
            // Clear the textarea (select all + delete through real keys) for the second run.
            if attempt != "plain" {
                for (key, flags) in [(CGKeyCode(kVK_ANSI_A), CGEventFlags.maskCommand), (CGKeyCode(kVK_Delete), [])] {
                    for down in [true, false] {
                        let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down); e?.flags = flags
                        e?.post(tap: .cghidEventTap); usleep(20_000)
                    }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
                // Right ⌥ down now, up 300 ms later — insert() must wait for it.
                let optDown = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: CGKeyCode(kVK_RightOption), keyDown: true)
                optDown?.type = .flagsChanged
                optDown?.flags = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
                optDown?.post(tap: .cghidEventTap)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    let up = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: CGKeyCode(kVK_RightOption), keyDown: false)
                    up?.type = .flagsChanged
                    up?.flags = []
                    up?.post(tap: .cghidEventTap)
                }
            }
            let target = await MainActor.run { FocusTracker.capture() }
            let start = scribeLogSize()
            let rep = await TextInserter.insert(probe, target: target, restoreClipboard: true)
            let landed = await waitUntil(4) { (title(of: pid) ?? "").contains("got:\(probe)") }
            // The clipboard decision (and the log line) can take up to 3 s when nothing reads it.
            try? await Task.sleep(nanoseconds: landed ? 1_200_000_000 : 2_000_000_000)
            let restored = await MainActor.run { NSPasteboard.general.string(forType: .string) == before }
            let line = newLogLines(since: start).last(where: { $0.contains(" paste: ") })
                .map { $0.split(separator: " ", maxSplits: 1).last.map(String.init) ?? "" } ?? "none"
            row[attempt] = ["probe_saw": "\(target?.role ?? "none")/\(target?.editable.rawValue ?? "none")",
                            "outcome": rep.outcome.rawValue, "landed": landed, "clipboard_restored": restored,
                            "final_title_prefix": String((title(of: pid) ?? "none").prefix(60)), "log": line]
            log("v083 \(name) \(attempt) (runner/virtual Mac): probe \(target?.role ?? "none")/\(target?.editable.rawValue ?? "none"), outcome \(rep.outcome.rawValue), landed \(landed), restored \(restored)")
            if rep.outcome != .pasted { box.fail.append("apps: \(name) \(attempt) outcome \(rep.outcome.rawValue)") }
            // Firefox on the runner gets NO input at all (run 47116399989: a typed key and a click
            // never reach the page either, see diagnostics), so it can't show whether ⌘V lands.
            // It's recorded, not counted; the paste decision for Firefox is checked in the plan matrix.
            guard strict else { continue }
            if !landed { box.fail.append("apps: \(name) \(attempt) ⌘V didn't land (title \(title(of: pid)?.prefix(60) ?? "none"))") }
            if !restored { box.fail.append("apps: \(name) \(attempt) old clipboard not restored") }
            if !line.contains(" read=") { box.fail.append("apps: \(name) \(attempt) no read= in the log line") }
            if attempt == "right_option_held", !line.contains("mods_wait=") { box.fail.append("apps: \(name) no mods_wait in log") }
        }
        row["diagnostics"] = await keyDiagnostics(pid: pid)
        log("v083 \(name) diagnostics (runner/virtual Mac): \(row["diagnostics"] ?? "")")
    }

    /// 0.8.3 diagnostics (not pass/fail): which kinds of synthetic key input reach the page at all.
    /// Each variant puts a fresh probe on the clipboard, sends its keys, and reads the page title
    /// (which also lists the last DOM events the page saw: kd=keydown, P=paste, F/B=focus/blur).
    static func keyDiagnostics(pid: pid_t) async -> [String: Any] {
        var d: [String: Any] = ["front_app": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"]
        func key(_ k: Int, _ down: Bool, _ flags: CGEventFlags, _ src: CGEventSource?, tap: CGEventTapLocation?, pid: pid_t? = nil) {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(k), keyDown: down); e?.flags = flags
            if let pid { e?.postToPid(pid) } else if let tap { e?.post(tap: tap) }
            usleep(15_000)
        }
        func clear() {
            key(kVK_ANSI_A, true, .maskCommand, nil, tap: .cghidEventTap); key(kVK_ANSI_A, false, .maskCommand, nil, tap: .cghidEventTap)
            key(kVK_Delete, true, [], nil, tap: .cghidEventTap); key(kVK_Delete, false, [], nil, tap: .cghidEventTap)
        }
        let cmd = CGEventFlags.maskCommand
        let variants: [(String, (String) -> Void)] = [
            ("typed_x", { _ in key(kVK_ANSI_X, true, [], nil, tap: .cghidEventTap); key(kVK_ANSI_X, false, [], nil, tap: .cghidEventTap) }),
            ("cmdV_flag_only_hid", { _ in
                let s = CGEventSource(stateID: .combinedSessionState)
                key(kVK_ANSI_V, true, cmd, s, tap: .cghidEventTap); key(kVK_ANSI_V, false, cmd, s, tap: .cghidEventTap) }),
            ("cmdV_four_events_session_tap", { _ in
                for e in TextInserter.commandVEvents() { e.post(tap: .cgSessionEventTap); usleep(10_000) } }),
            ("cmdV_four_events_pid", { _ in
                for e in TextInserter.commandVEvents() { e.postToPid(pid); usleep(10_000) } }),
        ]
        for (name, send) in variants {
            clear(); try? await Task.sleep(nanoseconds: 250_000_000)
            let probe = "diag\(Int.random(in: 1000...9999))"
            await MainActor.run { _ = TextInserter.write(probe, to: .general, transient: false) }
            send(probe)
            let want = name == "typed_x" ? "got:x" : "got:\(probe)"
            let ok = await waitUntil(2.5) { (title(of: pid) ?? "").contains(want) }
            d[name] = ["landed": ok, "title": String((title(of: pid) ?? "none").prefix(90))]
        }
        return d
    }

    static func browsers() -> [String: Any] {
        var out: [String: Any] = [:]
        for (name, id) in [("firefox", "org.mozilla.firefox"), ("chrome", "com.google.Chrome"), ("safari", "com.apple.Safari")] {
            out[name] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
        }
        return out
    }
}
