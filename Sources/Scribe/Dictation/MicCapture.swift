// MicCapture.swift
// Records the microphone into memory (not a file) for dictation.
// Same idea as Audio/Recorder.swift, minus the WAV file and minus Apple's voice
// processing (voice processing takes longer to start and would clip your first word).
//
// History (kept short; details in the git log):
//  • 0.7.2: the engine + converter + tap are built once and reused; start/stop run on a private
//    queue, never the main thread. The mic is OFF between dictations.
//  • 0.7.5: the mic is chosen by MicDevices (Automatic = the built-in mic when the default input is
//    Bluetooth). A Bluetooth mic is never warmed up ahead of time and is let go after every take
//    (opening it switches AirPods & co. to their low-quality call mode).
//  • 0.7.7: tap with format nil + a converter that follows each buffer's real format (USB receivers).
//
// 0.8.2 "starts listening the moment you press":
//  • Capture comes first. The press starts the mic before anything else (the speech models may still
//    be loading; the audio is kept and handed over on release, never dropped).
//  • The engine stays built and prepared between takes, and is rebuilt AHEAD of the next press when
//    macOS changes the audio setup (AVAudioEngineConfigurationChange) or the default input/device
//    list changes (Core Audio listeners). Before, those only set a flag, so the next press paid a
//    full rebuild — and a configuration change DURING a take stopped the engine for good (the take
//    "never listened"). Now a change during a take rebuilds the tap and restarts at once, keeping
//    the audio recorded so far.
//  • Watchdog: no audio buffers 250 ms after capture started → rebuild + restart the same mic; still
//    nothing 750 ms later → fall back to the built-in mic (or the system default); still nothing →
//    `onProblem` (the capsule shows "No microphone sound"). A Bluetooth mic gets 3 s to wake first.
//  • Short linger (dictation only, `lingerSeconds`): the mic keeps running ~1.5 s after a take, so a
//    quick next press (double-tap hands-free, a retry) starts instantly and keeps the 0.4 s before the
//    press (pre-roll). Not on a Bluetooth mic. The orange mic dot shows during the linger; it is not
//    on between dictations otherwise.
//  • scribe.log "TIMING" lines: press→capture-started, press→first-buffer, watchdog restarts and
//    fallbacks, config/route rebuilds, with the device (name without the owner's name, transport).
//  • The engine is behind `MicBackend`, so the self-test drives the same start/stop/watchdog code
//    with a fake mic (dead devices, config changes, rapid presses) on top of the real-engine check.

import AVFoundation
import CoreAudio
import os

/// One slice of mic audio from the backend's tap (audio thread). `samples` is 16 kHz mono and can
/// be empty while the converter primes; `peak` is the input's peak.
struct MicChunk {
    var samples: [Float]
    var peak: Float
    var sampleRate: Double
    var channels: Int
    var formatChanged: Bool
}

/// Which device to open, and how.
struct MicPlan: Equatable {
    /// The device that will actually be opened (nil = whatever the system default is; none found).
    var device: MicDevice?
    /// select it with setDeviceID (it is not the system default input).
    var explicit: Bool
    /// "setting", "skip" (a device that sent nothing earlier this session) or "fallback".
    var reason: String
    var bluetooth: Bool { device?.isBluetooth ?? false }
    var key: String { "\(device?.id ?? 0)/\(explicit)" }
    var label: String {
        guard let d = device else { return "system default" }
        return "\(MicDevices.safeName(d.name)) [\(MicDevices.transportName(d.transport))]"
    }
}

struct MicBuildInfo {
    var description: String
    var explicit: Bool
}

/// The audio engine under MicCapture. The real one is EngineMicBackend; the self-test uses a fake.
/// All calls come from MicCapture's queue.
protocol MicBackend: AnyObject {
    /// Tear down whatever was built and build for `plan`: input, tap (calls `onChunk` on the audio
    /// thread), prepared unless Bluetooth. `onConfigChange` may be called on any thread.
    func build(_ plan: MicPlan, onChunk: @escaping (MicChunk) -> Void,
               onConfigChange: @escaping () -> Void) throws -> MicBuildInfo
    func start() throws
    func stop()
    func teardown()
    var isRunning: Bool { get }
}

/// Where MicCapture reads devices and the setting from (the self-test swaps in fakes).
struct MicEnvironment {
    var inputs: () -> [MicDevice]
    var defaultID: () -> AudioDeviceID?
    var setting: () -> String
    /// Calls the handler on the given queue when the default input or the device list changes.
    var watchRoutes: (DispatchQueue, @escaping () -> Void) -> (() -> Void)

    static let system = MicEnvironment(inputs: { MicDevices.inputs() }, defaultID: { MicDevices.defaultInputID() },
                                       setting: { MicDevices.setting }, watchRoutes: { MicDevices.watchRoutes($0, $1) })
}

/// 0.8.2: what to do when a take has no audio yet. Pure, so the self-test checks it.
enum MicWatchdog {
    enum Action: Equatable { case ok, wait(Double), restart, fallBack, giveUp }
    static let firstCheck = 0.25
    /// After a restart: how long to wait before trying another mic (a USB interface can be slow to wake).
    static let recheck = 0.75
    /// A Bluetooth headset mic switching to its call mode can take 1-2 s to send audio.
    static let bluetoothPatience = 3.0

    /// `attempt`: 0 = first start, 1 = after a restart, 2 = after a fallback.
    static func decide(buffers: Int, attempt: Int, bluetooth: Bool, sinceCapture: Double, canFallBack: Bool) -> Action {
        if buffers > 0 { return .ok }
        switch attempt {
        case 0:
            if bluetooth {
                if sinceCapture < bluetoothPatience - 0.02 { return .wait(bluetoothPatience - sinceCapture) }
                return canFallBack ? .fallBack : .restart
            }
            return .restart
        case 1: return canFallBack ? .fallBack : .giveUp
        default: return .giveUp
        }
    }

    /// The device to fall back to when `dead` sends nothing: the built-in mic, else the system
    /// default (if it isn't Bluetooth). nil = nothing else to try.
    static func fallback(_ all: [MicDevice], defaultID: AudioDeviceID?, avoiding dead: AudioDeviceID?) -> MicDevice? {
        if let b = all.first(where: { $0.isBuiltIn && $0.id != dead }) { return b }
        if let d = all.first(where: { $0.id == defaultID && $0.id != dead && !$0.isBluetooth }) { return d }
        return nil
    }

    /// The plan for the current setting, devices and default.
    /// `skip`: a device that sent nothing earlier this session; `avoid`: the device that just failed.
    static func plan(_ all: [MicDevice], defaultID: AudioDeviceID?, setting: String,
                     skip: AudioDeviceID?, avoid: AudioDeviceID?) -> MicPlan {
        let chosen = MicDevices.choose(all, defaultID: defaultID, setting: setting)
        var dev = chosen
        var reason = "setting"
        let dead: AudioDeviceID? = avoid ?? ((chosen != nil && chosen?.id == skip) ? skip : nil)
        if let dead, let fb = fallback(all, defaultID: defaultID, avoiding: dead) {
            dev = fb
            reason = avoid != nil ? "fallback" : "skip"
        }
        let explicit = dev != nil && dev?.id != defaultID
        return MicPlan(device: dev, explicit: explicit, reason: reason)
    }
}

final class MicCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "scribe.mic", qos: .userInteractive)
    private static let logQueue = DispatchQueue(label: "scribe.mic.log", qos: .utility)
    private let backend: MicBackend
    private let env: MicEnvironment
    private let name: String

    /// Seconds the mic keeps running after a take (0 = off at once). See the header.
    var lingerSeconds: Double = 0
    static let preRollSeconds = 0.4
    private static let ringMax = Int(preRollSeconds * 16_000)
    /// At most this many rebuilds per take from configuration changes (a device that keeps
    /// changing its setup must not loop forever).
    static let maxConfigRebuildsPerTake = 4

    // ---- touched only on `queue` ----
    private var builtPlan: MicPlan?
    private var needsRebuild = false
    private var skipDevice: AudioDeviceID?
    /// The engine should be running: a take, or the linger after one.
    private var engineWanted = false
    private var lingerGen = 0
    private var idleGen = 0
    private var routeRemover: (() -> Void)?
    private var attempt = 0
    private var configRebuilds = 0
    private var graphGeneration = 0
    /// Each scheduled watchdog check carries this; a newer schedule (after a rebuild) cancels older checks.
    private var watchdogGen = 0
    // A prepared graph can itself emit a configuration change. Warm once per idle period.
    private var idleConfigWarmUsed = false

    // ---- under `lock` (the audio thread touches these too) ----
    private let lock = NSLock()
    private var running = false
    private var take = 0
    private var samples: [Float] = []
    private var ring: [Float] = []
    private var firstBufferPending = false
    private var pressAt: Date?
    private var captureAt: Date?
    private var firstAt: Date?
    private var buffers = 0
    /// `buffers` when the engine was last (re)started this take: the watchdog counts from here.
    private var buffersAtStart = 0
    private var peak: Float = 0
    private var format = ""
    private var formatChanges = 0
    private var restarts = 0
    private var fellBack = false
    private var preRollUsed = 0
    private var device = "-"
    private var levelSum: Float = 0
    private var levelN = 0

    /// Called (on the main thread) about 10 times a second with a 0...1 loudness, for the pill's bars.
    var onLevel: ((Float) -> Void)?
    /// Called on the AUDIO thread with each new slice of 16 kHz audio (for the live voice detector).
    var onSamples: (([Float]) -> Void)?
    /// Called (on the main thread) once per take, when the first slice of real mic audio arrives.
    var onFirstAudio: (() -> Void)?
    /// 0.8.2: called (on the main thread) when no audio arrives even after a restart and a fallback.
    var onProblem: ((String) -> Void)?

    init(backend: MicBackend = EngineMicBackend(), environment: MicEnvironment = .system, name: String = "dictation") {
        self.backend = backend
        self.env = environment
        self.name = name
    }

    deinit { routeRemover?() }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private static func log(_ s: String) { logQueue.async { AppLog.log(s) } }
    private static func ms(_ t: TimeInterval) -> String { String(format: "%.0f ms", t * 1000) }

    // MARK: Diagnostics for the self-test

    struct TakeStats {
        var take: Int
        var pressToCapture: Double?
        var pressToFirstBuffer: Double?
        var buffers: Int
        var restarts: Int
        var fellBack: Bool
        var preRollSamples: Int
        var device: String
    }

    /// The current (or last) take's numbers.
    var stats: TakeStats {
        lock.lock(); defer { lock.unlock() }
        let p = pressAt
        return TakeStats(take: take, pressToCapture: p.flatMap { s in captureAt.map { $0.timeIntervalSince(s) } },
                         pressToFirstBuffer: p.flatMap { s in firstAt.map { $0.timeIntervalSince(s) } },
                         buffers: buffers, restarts: restarts, fellBack: fellBack, preRollSamples: preRollUsed, device: device)
    }

    /// The engine is running (a take or the linger).
    var engineRunning: Bool { queue.sync { backend.isRunning } }

    /// Wait until everything queued on the mic queue has run (self-test).
    func drain() { queue.sync {} }

    // MARK: Plan + build (queue)

    private func installRouteWatch() {
        guard routeRemover == nil else { return }
        routeRemover = env.watchRoutes(queue) { [weak self] in self?.routeChanged() }
    }

    private func currentPlan(avoid: AudioDeviceID? = nil) -> MicPlan {
        MicWatchdog.plan(env.inputs(), defaultID: env.defaultID(), setting: env.setting(), skip: skipDevice, avoid: avoid)
    }

    private func needsBuild(for p: MicPlan) -> Bool { builtPlan == nil || needsRebuild || builtPlan?.key != p.key }

    private func build(_ p: MicPlan, why: String) throws {
        let t0 = Date()
        graphGeneration += 1
        let generation = graphGeneration
        let info = try backend.build(p, onChunk: { [weak self] c in self?.handle(c) }, onConfigChange: { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard generation == self.graphGeneration, self.builtPlan != nil else { return }
                self.configChanged()
            }
        })
        builtPlan = p
        needsRebuild = false
        lock.lock(); device = p.label; lock.unlock()
        Self.log("\(name) mic: \(info.description)\(p.bluetooth ? " (Bluetooth: opened only while dictating)" : ""), path=\(info.explicit ? "selected" : "system default"), reason=\(p.reason), setting=\(env.setting()), built in \(Self.ms(Date().timeIntervalSince(t0))) (\(why))")
    }

    /// Start the engine; one rebuild + retry when it fails (a stale graph after a device change).
    private func startBackend() throws {
        if backend.isRunning { return }
        do { try backend.start() } catch {
            Self.log("\(name) mic: engine start failed (\((error as NSError).domain) \((error as NSError).code)); rebuilding once")
            try build(builtPlan ?? currentPlan(), why: "start failed")
            do { try backend.start() } catch {
                Self.log("\(name) mic: engine start failed again (\((error as NSError).domain) \((error as NSError).code))")
                throw error
            }
        }
    }

    /// Build the engine ahead of time (the mic stays off). Safe to call many times.
    func prepare() {
        queue.async { [self] in
            installRouteWatch()
            prepareOnQueue(why: "prepare")
        }
    }

    private func prepareOnQueue(why: String) {
        guard !engineWanted else { return }
        let p = currentPlan()
        guard !p.bluetooth else { return }              // never warm a headset mic
        if needsBuild(for: p) { try? build(p, why: why) }
    }

    // MARK: Start / stop

    /// Start recording. Returns at once; the mic starts on the mic queue. `completion` runs on the
    /// main thread with nil (recording) or the error. `pressedAt`: when the key went down (TIMING).
    func start(pressedAt: Date = Date(), completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock(); samples.removeAll(keepingCapacity: true); firstBufferPending = true; lock.unlock()
        queue.async { [self] in
            do {
                try beginOnQueue(pressedAt)
                DispatchQueue.main.async { completion(nil) }
            } catch {
                Self.log("\(name) mic: couldn't start (\(error.localizedDescription))")
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    /// Start and wait until the mic runs (voice enrollment / Test my voice, which aren't timing-critical).
    func start() throws {
        lock.lock(); samples.removeAll(keepingCapacity: true); firstBufferPending = true; lock.unlock()
        let pressed = Date()
        try queue.sync { try beginOnQueue(pressed) }
    }

    private func beginOnQueue(_ pressed: Date) throws {
        installRouteWatch()
        lingerGen += 1                                  // a pending linger stop no longer applies
        idleConfigWarmUsed = false
        let p = currentPlan()
        let warm = backend.isRunning && !needsBuild(for: p)
        if !warm, needsBuild(for: p) { try build(p, why: "press") }
        guard builtPlan != nil else { throw Recorder.RecorderError.noMicrophone }
        lock.lock()
        take += 1
        pressAt = pressed; captureAt = nil; firstAt = nil
        buffers = 0; buffersAtStart = 0; peak = 0; format = ""; formatChanges = 0
        restarts = 0; fellBack = false; levelSum = 0; levelN = 0
        preRollUsed = 0
        if warm, !ring.isEmpty {
            // The mic was still running (linger): keep the moment just before the press.
            let pre = Array(ring.suffix(Self.ringMax))
            samples.append(contentsOf: pre)
            preRollUsed = pre.count
            onSamples?(pre)                             // under the lock: stays ahead of the next slice
        }
        ring.removeAll(keepingCapacity: true)
        running = true                                  // before start: keep the very first buffer
        let myTake = take
        lock.unlock()
        attempt = 0
        configRebuilds = 0
        engineWanted = true
        do { try startBackend() } catch {
            lock.lock(); running = false; lock.unlock()
            engineWanted = false
            throw error
        }
        let now = Date()
        lock.lock(); captureAt = now; let dev = device; let pre = preRollUsed; lock.unlock()
        Self.log("TIMING \(name) take \(myTake): press→capture-started \(Self.ms(now.timeIntervalSince(pressed))) (device \(dev), \(warm ? "warm: mic was still running" : "engine started"), pre-roll \(pre / 16) ms)")
        scheduleWatchdog(after: MicWatchdog.firstCheck)
    }

    /// Key down → first audio buffer of the newest take (nil = no audio came), for TIMING lines.
    var pressToFirstAudioMs: Double? {
        lock.lock(); defer { lock.unlock() }
        guard let p = pressAt, let f = firstAt else { return nil }
        return f.timeIntervalSince(p) * 1000
    }

    /// Stop and hand back everything recorded (16 kHz mono). Waits for a start still in progress.
    func stop() -> [Float] {
        queue.sync {
            lock.lock(); running = false; lock.unlock()
            let bt = builtPlan?.bluetooth ?? false
            if lingerSeconds > 0, !bt, backend.isRunning {
                lingerGen += 1
                let g = lingerGen
                queue.asyncAfter(deadline: .now() + lingerSeconds) { [self] in
                    guard g == lingerGen, !isRunning else { return }
                    backend.stop()                      // stop() not pause(): the mic really turns off
                    engineWanted = false
                    lock.lock(); ring.removeAll(keepingCapacity: true); lock.unlock()
                    if needsRebuild { prepareOnQueue(why: "after linger") }
                }
            } else {
                backend.stop()
                engineWanted = false
                // A Bluetooth headset mic: let go of it completely so the headset returns to music mode.
                if bt { backend.teardown(); builtPlan = nil }
                else if needsRebuild { scheduleIdleRebuild(why: "after take") }   // not inside stop(): it blocks the caller
            }
        }
        lock.lock(); defer { lock.unlock() }
        if let p = pressAt, take > 0 {
            let first = firstAt.map { Self.ms($0.timeIntervalSince(p)) } ?? "never"
            Self.log("\(name) take \(take): first audio \(first) after press, \(buffers) buffers, peak \(String(format: "%.4f", peak)), format \(format.isEmpty ? "-" : format), format changes \(formatChanges), restarts \(restarts)\(fellBack ? ", fell back to another mic" : ""), device \(device)")
        }
        let out = samples
        samples = []
        return out
    }

    // MARK: Audio thread

    private func handle(_ c: MicChunk) {
        lock.lock()
        guard running else {
            // Lingering after a take: keep only the last moment, for the next press's pre-roll.
            if !c.samples.isEmpty {
                ring.append(contentsOf: c.samples)
                if ring.count > Self.ringMax * 2 { ring.removeFirst(ring.count - Self.ringMax) }
            }
            lock.unlock()
            return
        }
        buffers += 1
        peak = max(peak, c.peak)
        var firstLine: String?
        if firstAt == nil {
            let now = Date()
            firstAt = now
            format = "\(Int(c.sampleRate)) Hz × \(c.channels) ch"
            if let p = pressAt {
                firstLine = "TIMING \(name) take \(take): press→first-buffer \(Self.ms(now.timeIntervalSince(p))) (device \(device), \(format)\(restarts > 0 ? ", after \(restarts) restart(s)" : ""))"
            }
        }
        if c.formatChanged {
            formatChanges += 1
            format = "\(Int(c.sampleRate)) Hz × \(c.channels) ch"
        }
        guard !c.samples.isEmpty else { lock.unlock(); if let firstLine { Self.log(firstLine) }; return }
        samples.append(contentsOf: c.samples)
        let first = firstBufferPending
        firstBufferPending = false
        onSamples?(c.samples)                           // under the lock: keeps the order with the pre-roll
        levelSum += c.samples.reduce(0) { $0 + $1 * $1 }
        levelN += c.samples.count
        var level: Float?
        if levelN >= 1_600 {                            // ~10 updates a second whatever the buffer size
            let rms = sqrt(levelSum / Float(levelN))
            level = min(1, max(0, (20 * log10(max(rms, 1e-6)) + 60) / 60))
            levelSum = 0; levelN = 0
        }
        lock.unlock()
        if let firstLine { Self.log(firstLine) }
        if first { DispatchQueue.main.async { self.onFirstAudio?() } }
        if let level { DispatchQueue.main.async { self.onLevel?(level) } }
    }

    // MARK: Watchdog (queue)

    private func scheduleWatchdog(after s: Double) {
        lock.lock(); let myTake = take; lock.unlock()
        watchdogGen += 1
        let g = watchdogGen
        queue.asyncAfter(deadline: .now() + s) { [weak self] in
            guard let self, g == self.watchdogGen else { return }   // superseded by a later rebuild's check
            self.watchdog(myTake)
        }
    }

    private func watchdog(_ myTake: Int) {
        lock.lock()
        guard running, take == myTake else { lock.unlock(); return }
        let fresh = buffers - buffersAtStart
        let since = captureAt.map { Date().timeIntervalSince($0) } ?? 0
        let pressed = pressAt
        let dev = device
        lock.unlock()
        let bt = builtPlan?.bluetooth ?? false
        let all = env.inputs()
        let dead = builtPlan?.device?.id
        let canFB = MicWatchdog.fallback(all, defaultID: env.defaultID(), avoiding: dead) != nil
        let action = MicWatchdog.decide(buffers: fresh, attempt: attempt, bluetooth: bt, sinceCapture: since, canFallBack: canFB)
        let at = pressed.map { Self.ms(Date().timeIntervalSince($0)) } ?? "?"
        switch action {
        case .ok:
            return
        case .wait(let s):
            scheduleWatchdog(after: s)
        case .restart:
            attempt = 1
            Self.log("TIMING \(name) take \(myTake): watchdog restart at \(at) after press — no audio buffers \(Self.ms(since)) after capture started (device \(dev))")
            restart(builtPlan ?? currentPlan(), why: "watchdog restart")
            scheduleWatchdog(after: MicWatchdog.recheck)
        case .fallBack:
            attempt = 2
            if !bt, let dead { skipDevice = dead }       // a Bluetooth mic may just be slow: try it again next time
            let p = currentPlan(avoid: dead)
            lock.lock(); fellBack = true; lock.unlock()
            Self.log("TIMING \(name) take \(myTake): watchdog fallback at \(at) after press — \(dev) sent no audio; trying \(p.label)")
            restart(p, why: "watchdog fallback")
            scheduleWatchdog(after: MicWatchdog.recheck)
        case .giveUp:
            Self.log("TIMING \(name) take \(myTake): watchdog gave up at \(at) after press — no audio from \(dev) after restart\(canFB ? " and fallback" : "")")
            DispatchQueue.main.async { self.onProblem?("No microphone sound") }
        }
    }

    /// Rebuild for `p` and start again during a take, keeping the audio so far.
    private func restart(_ p: MicPlan, why: String) {
        let t0 = Date()
        backend.stop()
        do {
            try build(p, why: why)
            lock.lock(); buffersAtStart = buffers; restarts += 1; lock.unlock()
            try startBackend()
            lock.lock(); let myTake = take; lock.unlock()
            Self.log("TIMING \(name) take \(myTake): \(why): restarted in \(Self.ms(Date().timeIntervalSince(t0))) on \(p.label)")
        } catch {
            Self.log("\(name) mic: \(why) failed (\((error as NSError).domain) \((error as NSError).code))")
        }
    }

    // MARK: Configuration + route changes (queue)

    /// AVAudioEngineConfigurationChange: macOS changed the engine's audio setup and STOPPED the
    /// engine. During a take (or the linger) rebuild the tap and restart now; otherwise rebuild
    /// shortly, ahead of the next press.
    private func configChanged() {
        needsRebuild = true
        lock.lock(); let inTake = running; let myTake = take; let pressed = pressAt; lock.unlock()
        if engineWanted {
            if inTake {
                guard !backend.isRunning, configRebuilds < Self.maxConfigRebuildsPerTake else { return }
                configRebuilds += 1
                var p = builtPlan ?? currentPlan()
                if let id = p.device?.id {
                    if env.inputs().contains(where: { $0.id == id }) { p.explicit = id != env.defaultID() }
                    else { p = currentPlan() }
                }
                let at = pressed.map { Self.ms(Date().timeIntervalSince($0)) } ?? "?"
                Self.log("TIMING \(name) take \(myTake): configuration change at \(at) after press → rebuilding the tap")
                restart(p, why: "configuration change")
                scheduleWatchdog(after: MicWatchdog.recheck)
            } else {
                // Lingering: just let the mic go; the next press builds fresh.
                lingerGen += 1
                backend.stop()
                engineWanted = false
                lock.lock(); ring.removeAll(keepingCapacity: true); lock.unlock()
                scheduleIdleConfigWarm()
            }
        } else {
            scheduleIdleConfigWarm()
        }
    }

    private func scheduleIdleConfigWarm() {
        guard !idleConfigWarmUsed else {
            Self.log("\(name) mic: further idle configuration changes deferred until the next take")
            return
        }
        idleConfigWarmUsed = true
        scheduleIdleRebuild(why: "configuration change")
    }

    /// The default input or the device list changed (Core Audio).
    private func routeChanged() {
        guard let built = builtPlan else { return }
        let all = env.inputs()
        let p = currentPlan()
        let gone = built.device.map { d in !all.contains { $0.id == d.id } } ?? false
        guard p.key != built.key || gone else { return }
        idleConfigWarmUsed = false
        needsRebuild = true
        lock.lock(); let inTake = running; let myTake = take; lock.unlock()
        if inTake {
            // Finish the take on the mic it started on, unless that mic is gone.
            guard gone else { return }
            Self.log("TIMING \(name) take \(myTake): \(built.label) went away mid-take → switching to \(p.label)")
            restart(p, why: "device gone")
            scheduleWatchdog(after: MicWatchdog.recheck)
        } else {
            if engineWanted {                           // lingering
                lingerGen += 1
                backend.stop()
                engineWanted = false
            }
            scheduleIdleRebuild(why: "route change")
        }
    }

    /// Rebuild between takes, a moment after the change settles, so the next press is warm.
    private func scheduleIdleRebuild(why: String) {
        idleGen += 1
        let g = idleGen
        queue.asyncAfter(deadline: .now() + 0.3) { [self] in
            guard g == idleGen, !engineWanted, needsRebuild || builtPlan == nil else { return }
            prepareOnQueue(why: why)
        }
    }
}

/// The real engine: AVAudioEngine's input node with a tap, 16 kHz mono via Live16kMono.
final class EngineMicBackend: MicBackend {
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    /// Requested tap size (frames at the device rate). macOS may hand over other sizes.
    static let tapFrames: AVAudioFrameCount = 2048

    var isRunning: Bool { engine?.isRunning ?? false }

    func build(_ plan: MicPlan, onChunk: @escaping (MicChunk) -> Void,
               onConfigChange: @escaping () -> Void) throws -> MicBuildInfo {
        teardown()
        let dev = plan.device
        let nominal = dev.flatMap { MicDevices.nominalSampleRate($0.id) }
        var eng = AVAudioEngine()
        var explicit = false
        var outFormat: AVAudioFormat!
        var hwFormat: AVAudioFormat!
        // Up to two tries: a fresh engine if the node's format disagrees with the device's real rate.
        for attempt in 0..<2 {
            if attempt > 0 { eng = AVAudioEngine() }
            let input = eng.inputNode
            explicit = false
            if let dev, plan.explicit {
                do { try input.auAudioUnit.setDeviceID(dev.id); explicit = true } catch {
                    AppLog.log("mic: setDeviceID(\(MicDevices.safeName(dev.name))) failed (\((error as NSError).domain) \((error as NSError).code)); using the system default")
                }
            }
            hwFormat = input.inputFormat(forBus: 0)
            outFormat = input.outputFormat(forBus: 0)
            if let nominal, abs(outFormat.sampleRate - nominal) > 1 || abs(hwFormat.sampleRate - nominal) > 1 {
                AppLog.log("mic: format mismatch (try \(attempt + 1)): node in \(Int(hwFormat.sampleRate)) Hz / out \(Int(outFormat.sampleRate)) Hz, device runs at \(Int(nominal)) Hz")
                continue
            }
            break
        }
        guard outFormat.sampleRate > 0, outFormat.channelCount > 0 else {
            AppLog.log("mic: no input format (\(Int(outFormat.sampleRate)) Hz × \(outFormat.channelCount) ch)")
            throw Recorder.RecorderError.noMicrophone
        }
        // format nil = the node's real output format; the converter follows each buffer's format.
        let conv = Live16kMono(mix: .voice)
        eng.inputNode.installTap(onBus: 0, bufferSize: Self.tapFrames, format: nil) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let before = conv.formatChanges
            guard let r = conv.process(buffer) else { return }
            var out: [Float] = []
            if let o = r.out, o.frameLength > 0, let p = o.floatChannelData?[0] {
                out = Array(UnsafeBufferPointer(start: p, count: Int(o.frameLength)))
            }
            let f = buffer.format
            onChunk(MicChunk(samples: out, peak: r.peak, sampleRate: f.sampleRate, channels: Int(f.channelCount),
                             formatChanged: conv.formatChanges != before))
        }
        // Warm up (allocate the input unit) only on a non-Bluetooth mic; a headset mic is opened by start().
        if !plan.bluetooth { eng.prepare() }
        engine = eng
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: eng,
                                                          queue: nil) { _ in onConfigChange() }
        let what = dev.map { MicDevices.describe($0) } ?? "system default (no device found)"
        return MicBuildInfo(description: "\(what) node in \(Int(hwFormat.sampleRate)) Hz × \(hwFormat.channelCount) ch / out \(Int(outFormat.sampleRate)) Hz × \(outFormat.channelCount) ch",
                            explicit: explicit)
    }

    func start() throws {
        guard let engine else { throw Recorder.RecorderError.noMicrophone }
        if engine.isRunning { return }
        try engine.start()
    }

    func stop() { engine?.stop() }

    func teardown() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine = nil
    }

    /// Self-test: what macOS does on a configuration change — the engine stops, then the
    /// notification arrives.
    func simulateConfigurationChange() {
        guard let engine else { return }
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
}
