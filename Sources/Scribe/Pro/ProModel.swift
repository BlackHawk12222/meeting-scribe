// ProModel.swift
// 0.9.1.0 Scribe Pro (preview, Stripe TEST MODE). Whether this Mac has Pro, and the two buttons.
//
//   • Upgrade needs the optional Scribe account (Profile › Account). It asks the create-checkout
//     Edge Function for a Stripe Checkout link and opens it in the browser; Stripe sends the
//     browser back to scribe://checkout?status=success, and the stripe-webhook function has by
//     then (or soon) written this account's row of `entitlements`.
//   • Manage subscription asks customer-portal for a Stripe Billing Portal link.
//   • The plan is read after sign-in, at launch, every 6 hours and when a checkout comes back, and
//     cached in UserDefaults: a cached Pro plan keeps working offline for 7 days (PlanGate.isPro).
//   • Hidden debug switch for testing: `defaults write com.blackhawk12222.Scribe proOverride pro`
//     (or `free`); delete the key to go back to the real plan.
// The app never holds a Stripe key or a price id; the server looks prices up by lookup_key.

import Foundation
import AppKit
import Combine

@MainActor
final class ProModel: ObservableObject {
    /// Replaceable so snapshots and the self-test can show invented plan states.
    static var shared = ProModel()

    @Published private(set) var cached: CachedEntitlement?
    @Published private(set) var busy = false
    @Published var error: String?
    @Published var notice: String?
    /// The upgrade sheet (main window) is open for this reason.
    @Published var prompt: ProFeature?
    /// A checkout came back: ask the window to show Settings › Plan.
    @Published var openPlanRequest = false
    /// Bumped by the debug override / preview so views redraw.
    @Published private(set) var overrideValue: String?

    private let defaults: UserDefaults
    private var previewOnly = false
    private var timer: Timer?
    private var bag: Set<AnyCancellable> = []
    /// Self-test / snapshots: a fixed clock.
    var clock: () -> Date = { Date() }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let d = defaults.data(forKey: PlanGate.cacheKey) {
            cached = try? JSONDecoder().decode(CachedEntitlement.self, from: d)
        }
        overrideValue = defaults.string(forKey: PlanGate.overrideKey)
    }

    // MARK: State

    var isPro: Bool {
        // Limits off (0.9.1.0): everyone is unlimited unless the debug override says "free". Preview models still gate (self-tests).
        if !PlanGate.limitsOn && !previewOnly && overrideValue != "free" { return true }
        return PlanGate.isPro(cached: cached, override: overrideValue, now: clock())
    }
    func has(_ f: ProFeature) -> Bool { isPro }

    /// "Pro", "Free", plus offline / override detail for Settings › Plan.
    var planName: String { isPro ? "Pro" : "Free" }

    var statusLine: String {
        if let o = overrideValue, o == "pro" || o == "free" { return "Debug override: \(o == "pro" ? "Pro" : "Free") (proOverride)" }
        guard let c = cached, c.plan == "pro" else { return "10,000 dictation words and 3 meetings a week." }
        if !isPro { return "Couldn't confirm your plan for \(PlanLimits.graceDays) days. Connect to the internet to check again." }
        let sinceCheck = clock().timeIntervalSince(c.checkedAt)
        if sinceCheck > 86_400 {
            return "Offline: Pro keeps working until \(PlanGate.graceEnds(c).formatted(date: .abbreviated, time: .omitted))."
        }
        if c.status == "past_due" { return "Your last payment didn't go through. Update the card in Manage subscription." }
        if let u = c.proUntil { return "Renews or ends \(u.formatted(date: .abbreviated, time: .omitted))." }
        return "Everything in Scribe, no limits."
    }

    /// Ask for Pro: opens the upgrade sheet in the main window (or Plan in Settings).
    func ask(_ f: ProFeature) {
        prompt = f
        AppLog.log("pro: upgrade prompt (\(f.rawValue))")
    }

    // MARK: Gates the rest of the app calls

    func visibleMeetings(_ ms: [Meeting]) -> [Meeting] { PlanGate.visible(ms, pro: isPro, now: clock()) }
    func hiddenMeetings(_ ms: [Meeting]) -> Int { PlanGate.hiddenCount(ms, pro: isPro, now: clock()) }
    func isVisible(_ m: Meeting) -> Bool { PlanGate.isVisible(m, pro: isPro, now: clock()) }
    func canStartMeeting(_ ms: [Meeting]) -> Bool { PlanGate.canStartMeeting(pro: isPro, meetings: ms, now: clock()) }
    func meetingsThisWeek(_ ms: [Meeting]) -> Int { PlanGate.meetingsThisWeek(ms, now: clock()) }

    // MARK: Server

    func start() {
        guard !previewOnly else { return }
        Task { await refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            let model = self
            Task { @MainActor in await model?.refresh() }
        }
        // After a sign-in (or out), read the plan again.
        AccountModel.shared.$phase.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }.store(in: &bag)
        // The debug override can change while the app runs (defaults write).
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let v = self.defaults.string(forKey: PlanGate.overrideKey)
                if v != self.overrideValue { self.overrideValue = v }
            }.store(in: &bag)
    }

    /// Reads this account's plan. Signed out: the cache is dropped (Pro belongs to an account).
    /// No network: the cache stays (7-day grace).
    func refresh() async {
        guard !previewOnly else { return }
        let account = AccountModel.shared
        guard account.hasSession else {
            if cached != nil { store(nil) }
            return
        }
        guard let client = account.proClient, let s = await account.proSession() else { return }
        do {
            let d = try await client.fetchEntitlementRows(s)
            if let e = PlanGate.entitlement(fromRows: d, userID: s.userID, now: clock()) {
                let wasPro = isPro
                store(e)
                AppLog.log("pro: plan \(e.plan) (\(e.status))")
                if !wasPro && isPro { notice = "Welcome to Scribe Pro." }
            }
        } catch {
            // Offline or the server is down: keep the cached plan (grace period).
            AppLog.log("pro: plan check failed, keeping the cached plan")
        }
    }

    func upgrade(_ price: ProPrice) async {
        await openLink("create-checkout", json: ["plan": price.rawValue])
    }

    func manage() async {
        await openLink("customer-portal", json: [:])
    }

    private func openLink(_ function: String, json: [String: Any]) async {
        guard !previewOnly else { return }
        let account = AccountModel.shared
        guard account.isAvailable else { error = "Accounts aren't on in this build yet."; return }
        guard let client = account.proClient, let s = await account.proSession() else {
            error = "Sign in first (Profile › Account), then upgrade."
            return
        }
        busy = true; error = nil; notice = nil
        defer { busy = false }
        do {
            let url = try await client.functionLink(function, s, json: json)
            NSWorkspace.shared.open(url)
            notice = function == "create-checkout" ? "Checkout opened in your browser." : "Opened in your browser."
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            await refresh()
        }
    }

    /// scribe://checkout?status=success|cancel|portal. Returns true when the URL was ours.
    @discardableResult
    func handleCallback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "scribe", (url.host ?? "").lowercased() == "checkout" else { return false }
        let status = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "status" }?.value ?? ""
        openPlanRequest = true
        prompt = nil
        switch status {
        case "success":
            notice = "Payment done. Turning on Pro…"
            // The webhook usually lands within seconds; look a few times.
            Task {
                for delay in [1.0, 3.0, 6.0, 12.0, 24.0] {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    await refresh()
                    if isPro { notice = "Welcome to Scribe Pro."; return }
                }
                if !isPro { notice = "Payment received. Pro turns on as soon as Stripe confirms it." }
            }
        case "cancel": notice = "Checkout cancelled. Nothing was charged."
        default: Task { await refresh() }
        }
        return true
    }

    private func store(_ e: CachedEntitlement?) {
        cached = e
        if let e, let d = try? JSONEncoder().encode(e) { defaults.set(d, forKey: PlanGate.cacheKey) }
        else { defaults.removeObject(forKey: PlanGate.cacheKey) }
    }

    // MARK: Preview + tests (never talk to a server)

    static func preview(pro: Bool, now: Date = Date(), status: String = "active", checkedAgo: TimeInterval = 600,
                        proUntil: Date? = nil) -> ProModel {
        let suite = UserDefaults(suiteName: "scribe-pro-preview-\(UUID().uuidString)") ?? .standard
        let m = ProModel(defaults: suite)
        m.previewOnly = true
        m.clock = { now }
        m.cached = pro ? CachedEntitlement(plan: "pro", status: status,
                                            proUntil: proUntil ?? now.addingTimeInterval(20 * 86_400),
                                            checkedAt: now.addingTimeInterval(-checkedAgo), userID: "preview")
                       : nil
        return m
    }

    /// Self-test: set the cache / override directly.
    func testSet(cached c: CachedEntitlement?, override o: String?) {
        cached = c
        overrideValue = o
    }
}
