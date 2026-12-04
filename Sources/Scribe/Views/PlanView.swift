// PlanView.swift
// 0.9.1.0 Scribe Pro (preview, Stripe TEST MODE): Settings › Plan, the upgrade sheet, and the small
// "Pro" pieces other screens use (ProChip, ProLockedCard). Poster design: hairline cards, poster
// tiles for the numbers, indigo for Pro, no gradients.

import SwiftUI

/// The small indigo "Pro" label.
struct ProChip: View {
    var text = "Pro"
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(RoundedRectangle(cornerRadius: Night.rControl, style: .continuous).fill(Night.posterIndigo))
            .accessibilityLabel(text)
    }
}

/// A hairline card in place of a Pro-only part: what it is and an Upgrade button.
struct ProLockedCard: View {
    var feature: ProFeature
    var compact = false
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    ProChip()
                    Text(feature.title).font(.nightHeadline).foregroundStyle(Night.text)
                }
                if !compact {
                    Text(feature.reason).font(.nightSecondary).foregroundStyle(Night.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button("Upgrade") { ProModel.shared.ask(feature) }
                .buttonStyle(NightButtonStyle(kind: .secondary, height: 28))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Night.rCard, style: .continuous).fill(Night.surface))
        .overlay(RoundedRectangle(cornerRadius: Night.rCard, style: .continuous).strokeBorder(Night.line, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

/// One price: amount, period, note, and its button.
struct ProPriceCard: View {
    var price: ProPrice
    var highlighted: Bool
    var enabled: Bool
    var action: @MainActor () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(price == .monthly ? "Monthly" : "Yearly").font(.nightLabel).foregroundStyle(Night.text2)
                Spacer()
                if price == .yearly { ProChip(text: "Best value") }
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(price.amount).font(.system(size: 30, weight: .bold)).tracking(-1).foregroundStyle(Night.text)
                Text(price.per).font(.nightSecondary).foregroundStyle(Night.text2)
            }
            Text(price.note).font(.nightMeta).foregroundStyle(Night.text3)
            Button(action: action) {
                Text(price == .monthly ? "Upgrade monthly" : "Upgrade yearly").frame(maxWidth: .infinity)
            }
            .buttonStyle(NightButtonStyle(kind: highlighted ? .primary : .secondary, height: 32, fullWidth: true))
            .disabled(!enabled)
            .padding(.top, 6)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Night.rCard, style: .continuous).fill(Night.surface))
        .overlay(RoundedRectangle(cornerRadius: Night.rCard, style: .continuous)
            .strokeBorder(highlighted ? Night.posterIndigo : Night.line, lineWidth: highlighted ? 1.5 : 1))
    }
}

/// What Free has vs what Pro adds.
struct ProFeatureList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Free", ["Dictation: 10,000 words a week", "3 meetings a week, with speakers and notes",
                         "The last 30 days of meetings", "Custom words and learned fix-ups"], pro: false)
            NightDivider()
            row("Pro", ProFeature.allCases.map(\.title), pro: true)
        }
    }

    private func row(_ title: String, _ items: [String], pro: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Group { if pro { ProChip() } else { Text(title).font(.nightLabel).foregroundStyle(Night.text2) } }
                .frame(width: 44, alignment: .leading)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items, id: \.self) { s in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(pro ? Night.posterIndigo : Night.text3)
                            .accessibilityHidden(true)
                        Text(s).font(.nightBody).foregroundStyle(Night.text)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

/// Settings › Plan.
struct PlanSettingsTab: View {
    @EnvironmentObject var store: Store
    @ObservedObject private var pro = ProModel.shared
    @ObservedObject private var account = AccountModel.shared
    var openProfile: @MainActor () -> Void = { AppModel.shared.openProfileRequest = true }

    var body: some View {
        let words = store.dictationStats.wordsThisWeek
        let meetings = pro.meetingsThisWeek(store.meetings)
        VStack(alignment: .leading, spacing: 26) {
            HStack(spacing: Night.cardGap) {
                PosterTile(color: pro.isPro ? Night.posterIndigo : Night.posterBlack, label: "Plan", value: pro.planName,
                           caption: pro.isPro ? "everything, no limits" : "upgrade any time",
                           height: Night.tileHeightCompact, valueSize: 46, outlined: !pro.isPro) { EmptyView() }
                PosterTile(color: Night.posterCoral, label: "Dictation", value: words.formatted(),
                           caption: pro.isPro ? "words this week" : "of \(PlanLimits.dictationWordsPerWeek.formatted()) this week",
                           height: Night.tileHeightCompact, valueSize: 46) {
                    if !pro.isPro {
                        RingGauge(fraction: min(1, Double(words) / Double(PlanLimits.dictationWordsPerWeek)), size: 36, line: 5)
                    }
                }
                PosterTile(color: Night.posterGreen, label: "Meetings", value: "\(meetings)",
                           caption: pro.isPro ? "this week" : "of \(PlanLimits.meetingsPerWeek) this week",
                           height: Night.tileHeightCompact, valueSize: 46) {
                    if !pro.isPro {
                        DaySquares(filled: (0..<PlanLimits.meetingsPerWeek).map { $0 < meetings }, size: 11)
                    }
                }
            }
            .frame(maxWidth: .infinity)

            SettingsCard(title: "Your plan") {
                SettingRow(title: pro.isPro ? "Scribe Pro" : "Scribe Free", detail: pro.statusLine) {
                    if pro.isPro {
                        Button("Manage subscription") { Task { await pro.manage() } }
                            .buttonStyle(NightButtonStyle(kind: .secondary, height: 30))
                            .disabled(pro.busy || !account.hasSession)
                    } else {
                        ProChip(text: "Free")
                    }
                }
                if let n = pro.notice {
                    NightDivider()
                    CardNote(text: n)
                }
                if let e = pro.error {
                    NightDivider()
                    Text(e).font(.nightSecondary).foregroundStyle(Night.warn)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }

            if !pro.isPro {
                VStack(alignment: .leading, spacing: 10) {
                    HairlineHeader(title: "Upgrade to Pro") {
                        HStack(spacing: 6) {
                            Text("Students 50% off").font(.nightMeta).foregroundStyle(Night.text3)
                            ProChip(text: "Planned")
                        }
                    }
                    .padding(.bottom, 4)
                    if !account.hasSession {
                        HStack(spacing: 12) {
                            Text(account.isAvailable ? "Upgrading needs a Scribe account. Sign in first, then come back here."
                                                     : "Accounts aren't switched on in this build yet, so upgrading is off.")
                                .font(.nightSecondary).foregroundStyle(Night.text2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if account.isAvailable {
                                Button("Sign in…") { openProfile() }
                                    .buttonStyle(NightButtonStyle(kind: .secondary, height: 30))
                            }
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: Night.rCard, style: .continuous).fill(Night.well))
                    }
                    HStack(spacing: Night.cardGap) {
                        ProPriceCard(price: .monthly, highlighted: false, enabled: account.hasSession && !pro.busy) {
                            Task { await pro.upgrade(.monthly) }
                        }
                        ProPriceCard(price: .yearly, highlighted: true, enabled: account.hasSession && !pro.busy) {
                            Task { await pro.upgrade(.yearly) }
                        }
                    }
                }
            }

            SettingsCard(title: "What you get",
                         footer: "Preview: payments run in Stripe test mode, so nothing is charged. Pro needs a Scribe account; your meetings and dictations stay on this Mac either way.") {
                ProFeatureList()
            }
        }
    }
}

/// The sheet the main window shows when something needs Pro.
struct UpgradeSheet: View {
    var feature: ProFeature
    @ObservedObject private var pro = ProModel.shared
    @ObservedObject private var account = AccountModel.shared
    var close: @MainActor () -> Void

    static let size = CGSize(width: 560, height: 470)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProChip()
                Text("Scribe Pro").font(.nightTitle).foregroundStyle(Night.text)
                Spacer()
                Button { close() } label: { Image(systemName: "xmark") }
                    .buttonStyle(NightIconButtonStyle())
                    .accessibilityLabel("Close")
            }
            Text(feature.reason).font(.nightBody).foregroundStyle(Night.text2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Night.cardGap) {
                ProPriceCard(price: .monthly, highlighted: false, enabled: account.hasSession && !pro.busy) {
                    Task { await pro.upgrade(.monthly) }
                }
                ProPriceCard(price: .yearly, highlighted: true, enabled: account.hasSession && !pro.busy) {
                    Task { await pro.upgrade(.yearly) }
                }
            }
            if !account.hasSession {
                HStack {
                    Text("Upgrading needs a Scribe account.").font(.nightSecondary).foregroundStyle(Night.text2)
                    Spacer()
                    if account.isAvailable {
                        Button("Sign in…") { close(); AppModel.shared.openProfileRequest = true }
                            .buttonStyle(NightButtonStyle(kind: .secondary, height: 28))
                    }
                }
            }
            if let e = pro.error { Text(e).font(.nightSecondary).foregroundStyle(Night.warn) }
            if let n = pro.notice { Text(n).font(.nightSecondary).foregroundStyle(Night.text2) }
            Spacer(minLength: 0)
            HStack {
                Text("Test mode preview. Nothing is charged.").font(.nightMeta).foregroundStyle(Night.text3)
                Spacer()
                Button("Not now") { close() }.buttonStyle(NightButtonStyle(kind: .ghost, height: 28))
            }
        }
        .padding(24)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Night.raised)
        .foregroundStyle(Night.text)
    }
}
