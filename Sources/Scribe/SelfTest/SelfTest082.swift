// SelfTest082.swift
// `Scribe --selftest --suite targeted`: 0.8.2 "starts listening the moment you press".
//   rules       – watchdog decisions, fallback device, plan (Automatic + Bluetooth default), safe names
//   fake_*      – the real MicCapture start/stop/watchdog code on a fake mic (FakeMicBackend):
//                 warm start, rapid presses, a configuration change mid-take and while idle, a dead
//                 USB mic (restart → built-in fallback), every mic dead (problem state), a slow
//                 Bluetooth wake, linger + pre-roll, route changes
//   real_engine – MicCapture on the runner's real input: press→capture-started / first buffer,
//                 rapid presses, a configuration change mid-take, TIMING lines in scribe.log
// GitHub runner = virtual Mac (its input is a virtual device). Fake-mic numbers measure Scribe's
// own code path only. Nothing here is a real-Mac microphone latency.

import AVFoundation
import CoreAudio
import Foundation

/// A pretend microphone. Its "audio" is a clock: sample value = sample index since the fake was
/// made, so the test can see exactly which moments were kept and where a gap is.
final class FakeMicBackend: MicBackend {
    private let lock = NSLock()
    private let q = DispatchQueue(label: "scribe.fakemic", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let t0 = Date()
    private var plan: MicPlan?
    private var onChunk: ((MicChunk) -> Void)?
    private var onConfig: (() -> Void)?
    private var running = false
    private var startedAt = Date()
    private var next = 0
    /// Devices that send nothing.
    var dead: Set<AudioDeviceID> = []
    /// Seconds after start before a device sends audio (a Bluetooth headset waking up).
    var wake: [AudioDeviceID: Double] = [:]
    private(set) var builds = 0
    private(set) var starts = 0

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var openedDevice: AudioDeviceID? { lock.lock(); defer { lock.unlock() }; return plan?.device?.id }

    func setDead(_ d: Set<AudioDeviceID>) { lock.lock(); dead = d; lock.unlock() }
    func setWake(_ w: [AudioDeviceID: Double]) { lock.lock(); wake = w; lock.unlock() }
    var counts: (builds: Int, starts: Int) { lock.lock(); defer { lock.unlock() }; return (builds, starts) }

    func build(_ p: MicPlan, onChunk: @escaping (MicChunk) -> Void, onConfigChange: @escaping () -> Void) throws -> MicBuildInfo {
        teardown()
        lock.lock()
        builds += 1
        plan = p
        self.onChunk = onChunk
        onConfig = onConfigChange
        lock.unlock()
        ensureTimer()
        return MicBuildInfo(description: "fake \(p.label)", explicit: p.explicit)
    }

    func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard onChunk != nil else { throw Recorder.RecorderError.noMicrophone }
        if running { return }
        running = true
        starts += 1
        startedAt = Date()
        next = Int(Date().timeIntervalSince(t0) * 16_000)
    }

    func stop() { lock.lock(); running = false; lock.unlock() }

    func teardown() {
        lock.lock(); running = false; onChunk = nil; onConfig = nil; plan = nil; lock.unlock()
    }

    /// What macOS does: the engine stops, then the configuration-change notification.
    func fireConfigChange() {
        lock.lock(); running = false; let cb = onConfig; lock.unlock()
        cb?()
    }

    func configCallback() -> (() -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return onConfig
    }

    private func ensureTimer() {
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.02, repeating: 0.02)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        lock.lock()
        let now = Int(Date().timeIntervalSince(t0) * 16_000)
        guard running, let p = plan, let cb = onChunk else { next = now; lock.unlock(); return }
        let id = p.device?.id ?? 0
        let w = wake[id] ?? 0
        if dead.contains(id) || Date().timeIntervalSince(startedAt) < w { next = now; lock.unlock(); return }
        let from = next
        next = now
        lock.unlock()
        guard now > from else { return }
        let chunk = (from..<now).map { Float($0) }
        cb(MicChunk(samples: chunk, peak: 0.1, sampleRate: 48_000, channels: 1, formatChanged: false))
    }

    /// Sample index "now" on the fake's clock.
    var clock: Int { Int(Date().timeIntervalSince(t0) * 16_000) }
}

/// Fake devices + default + setting + route-change hook.
final class FakeMicWorld {
    static let builtIn = MicDevice(id: 101, uid: "fake.builtin", name: "MacBook Pro Microphone", transport: kAudioDeviceTransportTypeBuiltIn)
    static let usb = MicDevice(id: 102, uid: "fake.usb", name: "Wireless Microphone", transport: kAudioDeviceTransportTypeUSB)
    static let airpods = MicDevice(id: 103, uid: "fake.bt", name: "Someone’s AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth)
    private let lock = NSLock()
    private var devices: [MicDevice] = [builtIn, usb, airpods]
    private var def: AudioDeviceID? = 101
    private var setting = "auto"
    private var handler: (() -> Void)?
    private var hq: DispatchQueue?

    func set(devices: [MicDevice]? = nil, defaultID: AudioDeviceID? = nil, setting: String? = nil) {
        lock.lock()
        if let devices { self.devices = devices }
        if let defaultID { def = defaultID }
        if let setting { self.setting = setting }
        lock.unlock()
    }

    /// Like Core Audio's listener: the handler runs on the mic queue.
    func routeChanged() {
        lock.lock(); let h = handler, q = hq; lock.unlock()
        if let h, let q { q.async(execute: h) }
    }

    var env: MicEnvironment {
        MicEnvironment(inputs: { [self] in lock.lock(); defer { lock.unlock() }; return devices },
                       defaultID: { [self] in lock.lock(); defer { lock.unlock() }; return def },
                       setting: { [self] in lock.lock(); defer { lock.unlock() }; return setting },
                       watchRoutes: { [self] q, h in
                           lock.lock(); handler = h; hq = q; lock.unlock()
                           return { [weak self] in self?.lock.lock(); self?.handler = nil; self?.lock.unlock() }
                       })
    }
}

enum SelfTest082 {
    static func log(_ s: String) { SelfTest.log(s) }
    static func ms(_ t: Double?) -> Double { ((t ?? -1) * 1000).rounded() }
    static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

    static func start(_ m: MicCapture, pressed: Date = Date()) async -> Error? {
        await withCheckedContinuation { c in m.start(pressedAt: pressed) { c.resume(returning: $0) } }
    }

    /// Largest jump between consecutive clock samples, in ms (0 = nothing lost).
    static func maxGapMs(_ x: [Float]) -> Double {
        var g = 0
        if x.count > 1 { for i in 1..<x.count { g = max(g, Int(x[i] - x[i - 1]) - 1) } }
        return Double(g) / 16
    }

    static func fake(linger: Double = 0) -> (MicCapture, FakeMicBackend, FakeMicWorld) {
        let b = FakeMicBackend(), w = FakeMicWorld()
        let m = MicCapture(backend: b, environment: w.env, name: "fake")
        m.lingerSeconds = linger
        return (m, b, w)
    }

    static func run() async -> ([String: Any], [String]) {
        var out: [String: Any] = ["measured_on": "GitHub Actions macOS runner (virtual Mac). fake_* = Scribe's own code path on a pretend mic; real_engine = the runner's virtual input. Not real-Mac latency."]
        var fail: [String] = []
        let r = rules(); out["rules"] = r.0; fail += r.1
        let tests: [(String, () async -> ([String: Any], [String]))] = [
            ("fake_warm_start", { await warmStart() }), ("fake_rapid_presses", { await rapidPresses() }),
            ("fake_config_change_mid_take", { await configMidTake() }), ("fake_config_change_idle", { await configIdle() }),
            ("fake_dead_usb_mic", { await deadUSB() }), ("fake_all_mics_dead", { await allDead() }),
            ("fake_bluetooth_slow_wake", { await bluetoothWake() }), ("fake_linger_preroll", { await lingerPreRoll() }),
            ("fake_route_change", { await routeChange() }),
            ("fake_stale_config_callback", { await staleConfigCallback() }),
            ("fake_idle_config_burst", { await idleConfigBurst() }),
        ]
        for (name, test) in tests {
            var t = await test()
            // 0.8.3: a fake-mic test whose ONLY failures are timing thresholds gets one more try —
            // the runner is a shared virtual Mac and a single scheduling stall (e.g. 126 ms instead
            // of ~7 ms for the first fake buffer in run 46998367297) isn't Scribe's code. Logic
            // failures never get a retry; both attempts are kept in the results.
            if !t.1.isEmpty, t.1.allSatisfy({ Self.runnerStallOnly($0) }) {
                log("0.8.2 \(name): timing-only miss (\(t.1.joined(separator: "; "))), one retry")
                let first = t
                t = await test()
                t.0["first_attempt"] = first.0
                t.0["first_attempt_failures"] = first.1
            }
            out[name] = t.0; fail += t.1
        }
        let e = await realEngine(); out["real_engine"] = e.0; fail += e.1
        for f in fail { log("0.8.2 FAIL: \(f)") }
        return (out, fail)
    }

    // MARK: Pure rules

    static func rules() -> ([String: Any], [String]) {
        var f: [String] = []
        typealias A = MicWatchdog.Action
        let cases: [(String, A, A)] = [
            ("audio arrived", MicWatchdog.decide(buffers: 3, attempt: 0, bluetooth: false, sinceCapture: 0.25, canFallBack: true), .ok),
            ("no audio at 250 ms → restart", MicWatchdog.decide(buffers: 0, attempt: 0, bluetooth: false, sinceCapture: 0.25, canFallBack: true), .restart),
            ("still none → fallback", MicWatchdog.decide(buffers: 0, attempt: 1, bluetooth: false, sinceCapture: 0.8, canFallBack: true), .fallBack),
            ("none, nothing to fall back to → give up", MicWatchdog.decide(buffers: 0, attempt: 1, bluetooth: false, sinceCapture: 0.8, canFallBack: false), .giveUp),
            ("after fallback → give up", MicWatchdog.decide(buffers: 0, attempt: 2, bluetooth: false, sinceCapture: 1.3, canFallBack: true), .giveUp),
            ("Bluetooth waking → wait", MicWatchdog.decide(buffers: 0, attempt: 0, bluetooth: true, sinceCapture: 0.25, canFallBack: true), .wait(2.75)),
            ("Bluetooth dead at 3 s → built-in", MicWatchdog.decide(buffers: 0, attempt: 0, bluetooth: true, sinceCapture: 3.0, canFallBack: true), .fallBack),
        ]
        var table: [String: String] = [:]
        for (name, got, want) in cases {
            table[name] = "\(got)"
            if got != want { f.append("watchdog rule '\(name)': got \(got), want \(want)") }
        }
        let all = [FakeMicWorld.builtIn, FakeMicWorld.usb, FakeMicWorld.airpods]
        let fb1 = MicWatchdog.fallback(all, defaultID: 102, avoiding: 102)?.id
        let fb2 = MicWatchdog.fallback([FakeMicWorld.usb, FakeMicWorld.airpods], defaultID: 103, avoiding: 102)?.id
        if fb1 != 101 { f.append("fallback from a dead USB mic should be the built-in mic, got \(fb1.map { "\($0)" } ?? "nil")") }
        if fb2 != nil { f.append("no built-in mic + Bluetooth default: no fallback expected (never open a headset as a fallback)") }
        let autoBT = MicWatchdog.plan(all, defaultID: 103, setting: "auto", skip: nil, avoid: nil)
        if autoBT.device?.id != 101 || !autoBT.explicit { f.append("Automatic with AirPods as default input must open the built-in mic explicitly") }
        let skip = MicWatchdog.plan(all, defaultID: 102, setting: "auto", skip: 102, avoid: nil)
        if skip.device?.id != 101 || skip.reason != "skip" { f.append("a mic that sent nothing this session should be skipped for the built-in mic") }
        let names = [MicDevices.safeName("Someone’s AirPods Pro"), MicDevices.safeName("Someone's MacBook Pro Microphone"),
                     MicDevices.safeName("MacBook Pro Microphone"), MicDevices.safeName("Wireless Microphone")]
        if names != ["AirPods Pro", "MacBook Pro Microphone", "MacBook Pro Microphone", "Wireless Microphone"] {
            f.append("safeName: \(names)")
        }
        let res: [String: Any] = ["watchdog": table, "fallback_from_dead_usb": fb1 ?? 0,
                                  "auto_with_bluetooth_default": autoBT.label, "safe_names": names]
        return (res, f)
    }

    // MARK: Fake mic

    static func warmStart() async -> ([String: Any], [String]) {
        let (m, b, _) = fake()
        var f: [String] = []
        m.prepare(); m.drain()
        await sleep(0.1)
        let before = b.counts
        if let e = await start(m) { return (["error": "\(e)"], ["fake warm start: \(e)"]) }
        await sleep(0.3)
        let s = m.stats
        let x = m.stop()
        let after = b.counts
        if after.builds != before.builds { f.append("fake warm start: the press rebuilt the engine (builds \(before.builds) → \(after.builds))") }
        if (s.pressToCapture ?? 9) > 0.05 { f.append("fake warm start: press→capture-started \(ms(s.pressToCapture)) ms > 50") }
        if (s.pressToFirstBuffer ?? 9) > 0.1 { f.append("fake warm start: press→first-buffer \(ms(s.pressToFirstBuffer)) ms > 100") }
        if x.count < 4_000 { f.append("fake warm start: only \(x.count) samples in 0.3 s") }
        return (["press_to_capture_started_ms": ms(s.pressToCapture), "press_to_first_buffer_ms": ms(s.pressToFirstBuffer),
                 "samples": x.count, "max_gap_ms": maxGapMs(x), "builds_at_press": after.builds - before.builds], f)
    }

    static func rapidPresses() async -> ([String: Any], [String]) {
        var f: [String] = []
        var r: [String: Any] = [:]
        for linger in [0.0, 0.3] {
            let (m, b, _) = fake(linger: linger)
            m.prepare()
            var empty = 0
            for i in 0..<30 {
                m.start { _ in }
                if i % 3 == 0 {
                    _ = m.stop()                        // released before the start even ran
                } else {
                    await sleep(0.04)
                    if m.stop().isEmpty { empty += 1 }
                }
                if i % 7 == 0 { _ = m.stop() }          // a stray second release
            }
            // After all that, a normal take must still hear everything.
            _ = await start(m)
            await sleep(0.3)
            let s = m.stats
            let x = m.stop()
            await sleep(linger + 0.15)
            let key = linger > 0 ? "with_linger" : "no_linger"
            r[key] = ["held_presses_with_no_audio": empty, "final_take_samples": x.count, "final_take_restarts": s.restarts,
                      "final_max_gap_ms": maxGapMs(x), "engine_starts": b.counts.starts, "mic_off_afterwards": !b.isRunning] as [String: Any]
            if x.count < 4_000 { f.append("fake rapid presses (\(key)): the take after 30 presses got \(x.count) samples") }
            if maxGapMs(x) > 30 { f.append("fake rapid presses (\(key)): \(maxGapMs(x)) ms gap in the final take") }
            if empty > 2 { f.append("fake rapid presses (\(key)): \(empty) of 20 held presses had no audio") }
            if b.isRunning { f.append("fake rapid presses (\(key)): the mic is still running after the last take (+ linger)") }
            if m.isRunning { f.append("fake rapid presses (\(key)): still marked recording") }
        }
        return (r, f)
    }

    static func configMidTake() async -> ([String: Any], [String]) {
        let (m, b, _) = fake()
        var f: [String] = []
        m.prepare(); m.drain()
        _ = await start(m)
        await sleep(0.2)
        let builds = b.counts.builds
        b.fireConfigChange()
        await sleep(0.4)
        let x = m.stop()
        let gap = maxGapMs(x)
        if b.counts.builds != builds + 1 { f.append("fake config change mid-take: expected one rebuild, got \(b.counts.builds - builds)") }
        if x.count < 8_000 { f.append("fake config change mid-take: \(x.count) samples in 0.6 s (the take stopped listening)") }
        if gap > 80 { f.append("fake config change mid-take: \(gap) ms of audio lost") }
        return (["samples": x.count, "audio_lost_ms": gap, "rebuilds": b.counts.builds - builds], f)
    }

    static func configIdle() async -> ([String: Any], [String]) {
        let (m, b, _) = fake()
        var f: [String] = []
        m.prepare(); m.drain()
        await sleep(0.05)
        let b0 = b.counts.builds
        b.fireConfigChange()
        await sleep(0.5)
        let b1 = b.counts.builds
        _ = await start(m)
        await sleep(0.2)
        let s = m.stats
        let x = m.stop()
        if b1 != b0 + 1 { f.append("fake config change while idle: expected a rebuild ahead of the press, got \(b1 - b0)") }
        if b.counts.builds != b1 { f.append("fake config change while idle: the press still rebuilt") }
        if x.isEmpty { f.append("fake config change while idle: no audio on the next press") }
        return (["rebuilt_before_press": b1 - b0, "press_to_first_buffer_ms": ms(s.pressToFirstBuffer), "samples": x.count], f)
    }

    static func staleConfigCallback() async -> ([String: Any], [String]) {
        let (m, b, _) = fake()
        m.prepare(); m.drain()
        if let error = await start(m) { return ([:], ["fake stale config: start failed: \(error.localizedDescription)"]) }
        defer { _ = m.stop() }
        guard let fromA = b.configCallback() else { return ([:], ["fake stale config: no original callback"]) }
        let initial = b.counts
        b.fireConfigChange(); m.drain()
        let afterReal = b.counts
        guard afterReal.builds == initial.builds + 1, b.isRunning else {
            return ([:], ["fake stale config: genuine stopped graph did not rebuild once"])
        }
        b.stop() // The replacement stopped, but its own notice has not arrived yet.
        fromA(); m.drain()
        let afterStale = b.counts
        let ignored = afterStale.builds == afterReal.builds && afterStale.starts == afterReal.starts
        b.fireConfigChange(); m.drain()
        let recovered = b.counts.builds == afterStale.builds + 1 && b.isRunning
        var failures: [String] = []
        if !ignored { failures.append("fake stale config: retired graph rebuilt or started its replacement") }
        if !recovered { failures.append("fake stale config: replacement did not recover from its own notice") }
        return (["stale_ignored": ignored, "current_recovered": recovered], failures)
    }

    static func idleConfigBurst() async -> ([String: Any], [String]) {
        let (m, b, _) = fake()
        m.prepare(); m.drain()
        let initial = b.counts.builds
        b.fireConfigChange()
        // Wait for the scheduled warm-up (and allow runner scheduling jitter).
        for _ in 0..<15 {
            if b.counts.builds > initial { break }
            await sleep(0.1)
        }
        m.drain()
        let first = b.counts.builds
        b.fireConfigChange(); m.drain()
        await sleep(0.55); m.drain()
        let subsequent = b.counts.builds
        if let error = await start(m) { return ([:], ["fake idle config burst: start failed: \(error.localizedDescription)"]) }
        let resumed = b.isRunning && b.counts.builds == first + 1
        _ = m.stop()
        let bounded = first == initial + 1 && subsequent == first
        var failures: [String] = []
        if !bounded { failures.append("fake idle config burst: expected exactly one warm build before the press") }
        if !resumed { failures.append("fake idle config burst: next take did not rebuild and start") }
        return (["warm_build_bounded": bounded, "next_take_rebuilt": resumed], failures)
    }

    static func deadUSB() async -> ([String: Any], [String]) {
        let (m, b, w) = fake()
        var f: [String] = []
        w.set(defaultID: 102)
        b.setDead([102])
        m.prepare(); m.drain()
        _ = await start(m)
        await sleep(1.5)
        let s = m.stats
        let opened = b.openedDevice
        let x = m.stop()
        if s.restarts < 1 { f.append("fake dead USB mic: the watchdog never restarted") }
        if !s.fellBack || opened != 101 { f.append("fake dead USB mic: didn't fall back to the built-in mic (opened \(opened.map { "\($0)" } ?? "nil"))") }
        if (s.pressToFirstBuffer ?? 9) > 1.3 { f.append("fake dead USB mic: first audio \(ms(s.pressToFirstBuffer)) ms after press (> 1.3 s)") }
        if x.isEmpty { f.append("fake dead USB mic: no audio at all") }
        // The next press goes straight to the built-in mic (the dead one is skipped this session).
        _ = await start(m)
        await sleep(0.2)
        let s2 = m.stats
        _ = m.stop()
        if s2.restarts != 0 || (s2.pressToFirstBuffer ?? 9) > 0.1 { f.append("fake dead USB mic: the next press wasn't instant on the built-in mic (\(ms(s2.pressToFirstBuffer)) ms, \(s2.restarts) restarts)") }
        return (["first_take": ["press_to_first_buffer_ms": ms(s.pressToFirstBuffer), "restarts": s.restarts, "fell_back": s.fellBack,
                                "device": s.device, "samples": x.count] as [String: Any],
                 "next_take_press_to_first_buffer_ms": ms(s2.pressToFirstBuffer), "next_take_device": s2.device], f)
    }

    static func allDead() async -> ([String: Any], [String]) {
        let (m, b, w) = fake()
        var f: [String] = []
        w.set(defaultID: 102)
        b.setDead([101, 102])
        final class Flag: @unchecked Sendable { var at: Date?; var message = "" }
        let flag = Flag()
        m.onProblem = { msg in flag.at = Date(); flag.message = msg }      // main thread
        m.prepare(); m.drain()
        let t0 = Date()
        _ = await start(m, pressed: t0)
        await sleep(2.5)
        let problemAt: Double? = await MainActor.run { flag.at.map { $0.timeIntervalSince(t0) } }
        let msg = await MainActor.run { flag.message }
        _ = m.stop()
        if problemAt == nil { f.append("fake all mics dead: the capsule's problem state was never raised") }
        if let p = problemAt, p < 0.9 { f.append("fake all mics dead: problem raised after \(ms(p)) ms, before trying a restart and the fallback") }
        if !msg.lowercased().contains("no microphone") { f.append("fake all mics dead: message '\(msg)' has no Fix link (needs 'No microphone')") }
        return (["problem_after_ms": ms(problemAt), "message": msg], f)
    }

    static func bluetoothWake() async -> ([String: Any], [String]) {
        let (m, b, w) = fake(linger: 1.0)
        var f: [String] = []
        w.set(defaultID: 103, setting: "fake.bt")             // AirPods picked on purpose
        b.setWake([103: 1.5])
        m.prepare(); m.drain()
        let builtAtLaunch = b.counts.builds
        _ = await start(m)
        await sleep(2.0)
        let s = m.stats
        let x = m.stop()
        if builtAtLaunch != 0 { f.append("fake Bluetooth: the headset mic was built/opened before any press") }
        if s.restarts != 0 || s.fellBack { f.append("fake Bluetooth: the watchdog restarted a headset that was still waking (\(s.restarts) restarts)") }
        if let t = s.pressToFirstBuffer, t < 1.4 || t > 1.8 { f.append("fake Bluetooth: first audio at \(ms(t)) ms, expected ~1500") }
        if s.pressToFirstBuffer == nil || x.isEmpty { f.append("fake Bluetooth: no audio") }
        if b.isRunning || b.openedDevice != nil { f.append("fake Bluetooth: the headset mic wasn't let go right after the take (no linger on Bluetooth)") }
        return (["press_to_first_buffer_ms": ms(s.pressToFirstBuffer), "restarts": s.restarts, "released_after_take": !b.isRunning], f)
    }

    static func lingerPreRoll() async -> ([String: Any], [String]) {
        let (m, b, _) = fake(linger: 1.0)
        var f: [String] = []
        m.prepare(); m.drain()
        _ = await start(m)
        await sleep(0.3)
        _ = m.stop()
        await sleep(0.6)
        let starts = b.counts.starts
        let clockAtPress = b.clock
        _ = await start(m)
        await sleep(0.3)
        let s = m.stats
        let x = m.stop()
        let preMs = Double(s.preRollSamples) / 16
        let firstMsBeforePress = x.first.map { Double(clockAtPress - Int($0)) / 16 } ?? -1
        if b.counts.starts != starts { f.append("fake linger: the second press restarted the engine instead of using the running mic") }
        if preMs < 350 || preMs > 420 { f.append("fake linger: pre-roll \(preMs) ms, expected ~400") }
        if firstMsBeforePress < 330 || firstMsBeforePress > 450 { f.append("fake linger: the take starts \(firstMsBeforePress) ms before the press, expected ~400") }
        if maxGapMs(x) > 30 { f.append("fake linger: \(maxGapMs(x)) ms gap between pre-roll and the take") }
        if (s.pressToCapture ?? 9) > 0.02 { f.append("fake linger: press→capture-started \(ms(s.pressToCapture)) ms") }
        await sleep(1.2)
        if b.isRunning { f.append("fake linger: the mic was still on 1.2 s after the take (linger 1.0 s)") }
        return (["pre_roll_ms": preMs, "take_starts_before_press_ms": firstMsBeforePress, "press_to_capture_started_ms": ms(s.pressToCapture),
                 "mic_off_after_linger": !b.isRunning], f)
    }

    static func routeChange() async -> ([String: Any], [String]) {
        let (m, b, w) = fake()
        var f: [String] = []
        m.prepare(); m.drain()
        await sleep(0.05)
        // Idle: a USB mic becomes the default → rebuilt before the next press.
        let b0 = b.counts.builds
        w.set(defaultID: 102)
        w.routeChanged()
        await sleep(0.5)
        let idleRebuilt = b.counts.builds - b0
        if idleRebuilt != 1 || b.openedDevice != 102 { f.append("fake route change idle: expected a rebuild on the new default (rebuilds \(idleRebuilt))") }
        // Mid-take, device still there: finish on the same mic.
        _ = await start(m)
        await sleep(0.2)
        let b1 = b.counts.builds
        w.set(defaultID: 101)
        w.routeChanged()
        await sleep(0.2)
        if b.counts.builds != b1 { f.append("fake route change mid-take: switched mics mid-sentence although the mic was still there") }
        // Mid-take, the mic is unplugged: switch to the built-in mic and keep going.
        w.set(devices: [FakeMicWorld.builtIn, FakeMicWorld.airpods])
        w.routeChanged()
        await sleep(0.3)
        let x = m.stop()
        if b.openedDevice != 101 { f.append("fake route change: didn't switch to the built-in mic when the USB mic went away") }
        // samples before the unplug + after: the gap is the time the fake mic was "gone" (~0) plus the rebuild
        let gap = maxGapMs(x)
        if gap > 80 { f.append("fake route change: \(gap) ms lost when the USB mic went away") }
        return (["idle_rebuilds": idleRebuilt, "mid_take_samples": x.count, "unplug_audio_lost_ms": gap], f)
    }

    // MARK: Real engine (the runner's virtual input)

    static func realEngine() async -> ([String: Any], [String]) {
        var r: [String: Any] = ["note": "runner's virtual input device; not a real Mac microphone"]
        var f: [String] = []
        guard await MainActor.run(body: { Permissions.microphoneGranted }) else {
            return (["skipped": "no microphone permission on the runner"], [])
        }
        r["device"] = MicDevices.current().map { "\(MicDevices.safeName($0.name)) [\(MicDevices.transportName($0.transport))]" } ?? "none"
        let backend = EngineMicBackend()
        let m = MicCapture(backend: backend, name: "selftest")
        m.lingerSeconds = 0.5
        m.prepare(); m.drain()
        await sleep(0.3)
        func take(_ hold: Double) async -> [String: Any] {
            let t = Date()
            if let e = await start(m, pressed: t) { f.append("real engine: start failed: \(e)"); return ["error": "\(e)"] }
            await sleep(hold)
            let s = m.stats
            let x = m.stop()
            return ["press_to_capture_started_ms": ms(s.pressToCapture), "press_to_first_buffer_ms": ms(s.pressToFirstBuffer),
                    "buffers": s.buffers, "restarts": s.restarts, "fell_back": s.fellBack, "pre_roll_ms": s.preRollSamples / 16,
                    "seconds_kept": Double(x.count) / 16_000]
        }
        var cold: [[String: Any]] = []
        for _ in 0..<3 { cold.append(await take(0.6)); await sleep(0.8) }         // > linger: engine off between
        r["cold_presses"] = cold
        var quick: [[String: Any]] = []
        for _ in 0..<3 { quick.append(await take(0.4)); await sleep(0.1) }        // within the linger
        r["quick_presses"] = quick
        // Configuration change mid-take: macOS stops the engine and posts the notification.
        _ = await start(m)
        await sleep(0.4)
        let before = m.stats.buffers
        m.drain()
        backend.simulateConfigurationChange()
        await sleep(0.6)
        let after = m.stats.buffers
        let x = m.stop()
        r["config_change_mid_take"] = ["buffers_before": before, "buffers_after_change": after - before,
                                       "seconds_kept": Double(x.count) / 16_000] as [String: Any]
        let anyAudio = (cold + quick).contains { ($0["buffers"] as? Int ?? 0) > 0 }
        r["runner_input_sent_audio"] = anyAudio
        if anyAudio, after - before <= 0 { f.append("real engine: no audio after a configuration change mid-take (the old 'never listens' bug)") }
        await sleep(0.7)
        if m.engineRunning { f.append("real engine: the mic still runs after the take + linger") }
        // TIMING lines in scribe.log.
        try? await Task.sleep(nanoseconds: 300_000_000)                           // the log queue is async
        let tail = (try? String(contentsOf: AppLog.url, encoding: .utf8))?.split(separator: "\n").suffix(120) ?? []
        let timing = tail.filter { $0.contains("TIMING selftest") }
        r["timing_lines"] = timing.suffix(12).map { line -> String in
            // drop the ISO timestamp
            let parts = line.split(separator: " ", maxSplits: 1)
            return parts.count == 2 ? String(parts[1]) : String(line)
        }
        if !timing.contains(where: { $0.contains("press→capture-started") }) { f.append("real engine: no 'press→capture-started' TIMING line in scribe.log") }
        if anyAudio, !timing.contains(where: { $0.contains("press→first-buffer") }) { f.append("real engine: no 'press→first-buffer' TIMING line in scribe.log") }
        if tail.contains(where: { $0.contains("TIMING") && $0.contains("’s ") }) { f.append("real engine: a TIMING line has a person's name in a device name") }
        return (r, f)
    }

    /// 0.8.3: failures a single runner scheduling stall can cause on the fake mic (a threshold in
    /// ms, a "next press" that was slow with 0 restarts, one extra tap rebuild). Get one retry.
    static func runnerStallOnly(_ f: String) -> Bool {
        f.contains(" ms > ") || (f.contains("wasn't instant") && f.contains(" 0 restarts)"))
            || f.hasSuffix("expected one rebuild, got 2")
    }
}
