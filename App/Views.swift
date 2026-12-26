import AppKit
import SwiftUI
import SwitcherCore

// MARK: - Colors

extension Color {
    init(hex: UInt32, _ a: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255, opacity: a)
    }
    // Obsidian & Terracotta surfaces: deep velvety charcoal with subtle warmth (no muddy brown).
    static let bg = Color(hex: 0x141413)
    static let card = Color(hex: 0x1C1B1A)
    static let cardHi = Color(hex: 0x22201E)
    static let stroke = Color(hex: 0x2E2C29)
    static func warmTint(_ opacity: Double) -> Color { Color(hex: 0xF4E6D0, opacity) }
    static let hairline = warmTint(0.07)
    static let hairlineStrong = warmTint(0.15)
    // 3-tier warm neutral text ramp (all >= WCAG AA 4.5:1 on both card & cardHi).
    static let txt = Color(hex: 0xF4F0E8)            // L1 primary ink
    static let panelSecondary = Color(hex: 0xB9B2A7) // L2 secondary body, labels & quiet status
    static let sub = Color(hex: 0x8C857B)            // L3 metadata, timestamps & plan chips
    // Signature terracotta accent & warm-shifted micro-semantic palette.
    static let claude = Color(hex: 0xD97757)
    static let panelAccent = Color(hex: 0xEB9675)
    static let good = Color(hex: 0x7DB877)           // warm sage green
    static let warn = Color(hex: 0xE2A84F)           // warm honey-ochre
    static let bad = Color(hex: 0xE56A5C)            // warm vermilion-coral
    // Warm champagne for live quota digits; recessed parchment & sand-taupe for historical readings.
    static let liveValue = Color(hex: 0xF2DEC4)
    static let staleValue = Color(hex: 0xB8B0A3)
    static let staleNotice = Color(hex: 0xB39A7C)
}

// MARK: - Formatting

func left(_ w: Window?) -> Double? { w.map { max(0, 100 - $0.used) } }
func pct(_ v: Double?) -> String { v.map { String(Int($0.rounded())) } ?? "--" }

func countdown(_ d: Date?, language: String, now: Date = Date()) -> String {
    guard let d else { return appText("format.resetUnknown", language: language) }
    let s = Int(d.timeIntervalSince(now))
    if s <= 0 { return appText("format.resetPassed", language: language) }
    let h = s / 3600, m = (s % 3600) / 60
    if h > 0 {
        return appText("format.resetHours", language: language,
                       arguments: ["hours": String(h), "minutes": String(m)])
    }
    if m > 0 { return appText("format.resetMinutes", language: language, arguments: ["minutes": String(m)]) }
    return appText("format.resetWithinMinute", language: language)
}

func weekdayTime(_ d: Date?, language: String, now: Date = Date()) -> String {
    guard let d else { return appText("format.resetUnknown", language: language) }
    if d.timeIntervalSince(now) <= 0 { return appText("format.resetPassed", language: language) }
    let f = DateFormatter()
    f.locale = AppLocalization.locale(for: language)
    f.timeZone = .current
    f.dateFormat = "E HH:mm"
    return f.string(from: d)
}

func weeklyReset(_ d: Date?, language: String, now: Date = Date()) -> String {
    guard let d else { return appText("format.resetUnknown", language: language) }
    if d.timeIntervalSince(now) <= 0 { return appText("format.resetPassed", language: language) }
    return appText("format.weeklyReset", language: language,
                   arguments: ["date": weekdayTime(d, language: language, now: now)])
}

/// A past reset does not prove a new allowance. Only a new reading can do that.
func recordedReset(_ date: Date?, language: String, now: Date, abbreviated: Bool = false) -> String {
    guard let date else { return appText("format.resetUnknown", language: language) }
    guard date > now else { return appText("format.resetDue", language: language) }
    let formatter = DateFormatter()
    formatter.locale = AppLocalization.locale(for: language)
    formatter.timeZone = .current
    let today = Calendar.current.isDate(date, inSameDayAs: now)
    formatter.dateFormat = today ? "HH:mm" : "M/d HH:mm"
    if abbreviated { return formatter.string(from: date) }
    return appText(today ? "usage.resetToday" : "format.weeklyReset", language: language,
                   arguments: ["date": formatter.string(from: date)])
}

struct QuotaPresentation {
    let windows: [(String, Window)]
    let historical: Bool
    let caption: String?

    func titleForWindow(_ key: String, expired: Bool, language: String) -> String {
        appText(historical || expired ? key + "Period" : key, language: language)
    }

    init(snapshot: Snapshot, state: ProfileUsageState, language: String, now: Date) {
        let available: [(String, Window?)] = [
            ("usage.fiveHours", snapshot.session), ("usage.weekly", snapshot.weekly),
            ("usage.fableWeekly", snapshot.weeklyFable), ("usage.sonnetWeekly", snapshot.weeklySonnet),
            ("usage.opusWeekly", snapshot.weeklyOpus)
        ]
        let shown = available.compactMap { key, window in window.map { (key, $0) } }.prefix(2)
        windows = Array(shown)
        let timeKnown = snapshot.fetchedAt != .distantPast && snapshot.fetchedAt <= now
        let allExpired = !shown.isEmpty && shown.allSatisfy { $0.1.resetsAt.map { $0 <= now } ?? false }
        historical = allExpired || !timeKnown || now.timeIntervalSince(snapshot.fetchedAt) >= 600
            || [.failed, .blocked, .loginRequired].contains(state)
        if historical {
            caption = timeKnown
                ? appText("usage.oldSample", language: language,
                          arguments: ["age": ago(snapshot.fetchedAt, language: language, now: now)])
                : appText("usage.oldUnknown", language: language)
        } else { caption = nil }
    }
}

func fullDateTime(_ d: Date?, language: String) -> String {
    guard let d else { return appText("format.timeUnknown", language: language) }
    let f = DateFormatter()
    f.locale = AppLocalization.locale(for: language)
    f.timeZone = .current
    f.dateStyle = .medium
    f.timeStyle = .short
    return f.string(from: d)
}

func ago(_ d: Date?, language: String, now: Date = Date()) -> String {
    guard let d else { return appText("format.notUpdated", language: language) }
    let s = max(0, Int(now.timeIntervalSince(d)))
    if s < 60 { return appText("format.justNow", language: language) }
    if s < 3600 { return appText("format.minutesAgo", language: language, arguments: ["count": String(s / 60)]) }
    if s < 86400 { return appText("format.hoursAgo", language: language, arguments: ["count": String(s / 3600)]) }
    return appText("format.daysAgo", language: language, arguments: ["count": String(s / 86400)])
}

/// Identity line for a profile. Loading wording only appears while a request is really running;
/// otherwise a missing identity is just "no account info".
func accountLine(_ p: Profile?, language: String) -> String? {
    guard let p else { return nil }
    if !p.signedIn { return appText("account.signedOut", language: language) }
    if let email = p.snapshot?.email { return email }
    return appText(p.usageState == .loading ? "account.readingInfo" : "account.noInfo", language: language)
}

/// Click-to-copy email line: looks identical to plain metadata at rest, reveals a subtle copy
/// glyph on hover, and flashes a checkmark on click so signing into the matching account is fast.
private struct CopyableAccountLine: View {
    let profile: Profile?
    let fontSize: CGFloat
    @Environment(\.appLanguage) private var language
    @State private var hover = false
    @State private var copied = false

    private var email: String? {
        guard let profile, profile.signedIn,
              let raw = profile.snapshot?.email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    var body: some View {
        if let email {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(email, forType: .string)
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    copied = false
                }
            } label: {
                HStack(spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        Text(email).fixedSize()
                        if let at = email.lastIndex(of: "@"), email[..<at].count > 5 {
                            Text(String(email.prefix(5)) + "…" + String(email[at...])).fixedSize()
                        }
                        Text(email).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.system(size: fontSize))
                    .foregroundColor(copied ? .good : (hover ? .txt : .panelSecondary))
                    if copied || hover {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: max(8.5, fontSize - 1.5), weight: .semibold))
                            .foregroundColor(copied ? .good : .panelSecondary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
            .animation(.easeOut(duration: 0.12), value: copied)
            .help(copied
                  ? appText("account.copiedEmail", language: language)
                  : appText("account.copyEmailHelp", language: language, arguments: ["email": email]))
            .accessibilityLabel(appText("account.copyEmailAccessibility", language: language, arguments: ["email": email]))
        } else {
            Text(accountLine(profile, language: language) ?? "")
                .font(.system(size: fontSize))
                .foregroundColor(.panelSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

// MARK: - Views

struct Pill: View {
    let text: String; let fg: Color; let bg: Color
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundColor(fg).background(RoundedRectangle(cornerRadius: 6).fill(bg))
    }
}

struct Bar: View {
    let value: Double?; let color: Color; var track: Color = Color(hex: 0xF4E6D0, 0.10); var height: CGFloat = 4
    var body: some View {
        GeometryReader { g in
            let ratio = CGFloat(min(max((value ?? 0) / 100, 0), 1))
            let fillWidth = ratio > 0 ? max(height, g.size.width * ratio) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                if fillWidth > 0 {
                    Capsule().fill(color)
                        .frame(width: min(g.size.width, fillWidth))
                }
            }
            .animation(.easeOut(duration: 0.25), value: value)
        }.frame(height: height)
    }
}

private struct PlanLabel: View {
    let plan: String
    var body: some View {
        Text(plan).font(.system(size: 10, weight: .medium)).fixedSize()
            .foregroundColor(.sub)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(hex: 0xF4E6D0, 0.06)))
    }
}

struct Header: View {
    @ObservedObject var store: Store
    @ObservedObject var protection: ProtectionController
    @Environment(\.appLanguage) private var language
    /// Panel width; below 460pt the running control collapses to "● Show" so the account name stays whole.
    var compact: Bool = false
    let openClaude: () -> Void
    @State private var openHover = false
    @State private var showAbout = false
    @State private var terminalHover = false
    @State private var terminalDetails = false
    @ObservedObject private var connection: CLIConnectionController

    init(store: Store, protection: ProtectionController, compact: Bool = false, openClaude: @escaping () -> Void) {
        self.store = store; self.protection = protection; self.compact = compact; self.openClaude = openClaude
        self.connection = store.cliConnection
    }

    private var appIcon: NSImage? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("AppIcon.png") else { return nil }
        return NSImage(contentsOf: url)
    }

    private var versionText: String? {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (short, build) {
        case (let s?, let b?) where s != b:
            return appText("account.versionBuild", language: language, arguments: ["version": s, "build": b])
        case (let s?, _): return appText("account.version", language: language, arguments: ["version": s])
        case (nil, let b?): return appText("account.version", language: language, arguments: ["version": b])
        default: return nil
        }
    }

    // MARK: Desktop control
    //
    // One control carries both the process state and the action. The action always goes through
    // `openClaude` (Store.openProtectedClaude → network gate first); the running label is never a
    // shortcut around the gate or around the explicit desktop protection action.

    private var running: Bool { store.claudeRunning }
    private var controlLocked: Bool { store.busy != nil || store.statusRefreshInProgress || protection.working }

    private var actionTitle: String { appText(running ? "desktop.show" : "desktop.openClaude", language: language) }
    private var actionIcon: String { running ? "macwindow" : "play.fill" }

    /// The route gate refused the last desktop launch: the main control says why instead of looking idle.
    private var launchBlocked: Bool {
        subscriptionDesktop && !running && !controlLocked && !protection.lastDecision.allowed
            && protection.lastDecision.reason != .disabled && protection.lastOperationRefused
    }

    private var effectiveTerminalChoice: CLIBindingChoice? {
        connection.preferredChoice ?? connection.currentBinding?.choice
    }

    /// With directory routing the observed status is always the current account's own directory.
    private var statusAppliesToTerminal: Bool {
        store.cliRoutingEnabled || effectiveTerminalChoice != .isolated
    }

    private var terminalDirectoryLabel: String? {
        guard subscriptionDesktop else { return nil }
        if let choice = effectiveTerminalChoice {
            return appText(choice == .isolated ? "cli.isolatedDirectory" : "cli.defaultDirectory", language: language)
        }
        switch connection.localRecord {
        case .notPrepared: return appText("cli.metaUnset", language: language)
        case .differentAccount, .unconfirmed: return nil
        case .sameAccount: return nil
        }
    }

    private var terminalNeedsAttention: Bool {
        guard subscriptionDesktop else { return false }
        if statusAppliesToTerminal,
           store.cliStatus == .different || store.cliStatus == .needsLogin || store.cliFollowPending == store.current {
            return true
        }
        switch connection.phase {
        case .waitingForLogin, .mismatched, .failed: return true
        default: return connection.localRecord == .differentAccount
        }
    }

    private enum TerminalVisualState { case ready, attention, failed, otherAuth, neutral }

    private var terminalConfirmedMatched: Bool {
        guard subscriptionDesktop else { return false }
        if store.cliRoutingEnabled {
            return store.verifiedRoute != nil && store.cliRouteError == nil
        }
        if connection.phase == .matched && connection.checkedAt != nil { return true }
        if statusAppliesToTerminal {
            if store.cliStatus == .matched { return true }
            if store.cliStatus == .reported {
                if store.cliProfile == store.current { return true }
                if let observed = store.cliObservedIdentity,
                   store.active?.snapshot?.identity.samePrincipal(as: observed) == true {
                    return true
                }
            }
        }
        return false
    }

    private var terminalVisualState: TerminalVisualState {
        guard subscriptionDesktop else { return .neutral }
        if connection.phase == .failed { return .failed }
        if terminalNeedsAttention || store.cliDeadlineWarning || store.cliRouteError != nil { return .attention }
        if statusAppliesToTerminal {
            if store.cliStatus == .refreshNeeded || (store.cliStatus == .unverified && store.cliStatusCheckedAt != nil) { return .attention }
            if store.cliStatus == .otherAuthentication || store.cliStatus == .unsupportedStorage { return .otherAuth }
        }
        if terminalConfirmedMatched { return .ready }
        return .neutral
    }

    private var terminalIconColor: Color {
        switch terminalVisualState {
        case .ready: return .good
        case .attention: return .warn
        case .failed: return .bad
        case .otherAuth: return terminalHover ? .txt : .sub
        case .neutral: return terminalHover ? .txt : .txt.opacity(0.66)
        }
    }

    private var terminalFillColor: Color {
        switch terminalVisualState {
        case .attention: return Color.warn.opacity(terminalHover ? 0.14 : 0.08)
        case .failed: return Color.bad.opacity(terminalHover ? 0.14 : 0.08)
        case .ready, .otherAuth, .neutral: return Color.warmTint(terminalHover ? 0.09 : 0.04)
        }
    }

    private var terminalStrokeColor: Color {
        switch terminalVisualState {
        case .attention: return Color.warn.opacity(terminalHover ? 0.42 : 0.28)
        case .failed: return Color.bad.opacity(terminalHover ? 0.45 : 0.30)
        case .ready, .otherAuth, .neutral: return terminalHover ? Color.hairlineStrong : Color.hairline
        }
    }

    private var terminalHelp: String {
        let account = store.current
        var lines: [String] = []
        if store.followsInPanel {
            if connection.phase == .waitingForLogin { return appText("cli.rowHint", language: language) }
            if connection.phase == .failed { return connection.detail.map { AppLocalization.message($0, language: language) } ?? appText("cli.retry", language: language) }
            if store.followPrompt == .login { return appText("cli.helpNeedsLogin", language: language) }
            if store.followPrompt == .recheck {
                return store.yearLoginProblem.map { AppLocalization.message($0, language: language) } ?? appText("cli.recheckRow", language: language)
            }
            if store.followPrompt == .mismatch { return appText("cli.rowMismatch", language: language) }
            if store.followPrompt == .upgrade { return appText("cli.updateAvailable", language: language) }
            lines.append(appText("cli.openPinned", language: language, arguments: ["account": account]))
        } else if let directory = terminalDirectoryLabel {
            lines.append(appText("cli.openBindingHelp", language: language, arguments: ["account": account, "directory": directory]))
        } else {
            lines.append(appText("cli.openTerminalHelp", language: language, arguments: ["account": account]))
        }
        if statusAppliesToTerminal {
            switch store.cliStatus {
            case .needsLogin:
                lines.append(appText("cli.helpNeedsLogin", language: language))
            case .different:
                let currentDefault = store.cliProfile ?? store.cliEmail ?? appText("cli.unconfirmedIdentity", language: language)
                lines.append(appText("cli.helpDifferent", language: language, arguments: ["account": currentDefault]))
            case .refreshNeeded:
                lines.append(appText("cli.helpRefreshNeeded", language: language))
            case .otherAuthentication, .unsupportedStorage:
                lines.append(store.cliStatusDetail.map { AppLocalization.message($0, language: language) }
                             ?? appText("cli.otherAuthentication", language: language))
            case .matched,
                 .reported where terminalConfirmedMatched:
                lines.append(appText(store.cliShimInstalled ? "cli.helpLoggedIn" : "cli.notFollowing",
                                     language: language, arguments: ["account": account]))
            case .reported, .unverified:
                lines.append(appText("cli.helpUnverified", language: language))
            }
        }
        if let reason = store.cliRouteError {
            lines.append(AppLocalization.message(reason, language: language))
        }
        if store.cliShimNeedsUpgrade { lines.append(appText("cli.updateAvailable", language: language)) }
        if let date = store.cliExpectedEnd {
            let format = DateFormatter()
            format.locale = Locale(identifier: language == "en" ? "en_US" : "zh_CN")
            format.dateStyle = .medium
            lines.append(appText(store.cliUsesYearLogin ? "yearLogin.valid" : date <= Date() ? "cli.expiryPast" : "cli.expiryHint", language: language,
                                 arguments: ["date": format.string(from: date)]))
        }
        if let path = terminalPath { lines.append(path) }
        return lines.joined(separator: "\n")
    }

    /// The directory is a property of the terminal entry, so it lives on the terminal icon
    /// (badge + hover), not beside the account's email.
    private var terminalPath: String? {
        guard subscriptionDesktop else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let choice = effectiveTerminalChoice {
            if let binding = connection.currentBinding, binding.choice == choice { return binding.directory.path }
            if choice == .isolated, ProfileTransaction.validName(store.current) {
                let legacy = home.appendingPathComponent(".claude-switcher-cli").appendingPathComponent(store.current)
                if FileManager.default.fileExists(atPath: legacy.path) { return legacy.path }
            }
            guard let identity = store.active?.snapshot?.identity else { return nil }
            return (try? CLIBinding.directory(for: choice, identity: identity, home: home))?.path
        }
        return nil
    }


    /// A short label beside the terminal icon names the active terminal state or directory.
    private var terminalCaption: (text: String, color: Color)? {
        guard subscriptionDesktop else { return nil }
        if connection.phase == .waitingForLogin { return (appText("cli.badgeWaiting", language: language), .warn) }
        if connection.phase == .mismatched || connection.localRecord == .differentAccount {
            return (appText("cli.badgeDifferent", language: language), .warn)
        }
        if connection.phase == .failed {
            if store.followsInPanel { return (appText("cli.retry", language: language), .bad) }
            let label = effectiveTerminalChoice.map { appText($0 == .isolated ? "cli.badgeIsolated" : "cli.badgeDefault", language: language) }
                ?? appText("cli.metaUnset", language: language)
            return (label, .bad)
        }
        if statusAppliesToTerminal {
            switch store.cliStatus {
            case .needsLogin: return (appText("cli.headerSignIn", language: language), .warn)
            case .different: return (appText("cli.badgeDifferent", language: language), .warn)
            case .refreshNeeded: return (appText("cli.badgeRefreshNeeded", language: language), .warn)
            case .otherAuthentication: return (appText("cli.badgeOtherAuth", language: language), .sub)
            case .unsupportedStorage: return (appText("cli.badgeCustomDir", language: language), .sub)
            case .matched, .reported, .unverified: break
            }
        }
        if store.cliRouteError != nil || (store.cliStatus == .unverified && store.cliStatusCheckedAt != nil) {
            return (appText("cli.checkAccount", language: language), .warn)
        }
        if terminalConfirmedMatched && store.cliDeadlineWarning {
            return (appText("cli.expiring", language: language), .warn)
        }
        if terminalConfirmedMatched && store.cliShimNeedsUpgrade {
            return (appText("cli.upgradeCaption", language: language), .warn)
        }
        if terminalConfirmedMatched && store.cliShimInstalled {
            return (appText(compact ? "cli.compactOpen" : "cli.linked", language: language), .txt)
        }
        if terminalConfirmedMatched && store.cliRoutingEnabled {
            return (appText(compact ? "cli.compactOpen" : "cli.openTerminal", language: language), .txt)
        }
        if store.followsInPanel { return nil }
        if let choice = effectiveTerminalChoice {
            let color: Color = terminalVisualState == .ready ? .txt.opacity(0.84) : .sub
            return (appText(choice == .isolated ? "cli.badgeIsolated" : "cli.badgeDefault", language: language), color)
        }
        if connection.localRecord == .notPrepared || connection.localRecord == .differentAccount {
            return (appText("cli.metaUnset", language: language), .warn)
        }
        return nil
    }

    private var terminalControlDisabled: Bool {
        controlLocked || store.terminalSelectionBusy
    }

    private var terminalControl: some View {
        Button {
            if store.followsInPanel {
                if connection.phase == .waitingForLogin || connection.phase == .failed {
                    terminalDetails = true
                    return
                }
                if let prompt = store.followPrompt {
                    switch prompt {
                    case .login, .recheck:
                        Task { await store.handleFollowPrompt(prompt) }
                    case .mismatch, .expiry, .upgrade:
                        terminalDetails = true
                    }
                    return
                }
            }
            Task { await store.openTerminalFromHeader() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "terminal")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(terminalIconColor)
                if let terminalCaption, !compact || store.followsInPanel {
                    Text(terminalCaption.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(terminalHover && terminalVisualState != .attention && terminalVisualState != .failed ? .txt : terminalCaption.color)
                        .lineLimit(1).fixedSize()
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, compact || terminalCaption == nil ? 9 : 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(terminalFillColor))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(terminalStrokeColor, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(terminalControlDisabled)
        .opacity(terminalControlDisabled ? 0.45 : 1)
        .onHover { terminalHover = $0 && !terminalControlDisabled }
        .animation(.easeOut(duration: 0.12), value: terminalHover)
        .help(terminalHelp)
        .accessibilityLabel(terminalCaption?.text ?? appText("cli.openTerminal", language: language))
        .accessibilityHint(terminalHelp)
        .onChange(of: store.showYearLoginSheet) { if $0 { terminalDetails = false } }
        .popover(isPresented: $terminalDetails, arrowEdge: .bottom) {
            TerminalStrip(store: store)
                .frame(width: 410)
                .background(Color.card)
                .environment(\.appLanguage, language)
                .preferredColorScheme(.dark)
        }
        .onAppear { connection.contextDidChange() }
        .onChange(of: store.current) { _ in
            terminalDetails = false
            connection.contextDidChange()
        }
        .onChange(of: connection.phase) { phase in
            guard store.followsInPanel else { return }
            if phase == .waitingForLogin || phase == .failed { terminalDetails = true }
            else if phase != .checking && phase != .opening && phase != .mismatched { terminalDetails = false }
        }
        .onChange(of: store.followPrompt) { prompt in
            if prompt == nil && connection.phase != .waitingForLogin && connection.phase != .failed {
                terminalDetails = false
            }
        }
    }

    private var desktopHelp: String {
        var lines: [String]
        if !running {
            lines = [appText("desktop.openHelp", language: language, arguments: ["account": store.current])]
        } else if protection.desktopScope == .subscription && !protection.desktopManaged {
            lines = [appText("desktop.unmanagedHelp", language: language)]
        } else {
            lines = [appText("desktop.showHelp", language: language)]
        }
        if protection.desktopScope != .subscription { lines.append(appText("desktop.unsupportedHelp", language: language)) }
        lines.append((store.isDemo ? appText("desktop.demo", language: language) : "")
            + appText(running ? "desktop.runningMeaning" : "desktop.stopped", language: language))
        return lines.joined(separator: "\n")
    }

    private var desktopControl: some View {
        Button(action: openClaude) {
            HStack(spacing: 0) {
                if launchBlocked {
                    Text(appText("desktop.blockedShort", language: language))
                        .font(.system(size: 11, weight: .semibold)).foregroundColor(.sub).lineLimit(1).fixedSize()
                        .padding(.horizontal, 12)
                } else if running {
                    HStack(spacing: 7) {
                        Circle().fill(Color.good).frame(width: 6, height: 6)
                            .overlay(Circle().stroke(Color.good.opacity(0.18), lineWidth: 3))
                        Text(actionTitle).font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.txt).lineLimit(1).fixedSize()
                    }
                    .padding(.horizontal, compact ? 9 : 12)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: actionIcon).font(.system(size: 8.5, weight: .bold))
                        Text(actionTitle).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                    }
                    .foregroundColor(.panelAccent)
                    .padding(.horizontal, 13)
                }
            }
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 9)
                .fill(launchBlocked ? Color.warmTint(0.04) : running ? Color.warmTint(openHover ? 0.10 : 0.05) : Color.claude.opacity(openHover ? 0.19 : 0.12)))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .stroke(launchBlocked ? Color.stroke : running ? (openHover ? Color.hairlineStrong : Color.hairline) : Color.claude.opacity(0.4), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(controlLocked || launchBlocked)
        .opacity(controlLocked ? 0.45 : 1)
        .help(launchBlocked ? AppLocalization.decision(protection.lastDecision, language: language) : desktopHelp)
        .onHover { openHover = $0 }
        .accessibilityLabel(appText("desktop.accessibility", language: language, arguments: [
            "state": appText(running ? "desktop.runningTiny" : "desktop.stopped", language: language),
            "action": actionTitle
        ]))
        .accessibilityHint(desktopHelp)
    }

    // MARK: API / unknown desktop
    //
    // Outside subscription mode the header names the desktop mode and the recognised source instead of
    // a saved profile's identity. The only action is the existing `store.openAPIManager()` for a
    // confirmed manager; an unconfirmed source gets no action and never falls back to opening Claude.

    private var subscriptionDesktop: Bool { protection.desktopScope == .subscription }

    private var sourceName: String? {
        guard protection.desktopScope == .api else { return nil }
        switch protection.apiConfiguration {
        case .magpie: return "Magpie"
        case .ccSwitch: return "CC Switch"
        case .subscription, .unknownAPI, .conflict, .unconfirmed: return nil
        }
    }

    private var modeTitle: String {
        appText(protection.desktopScope == .api ? "api.mode" : "api.unknownMode", language: language)
    }

    private var sourceTag: String? {
        if protection.desktopScope != .api { return appText("api.unrecognized", language: language) }
        switch protection.apiConfiguration {
        case .magpie, .ccSwitch:
            return nil
        case .conflict: return appText("api.sourceConflict", language: language)
        case .subscription, .unknownAPI, .unconfirmed: return appText("api.sourceUnconfirmed", language: language)
        }
    }

    private var modeDetail: String? {
        guard protection.desktopScope == .api else { return appText("api.unknownDetail", language: language) }
        switch protection.apiConfiguration {
        case .magpie, .ccSwitch:
            return appText("api.managedBy", language: language, arguments: ["source": sourceName ?? ""])
        case .conflict: return appText("api.conflictDetail", language: language)
        case .subscription, .unknownAPI, .unconfirmed: return appText("api.unconfirmedDetail", language: language)
        }
    }

    private var managerHelp: String {
        appText("api.managerHelp", language: language, arguments: ["source": sourceName ?? ""])
            + (store.isDemo ? "\n" + appText("desktop.demo", language: language) : "")
    }

    @ViewBuilder private var managerControl: some View {
        if let sourceName {
            Button { Task { await store.openAPIManager() } } label: {
                HStack(spacing: 5) {
                    Text(appText("api.manage", language: language))
                        .font(.system(size: 11, weight: .semibold)).lineLimit(1).fixedSize()
                    Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .bold))
                }
                .foregroundColor(.claude)
                .padding(.horizontal, 12).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.claude.opacity(openHover ? 0.2 : 0.1)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.claude.opacity(0.26), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .disabled(controlLocked)
            .opacity(controlLocked ? 0.45 : 1)
            .help(managerHelp)
            .onHover { openHover = $0 }
            .accessibilityLabel(appText("api.openManager", language: language, arguments: ["source": sourceName]))
            .accessibilityHint(managerHelp)
        }
    }

    // MARK: Body

    private var iconView: some View {
        Group {
            if let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .scaledToFit()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(Color.claude.opacity(0.13))
                    RoundedRectangle(cornerRadius: 11).stroke(Color.claude.opacity(0.35), lineWidth: 1)
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 19, weight: .semibold)).foregroundColor(.claude)
                }
            }
        }
        .frame(width: (compact || subscriptionDesktop) ? 32 : 38, height: (compact || subscriptionDesktop) ? 32 : 38)
    }

    var body: some View {
        let a = store.active, s = a?.snapshot
        HStack(spacing: compact ? 7 : 10) {
            // The product name lives on the icon (hover / click), so the account is the only title.
            Button { showAbout.toggle() } label: { iconView.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help("Claude Switcher" + (versionText.map { " · \($0)" } ?? ""))
                .accessibilityLabel(appText("account.about", language: language))
                .popover(isPresented: $showAbout, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Claude Switcher").font(.system(size: 12, weight: .semibold)).foregroundColor(.txt)
                        if let versionText {
                            Text(versionText).font(.system(size: 10, design: .monospaced)).foregroundColor(.sub)
                        }
                        Text(appText("account.tagline", language: language)).font(.system(size: 10.5)).foregroundColor(.sub)
                    }
                    .frame(width: 200, alignment: .leading).padding(12)
                }
            VStack(alignment: .leading, spacing: 3) {
                if subscriptionDesktop {
                    Text(store.current)
                        .font(.system(size: 17, weight: .bold)).foregroundColor(.txt)
                        .lineLimit(1).truncationMode(.tail)
                        .help([store.current, s?.plan, s?.email].compactMap { $0 }.joined(separator: " · "))
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(modeTitle).font(.system(size: 19, weight: .bold)).foregroundColor(.txt).lineLimit(1)
                        if let sourceTag {
                            Text(sourceTag).font(.system(size: 9.5, weight: .medium))
                                .foregroundColor(sourceName == nil ? .warn : .sub)
                                .lineLimit(1).fixedSize()
                        }
                    }
                    if let modeDetail {
                        Text(modeDetail).font(.system(size: 10.5)).foregroundColor(.sub)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            Spacer(minLength: 0)
            if subscriptionDesktop {
                HStack(spacing: 6) {
                    terminalControl
                    desktopControl
                }
            } else { managerControl }
        }
        .padding(.horizontal, 14).padding(.vertical, subscriptionDesktop ? 10 : 12)
    }
}

@MainActor
struct TerminalStrip: View {
    private struct ChoiceTarget: Identifiable {
        let profile: String
        let identity: CLIIdentity
        var id: String { profile }
    }

    @ObservedObject var store: Store
    @ObservedObject private var protection: ProtectionController
    @ObservedObject private var connection: CLIConnectionController
    @Binding private var reportsSecondaryLine: Bool
    @Environment(\.appLanguage) private var language
    @State private var copyHover = false
    @State private var openHover = false
    @State private var showHelp = false
    @State private var choiceTarget: ChoiceTarget?
    @State private var restoreTarget: ChoiceTarget?
    @State private var confirmRestore = false
    @State private var officialReportActive = false
    @State private var copyFeedback: Bool?
    @State private var copyFeedbackSequence = 0

    init(store: Store, showsSecondaryLine: Binding<Bool> = .constant(false)) {
        self.store = store
        self.protection = store.protection
        self.connection = store.cliConnection
        self._reportsSecondaryLine = showsSecondaryLine
    }

    private func t(_ key: String, arguments: [String: String] = [:]) -> String {
        appText(key, language: language, arguments: arguments)
    }

    private func generated(_ message: String) -> String {
        if message == protection.lastDecision.message {
            return AppLocalization.decision(protection.lastDecision, language: language)
        }
        return AppLocalization.message(message, language: language)
    }

    private var accountName: String {
        let profile = connection.expectedProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        return profile.isEmpty ? t("cli.currentAccount") : profile
    }

    private var subscriptionDesktop: Bool { protection.desktopScope == .subscription }
    private var showsConnectionPhase: Bool {
        subscriptionDesktop && (officialReportActive || connection.isBusy || verifiedMatch
            || [.waitingForLogin, .mismatched, .failed].contains(connection.phase))
    }

    private var summaryTitle: String {
        t(subscriptionDesktop ? "cli.title" : "cli.defaultTitle")
    }

    private var summaryIcon: String { "terminal" }

    private var verifiedMatch: Bool {
        connection.phase == .matched && connection.choice != nil && connection.checkedAt != nil
    }

    private var hasCurrentPrincipalBinding: Bool {
        guard let binding = connection.currentBinding,
              let identity = store.active?.snapshot?.identity else { return false }
        return binding.identity.samePrincipal(as: identity)
    }

    private func directoryTitle(_ choice: CLIBindingChoice) -> String {
        t(choice == .isolated ? "cli.isolatedDirectory" : "cli.defaultDirectory")
    }

    private var summaryDirectory: CLIBindingChoice? {
        if verifiedMatch { return connection.choice }
        guard hasCurrentPrincipalBinding else { return nil }
        return connection.currentBinding?.choice
    }

    private func accountSummary(_ state: String) -> String {
        let identity = "\(state) · \(accountName)"
        guard let choice = summaryDirectory else { return identity }
        return "\(identity) · \(directoryTitle(choice))"
    }

    private var connectionStatus: String {
        switch connection.phase {
        case .unlinked: return t("cli.unlinked")
        case .checking: return t("cli.checkingIdentity")
        case .choosing: return t("cli.choosing")
        case .opening: return t("cli.opening")
        case .waitingForLogin: return t("cli.waitingForLogin")
        case .matched:
            return verifiedMatch ? t("cli.verified") : t("cli.unconfirmedIdentity")
        case .mismatched: return t("cli.accountMismatch")
        case .unconfirmed: return t("cli.unconfirmedIdentity")
        case .failed: return t(connection.failureTitle ?? "cli.openFailed")
        }
    }

    private var connectionStatusColor: Color {
        switch connection.phase {
        case .mismatched, .waitingForLogin: return .warn
        case .failed: return .bad
        case .unlinked, .checking, .choosing, .opening, .matched, .unconfirmed: return .sub
        }
    }

    private var connectionDetail: String? {
        if connection.phase == .matched, !verifiedMatch {
            if let reason = connection.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return generated(reason)
            }
            return t("cli.unconfirmedDetail")
        }
        if let route = connection.routeDecision { return AppLocalization.decision(route, language: language) }
        if [.failed, .mismatched, .unconfirmed].contains(connection.phase),
           let reason = connection.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            return generated(reason)
        }
        switch connection.phase {
        case .unlinked: return t("cli.unlinkedDetail")
        case .checking: return t("cli.checkingIdentity")
        case .opening: return t("cli.opening")
        case .choosing: return t("cli.choiceRequiredDetail")
        case .matched:
            return verifiedMatch ? t("cli.verifiedReportDetail", arguments: ["account": accountName]) : t("cli.unconfirmedDetail")
        case .waitingForLogin:
            if let reason = connection.lastFailureReason {
                return reason.summary(english: language == "en")
            }
            return connection.detail.map(generated) ?? t("cli.waitingDetail")
        case .mismatched:
            return t("cli.mismatchDetail", arguments: ["account": accountName])
        case .unconfirmed: return t("cli.unconfirmedDetail")
        case .failed: return t("cli.openFailedDetail")
        }
    }

    private var isolatedBinding: Bool {
        connection.preferredChoice == .isolated
    }

    private var defaultMismatch: Bool {
        (store.cliRoutingEnabled || !isolatedBinding) && store.cliStatus == .different
    }

    private var usageLoginRequired: Bool {
        if showsConnectionPhase && verifiedMatch { return false }
        return store.active?.usageState == .loginRequired || ((store.cliRoutingEnabled || !isolatedBinding) && store.cliStatus == .needsLogin)
    }

    private func maskedEmail(_ email: String) -> String? {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = email.firstIndex(of: "@"), separator != email.startIndex,
              email.index(after: separator) != email.endIndex else { return nil }
        let local = email[..<separator]
        let domain = email[email.index(after: separator)...]
        return "\(local.prefix(2))***@\(domain)"
    }

    private var normalIdentity: String? {
        guard subscriptionDesktop else { return nil }
        if verifiedMatch {
            return accountName
        }
        if hasCurrentPrincipalBinding, !showsConnectionPhase, !defaultMismatch, !usageLoginRequired,
           case .sameAccount = connection.localRecord {
            return accountName
        }
        return nil
    }

    private var verifiedIdentityDetail: String? {
        guard subscriptionDesktop, verifiedMatch else { return nil }
        return t("cli.verifiedReportDetail", arguments: ["account": accountName])
    }

    var showsSecondaryLine: Bool {
        !terminalSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var mismatchedTerminalSummary: String {
        let identity = isolatedBinding ? nil : advancedAccountDetail
        return "\(t("cli.recordDifferent")) · \(identity ?? t("cli.unconfirmedIdentity"))"
    }

    private var terminalSummary: String {
        if showsConnectionPhase, connection.phase == .mismatched { return mismatchedTerminalSummary }
        if !showsConnectionPhase {
            if defaultMismatch { return mismatchedTerminalSummary }
            if case .differentAccount = connection.localRecord { return mismatchedTerminalSummary }
        }
        if normalIdentity != nil {
            return accountSummary(verifiedMatch ? t("cli.verified") : t("cli.saved"))
        }
        return terminalStatus
    }

    private var terminalStatus: String {
        if showsConnectionPhase { return connectionStatus }
        if defaultMismatch { return t("cli.recordDifferent") }
        if usageLoginRequired { return t("cli.summaryLoginRequired") }
        switch connection.localRecord {
        case .sameAccount: return accountName
        case .differentAccount: return t("cli.recordDifferent")
        case .notPrepared: return t("cli.recordMissing")
        case .unconfirmed: return t("cli.recordUnconfirmed")
        }
    }

    private var terminalStatusColor: Color {
        if showsConnectionPhase { return connectionStatusColor }
        if defaultMismatch || usageLoginRequired { return .warn }
        if case .differentAccount = connection.localRecord { return .warn }
        return .sub
    }

    private var terminalDetail: String {
        if let verifiedIdentityDetail { return verifiedIdentityDetail }
        if normalIdentity != nil { return t("cli.savedDetail") }
        if showsConnectionPhase { return connectionDetail ?? accountName }
        if defaultMismatch { return t("cli.recordDifferentDetail", arguments: ["account": accountName]) }
        if usageLoginRequired { return t("cli.usageLoginHelp") }
        switch connection.localRecord {
        case .sameAccount:
            return t("cli.recordSameDetail")
        case .differentAccount:
            return t("cli.recordDifferentDetail", arguments: ["account": accountName])
        case .notPrepared:
            return t("cli.recordMissingDetail", arguments: ["account": accountName])
        case .unconfirmed:
            return t("cli.recordUnconfirmedDetail", arguments: ["account": accountName])
        }
    }

    private var terminalBoundary: String? {
        if showsConnectionPhase {
            switch connection.phase {
            case .matched where verifiedMatch: return t("cli.verifiedMatchHelp")
            case .waitingForLogin, .mismatched, .unconfirmed: return t("cli.officialReportHelp")
            default: return nil
            }
        }
        if defaultMismatch { return t("cli.recordDifferentHelp") }
        switch connection.localRecord {
        case .sameAccount: return nil
        case .differentAccount: return t("cli.recordDifferentHelp")
        case .notPrepared: return t("cli.recordMissingHelp")
        case .unconfirmed: return t("cli.recordUnconfirmedHelp")
        }
    }

    private var opensTerminalOptions: Bool {
        (showsConnectionPhase && connection.phase == .mismatched) || defaultMismatch
    }

    private func openTerminalTitle(_ choice: CLIBindingChoice) -> String {
        t(choice == .isolated ? "cli.openIsolatedDirectory" : "cli.openDefaultDirectory")
    }

    private var primaryDirectory: CLIBindingChoice? {
        if showsConnectionPhase, [.waitingForLogin, .failed].contains(connection.phase) { return nil }
        if opensTerminalOptions || usageLoginRequired { return nil }
        return connection.currentBinding?.choice
    }

    private var primaryTitle: String {
        if showsConnectionPhase {
            if connection.phase == .waitingForLogin { return t("cli.confirmLogin") }
            if connection.phase == .failed {
                return t(connection.failureTitle == "cli.routeNotVerified" ? "cli.recheckProxy" : "cli.retry")
            }
        }
        if opensTerminalOptions { return t("cli.loginOptions") }
        if connection.currentBinding == nil { return t("cli.chooseDirectoryShort") }
        if usageLoginRequired { return t("cli.signInShort") }
        if primaryDirectory != nil { return t("cli.open") }
        return t("cli.chooseDirectoryShort")
    }

    private var showsPrimaryAction: Bool {
        subscriptionDesktop && !connection.isBusy
    }

    private var showsMoreActions: Bool {
        subscriptionDesktop && showsConnectionPhase && connection.phase == .waitingForLogin
    }

    private var primaryActionHelp: String {
        if showsConnectionPhase, connection.phase == .waitingForLogin { return t("cli.confirmLoginHelp") }
        if showsConnectionPhase, connection.phase == .failed { return primaryTitle }
        if opensTerminalOptions { return t("cli.terminalOptionsHelp") }
        if usageLoginRequired { return t("cli.signInNamed", arguments: ["account": accountName]) }
        if let choice = primaryDirectory {
            return t("cli.openBindingHelp", arguments: ["account": accountName, "directory": directoryTitle(choice)])
        }
        return t("cli.chooseDirectory")
    }

    private func runPrimaryAction(showLoginChoices: Bool = false) {
        guard subscriptionDesktop, !controlsLocked, !connection.isBusy else { return }
        showHelp = false
        store.banner = nil
        if !showLoginChoices, showsConnectionPhase, connection.phase == .waitingForLogin {
            officialReportActive = true
            Task { await connection.confirmLogin() }
            return
        }
        let showOptions = showLoginChoices || opensTerminalOptions || connection.currentBinding == nil
        officialReportActive = false
        let target = store.current
        Task {
            guard await store.prepareTerminalIdentity() else { return }
            guard subscriptionDesktop, store.current == target, !controlsLocked, !connection.isBusy else {
                connection.contextDidChange()
                return
            }
            officialReportActive = true
            await connection.open(showLoginChoices: showOptions)
        }
    }

    private var controlsLocked: Bool {
        store.updating || store.busy != nil || store.refreshing || store.statusRefreshInProgress
    }

    /// The advanced default-CLI status keeps its last result while a background check is in flight.
    private var checking: Bool { store.cliStatusRefreshing }

    /// When the last check finished. Says nothing about whether it succeeded.
    private var checkedLine: String {
        guard let date = store.cliStatusCheckedAt else { return checking ? t("common.checking") : t("cli.notChecked") }
        let value = AppLocalization.date(date, language: language, dateStyle: .short, timeStyle: .short, relative: true)
        let when = t("cli.lastCheck", arguments: ["date": value])
        return checking ? when + t("cli.newCheck") : when
    }

    private var observedLine: String {
        guard let date = store.cliStatusCheckedAt else {
            return t(checking ? "cli.observing" : "cli.notObserved")
        }
        let value = AppLocalization.date(date, language: language, dateStyle: .short, timeStyle: .short, relative: true)
        return t("cli.lastObservation", arguments: ["date": value])
    }

    private var canCopyScoped: Bool { protection.desktopScope == .subscription }

    /// Green needs a real comparison against a subscription desktop. A `matched` seen under another
    /// scope is stale (the backend invalidates on scope change) and is never shown as a match.
    private var matched: Bool { store.cliStatus == .matched && protection.desktopScope == .subscription }

    /// Identity verified remotely, but an API / unknown desktop left nothing to compare. Taken only
    /// from the backend flag, never from email, cache or detail text, and never treated as a match.
    private var standaloneVerified: Bool {
        store.cliStatus == .unverified && store.cliStandaloneVerified && protection.desktopScope != .subscription
    }

    private var status: String {
        switch store.cliStatus {
        case .unverified: return t(standaloneVerified ? "cli.identityVerified" : "cli.unverified")
        case .matched: return t(matched ? "cli.matched" : "cli.subscriptionIdentity")
        case .different: return t(subscriptionDesktop ? "cli.different" : "cli.subscriptionIdentity")
        case .needsLogin: return t("cli.needsLogin")
        case .otherAuthentication: return t("cli.otherAuthentication")
        // A limit of this app's checker, not a terminal fault: neutral colour, no "unsupported" alarm.
        case .unsupportedStorage: return t("cli.unsupported")
        // Local report from the official CLI: not remote validation, not a desktop comparison.
        case .reported: return t("cli.reported")
        case .refreshNeeded: return t("cli.refreshNeeded")
        }
    }

    private var statusColor: Color {
        switch store.cliStatus {
        case .matched: return matched ? .good : .sub
        case .different: return subscriptionDesktop ? .warn : .sub
        case .refreshNeeded: return .warn
        case .unverified, .needsLogin, .otherAuthentication, .unsupportedStorage, .reported: return .sub
        }
    }

    private var accountDetail: String? {
        let value = [store.cliProfile, store.cliEmail].compactMap { $0 }.joined(separator: "  ·  ")
        return value.isEmpty ? nil : value
    }

    private var advancedAccountDetail: String? {
        let value = [store.cliProfile, store.cliEmail.flatMap(maskedEmail)].compactMap { $0 }.joined(separator: "  ·  ")
        return value.isEmpty ? nil : value
    }

    private var detail: String {
        switch store.cliStatus {
        case .unverified:
            // Identity only before any check or after an independent online verification; once a
            // check has run and failed, the failure reason must not be hidden behind the account.
            if standaloneVerified { return accountDetail ?? t("cli.noDesktopComparison") }
            if store.cliStatusCheckedAt == nil { return accountDetail ?? t("cli.notChecked") }
            if let reason = store.cliStatusDetail, !reason.isEmpty { return generated(reason) }
            return t("cli.noResult")
        case .reported: return accountDetail ?? t("cli.localReport")
        case .refreshNeeded: return t("cli.savedCredentials")
        case .matched:
            if !subscriptionDesktop { return accountDetail ?? t("cli.defaultAccountUnknown") }
            return matched ? accountDetail ?? t("cli.matchesDesktop") : t("cli.recheckDesktop")
        case .different: return accountDetail ?? t("cli.defaultAccountUnknown")
        case .needsLogin: return t("cli.noSubscription")
        case .otherAuthentication: return t("cli.mayOverride")
        case .unsupportedStorage: return accountDetail ?? t("cli.checkerUnavailable")
        }
    }

    private var advancedStatus: String {
        if store.cliStatus == .unverified, store.cliStatusCheckedAt == nil { return checkedLine }
        return status
    }

    private var advancedDetail: String? {
        if store.cliStatus == .unverified, store.cliStatusCheckedAt == nil { return nil }
        switch store.cliStatus {
        case .matched: return advancedAccountDetail
        case .different, .reported, .unsupportedStorage: return advancedAccountDetail ?? detail
        case .otherAuthentication: return nil
        default: return detail
        }
    }

    /// Boundary details stay in help; API-mode CLI settings are not covered here.
    private var detailHelp: String {
        switch store.cliStatus {
        case .reported: return t("cli.reportedHelp")
        case .refreshNeeded: return t("cli.refreshHelp")
        case .matched, .different: return t("cli.savedLoginHelp")
        case .unverified where standaloneVerified: return t("cli.standaloneHelp")
        default: return t("cli.defaultHelp")
        }
    }

    private var advancedHelp: String {
        guard store.cliStatusCheckedAt != nil else { return detailHelp }
        return checkedLine + "\n" + detailHelp
    }

    private var copyTitle: String {
        if copyFeedback == true { return t("cli.scopedCopied") }
        if copyFeedback == false { return t("cli.scopedCopyFailed") }
        return t("cli.copyScoped")
    }

    private func copyScopedCommand() {
        guard canCopyScoped, !controlsLocked, !checking else { return }
        copyFeedback = store.copyScopedCLICommand()
        copyFeedbackSequence += 1
        let sequence = copyFeedbackSequence
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard copyFeedbackSequence == sequence else { return }
            copyFeedback = nil
        }
    }

    /// Single mutually-exclusive CLI status row inside the top card.
    /// Consolidates waiting-for-login, open failure, syncable default CLI, and account mismatch
    /// so the popover never stacks competing terminal warnings.
    private enum RowMode: Equatable { case waitingForLogin, failed, syncDefaultCLI, mismatched, follow(CLIFollowPrompt) }
    private var activeRowMode: RowMode? {
        guard subscriptionDesktop else { return nil }
        switch connection.phase {
        case .waitingForLogin: return .waitingForLogin
        case .failed: return .failed
        default: break
        }
        if store.followsInPanel { return store.followPrompt.map(RowMode.follow) }
        if store.canSyncDefaultCLI { return .syncDefaultCLI }
        if connection.phase == .mismatched || connection.localRecord == .differentAccount { return .mismatched }
        return nil
    }
    private var needsRow: Bool { activeRowMode != nil }

    private var rowTitle: String {
        switch activeRowMode {
        case .follow(let prompt):
            switch prompt {
            case .login: return t("cli.loginRow")
            case .mismatch: return t("cli.rowMismatch")
            case .recheck: return t("cli.recheckRow")
            case .upgrade: return t("cli.updateAvailable")
            case .expiry:
                guard let date = store.cliExpectedEnd else { return t("cli.expiring") }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: language == "en" ? "en_US" : "zh_CN")
                formatter.setLocalizedDateFormatFromTemplate("MMMd")
                if store.cliUsesYearLogin { return t("yearLogin.expiryRow", arguments: ["date": formatter.string(from: date)]) }
                return date < Date() ? t("cli.pastRow") :
                    t("cli.expiryRow", arguments: ["date": formatter.string(from: date)])
            }
        case .waitingForLogin: return t("cli.rowWaiting")
        case .failed: return t(connection.failureTitle ?? "cli.rowFailed")
        case .syncDefaultCLI:
            if store.cliStatus == .different { return t("switch.followMismatch") }
            if store.cliStatus == .needsLogin && store.cliRecoverableForCurrent { return t("switch.followNeedsLoginRecoverable") }
            return t("switch.followPending")
        case .mismatched, nil: return t("cli.rowMismatch")
        }
    }
    private var rowTone: Color {
        activeRowMode == .failed ? .bad : .warn
    }
    private var rowSubtitle: String? {
        switch activeRowMode {
        case .follow(.mismatch): return connection.detail.map(generated)
        case .follow(.recheck): return store.yearLoginProblem.map(generated)
        case .follow: return nil
        case .failed, .mismatched:
            if let reason = connection.lastFailureReason {
                let diag = reason.summary(english: language == "en")
                if let extra = connection.detail.map(generated), !extra.isEmpty {
                    return extra + " " + diag
                }
                return diag
            }
            return connection.detail.map(generated)
        case .syncDefaultCLI:
            guard store.cliStatus == .different else { return nil }
            return store.cliProfile ?? store.cliEmail
        case .waitingForLogin:
            return connection.lastFailureReason?.summary(english: language == "en") ?? connection.detail.map(generated)
        case nil: return nil
        }
    }
    private var rowActionTitle: String {
        switch activeRowMode {
        case .follow(let prompt):
            switch prompt {
            case .login: return t("cli.signInShort")
            case .mismatch: return t("cli.reSignIn")
            case .recheck: return t("cli.recheck")
            case .upgrade: return t("cli.updateAction")
            case .expiry: return t("cli.openTerminal")
            }
        case .waitingForLogin: return t("cli.rowDone")
        case .failed: return t(connection.failureTitle == "cli.routeNotVerified" ? "cli.recheckProxy" : "cli.retry")
        case .syncDefaultCLI:
            return t((store.cliStatus == .needsLogin && store.cliRecoverableForCurrent) ? "switch.recoverToDefault" : "switch.retryFollow")
        case .mismatched, nil:
            if store.cliRoutingEnabled && (connection.currentBinding?.choice == .isolated || connection.preferredChoice == .isolated) {
                return t("cli.reSignIn")
            }
            return t("cli.loginOptions")
        }
    }
    private var rowActionProminent: Bool {
        if case .follow = activeRowMode { return true }
        return activeRowMode == .waitingForLogin || activeRowMode == .syncDefaultCLI
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if needsRow { terminalRow }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { connection.contextDidChange() }
        .onChange(of: store.current) { _ in
            officialReportActive = false
            showHelp = false
            choiceTarget = nil
            restoreTarget = nil
            confirmRestore = false
            connection.contextDidChange()
        }
        .onChange(of: protection.desktopScope) { _ in
            officialReportActive = false
            showHelp = false
            choiceTarget = nil
            restoreTarget = nil
            confirmRestore = false
            connection.contextDidChange()
        }
        .onChange(of: store.updating) { updating in
            if updating {
                choiceTarget = nil
                restoreTarget = nil
                confirmRestore = false
            }
        }
        .onChange(of: connection.expectedProfile) { profile in
            if let choiceTarget, profile != choiceTarget.profile {
                officialReportActive = false
                showHelp = false
                self.choiceTarget = nil
            }
            if let restoreTarget, profile != restoreTarget.profile {
                self.restoreTarget = nil
                confirmRestore = false
            }
        }
        .onChange(of: store.active?.snapshot?.identity) { identity in
            officialReportActive = false
            showHelp = false
            if let choiceTarget, identity != choiceTarget.identity {
                self.choiceTarget = nil
            }
            if let restoreTarget, identity != restoreTarget.identity {
                self.restoreTarget = nil
                confirmRestore = false
            }
            connection.contextDidChange()
        }
        .onChange(of: connection.localRecord) { _ in
            if connection.phase != .waitingForLogin, !connection.isBusy,
               connection.phase == .unconfirmed || connection.checkedAt == nil {
                officialReportActive = false
            }
        }
        .onChange(of: connection.checkedAt) { checkedAt in
            if checkedAt == nil, connection.phase != .waitingForLogin, !connection.isBusy {
                officialReportActive = false
            }
        }
        .onChange(of: connection.phase) { phase in
            if phase != .choosing {
                restoreTarget = nil
                confirmRestore = false
            }
            switch phase {
            case .choosing:
                restoreTarget = nil
                confirmRestore = false
                choiceTarget = (store.active?.snapshot?.identity).map {
                    ChoiceTarget(profile: connection.expectedProfile, identity: $0)
                }
            case .mismatched, .opening, .waitingForLogin, .matched:
                choiceTarget = nil
            case .unlinked:
                officialReportActive = false
            case .checking, .unconfirmed, .failed:
                break
            }
        }
        .sheet(item: $choiceTarget) { target in
            choiceSheet(for: target)
        }
        .onChange(of: choiceTarget?.id) { id in
            if id == nil {
                restoreTarget = nil
                confirmRestore = false
            }
        }
    }

    private var primaryAction: some View {
        Button { runPrimaryAction() } label: {
            Text(primaryTitle).truncationMode(.tail)
                .font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 8)
                .frame(minWidth: 48).frame(height: 28)
                .foregroundColor(.claude)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(Color.claude.opacity(openHover ? 0.16 : 0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(controlsLocked || connection.isBusy)
        .opacity(controlsLocked || connection.isBusy ? 0.55 : 1)
        .onHover { openHover = $0 }
        .help(primaryActionHelp)
        .accessibilityLabel(primaryTitle)
        .accessibilityHint(primaryActionHelp)
    }

    private var terminalRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").font(.system(size: 11, weight: .medium)).foregroundColor(.sub)
                Text(rowTitle).font(.system(size: 11.5, weight: .semibold)).foregroundColor(rowTone)
                    .lineLimit(1).truncationMode(.tail).layoutPriority(1)
                    .help(rowTitle)
                if let rowSubtitle, connection.phase != .waitingForLogin {
                    Text(rowSubtitle).font(.system(size: 10.5)).foregroundColor(.sub)
                        .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                        .help(rowSubtitle)
                }
                Spacer(minLength: 6)
                if connection.isBusy || store.cliRecoveryChecking || (store.cliStatusRefreshing && store.followsInPanel) {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(t("cli.rowVerifying")).font(.system(size: 10.5, weight: .medium)).foregroundColor(.sub)
                    }
                    .frame(height: 26)
                } else {
                    if store.offersYearLoginRenewal, activeRowMode == .follow(.expiry) {
                        Button { store.showYearLoginSheet = true } label: {
                            Text(t("yearLogin.renew")).font(.system(size: 10, weight: .medium)).foregroundColor(.sub)
                                .lineLimit(1).fixedSize()
                                .padding(.horizontal, 6).frame(height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if activeRowMode == .syncDefaultCLI && store.cliStatus == .different {
                        Button { runPrimaryAction(showLoginChoices: true) } label: {
                            Text(t("cli.changeDirectory")).font(.system(size: 10, weight: .medium)).foregroundColor(.sub)
                                .padding(.horizontal, 6).frame(height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(controlsLocked)
                    }
                    Button {
                        if case .follow(let prompt) = activeRowMode {
                            Task { await store.handleFollowPrompt(prompt) }
                        } else if activeRowMode == .syncDefaultCLI {
                            store.banner = nil
                            Task { await store.syncDefaultCLI() }
                        } else if activeRowMode == .mismatched && store.cliRoutingEnabled
                            && (connection.currentBinding?.choice == .isolated || connection.preferredChoice == .isolated),
                                  let identity = store.active?.snapshot?.identity, identity.isComplete {
                            store.banner = nil
                            let pinned = CLIConnectionContext(profile: store.current, identity: identity)
                            Task { await connection.reSignInIsolated(for: pinned) }
                        } else {
                            runPrimaryAction(showLoginChoices: activeRowMode == .mismatched)
                        }
                    } label: {
                        Text(rowActionTitle).font(.system(size: 10.5, weight: .semibold)).lineLimit(1).fixedSize()
                            .padding(.horizontal, 11).frame(height: 26)
                            .foregroundColor(rowActionProminent ? .claude : .txt)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(rowActionProminent ? Color.claude.opacity(0.12) : Color.warmTint(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 7)
                                .stroke(rowActionProminent ? Color.claude.opacity(0.3) : Color.stroke, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(controlsLocked || (activeRowMode == .syncDefaultCLI && store.currentCLIRecoveryRunning))
                    .opacity(controlsLocked || (activeRowMode == .syncDefaultCLI && store.currentCLIRecoveryRunning) ? 0.5 : 1)
                    .help(store.followsInPanel ? rowActionTitle :
                          (activeRowMode == .syncDefaultCLI ? t("switch.retryFollowHelp") : primaryActionHelp))
                    .accessibilityLabel(rowActionTitle)
                    if activeRowMode == .failed {
                        Button { connection.dismissFailure() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(.sub)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(t("protection.dismissAccessibility"))
                        .accessibilityLabel(t("protection.dismissAccessibility"))
                    }
                }
            }
            if activeRowMode == .waitingForLogin {
                let confirmedFailure = connection.lastFailureReason?.summary(english: language == "en")
                let hintText = confirmedFailure ?? rowSubtitle ?? t("cli.rowHint")
                Text(hintText).font(.system(size: 10.5))
                    .foregroundColor(confirmedFailure == nil ? .sub : .warn)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if confirmedFailure != nil {
                        drawerChip(t("cli.reSignIn")) {
                            Task { await connection.retryWaitingSignIn() }
                        }
                    } else {
                        drawerChip(t("cli.returnToAuthorizationTerminal")) { connection.returnToAuthorizationTerminal() }
                    }
                    if !store.followsInPanel {
                        drawerChip(t("cli.changeDirectory")) { runPrimaryAction(showLoginChoices: true) }
                    }
                    Spacer(minLength: 0)
                    Button(t("common.cancel")) { connection.cancelWaiting() }
                        .buttonStyle(.plain).font(.system(size: 10.5)).foregroundColor(.sub)
                }
            }
            if showHelp { advancedDetails }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Color.stroke.opacity(0.4)).frame(height: 1) }
    }

    private func drawerChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 9).frame(height: 24).foregroundColor(.txt)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.warmTint(0.05)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(controlsLocked || connection.isBusy)
        .opacity(controlsLocked || connection.isBusy ? 0.5 : 1)
    }

    private var helpPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            if subscriptionDesktop {
                VStack(alignment: .leading, spacing: 4) {
                    Text(terminalSummary).font(.system(size: 11, weight: .semibold)).foregroundColor(.txt)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(terminalDetail).font(.system(size: 10.5)).foregroundColor(terminalStatusColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .help(terminalBoundary ?? t("cli.statusHelp"))
                if showsPrimaryAction {
                    primaryAction
                }
                if showsConnectionPhase, connection.phase == .waitingForLogin {
                    HStack(spacing: 6) {
                        drawerChip(t("cli.returnToAuthorizationTerminal")) { connection.returnToAuthorizationTerminal() }
                        drawerChip(t("cli.relogin")) { runPrimaryAction(showLoginChoices: true) }
                    }
                    Text(t("cli.authorizationFallbackHelp"))
                        .font(.system(size: 10)).foregroundColor(.sub)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                } else if !opensTerminalOptions {
                    drawerChip(t("cli.loginOptions")) { runPrimaryAction(showLoginChoices: true) }
                }
                Divider().opacity(0.5)
                advancedDetails
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(status).font(.system(size: 11, weight: .semibold)).foregroundColor(statusColor)
                    if store.cliStatus != .otherAuthentication {
                        Text(detail).font(.system(size: 10.5)).foregroundColor(.sub)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(observedLine).font(.system(size: 10)).foregroundColor(.sub)
                    Text(t("cli.defaultObservationHelp")).font(.system(size: 10)).foregroundColor(.sub)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(width: subscriptionDesktop ? 320 : 256, alignment: .leading).padding(12)
    }

    private var advancedDetails: some View {
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(t("cli.defaultStatus")).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.txt)
                            Text(advancedStatus).font(.system(size: 10.5, weight: .medium)).foregroundColor(.sub)
                            if let advancedDetail {
                                Text(advancedDetail).font(.system(size: 10)).foregroundColor(.sub)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .help(advancedHelp)
                        if let binding = connection.currentBinding,
                           let identity = store.active?.snapshot?.identity,
                           binding.identity.samePrincipal(as: identity) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t("cli.boundDirectory"))
                                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(.txt)
                                Text(binding.directory.path)
                                    .font(.system(size: 10)).foregroundColor(.sub)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Link(destination: URL(string: "https://claude.ai/settings/usage")!) {
                            Label(t("refresh.officialUsage"), systemImage: "arrow.up.right")
                                .font(.system(size: 10.5)).foregroundColor(.sub)
                                .frame(height: 28, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(t("refresh.officialUsageHelp"))
                        if canCopyScoped {
                            Button(action: copyScopedCommand) {
                                HStack(spacing: 5) {
                                    Image(systemName: copyFeedback == true ? "checkmark" : "doc.on.doc")
                                    Text(copyTitle)
                                }
                                .font(.system(size: 10.5))
                                .padding(.horizontal, 2).frame(height: 28)
                                .foregroundColor(copyFeedback == false ? .warn : copyHover ? .txt : .sub)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(controlsLocked || checking)
                            .opacity(controlsLocked || checking ? 0.45 : 1)
                            .help(t("cli.copyScopedHelp"))
                            .accessibilityLabel(copyTitle)
                            .onHover { copyHover = $0 }
                        }
                    }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.16)))
    }

    private func choiceActionsDisabled(for target: ChoiceTarget) -> Bool {
        target.profile.isEmpty || controlsLocked || connection.isBusy
    }

    private func choiceSheet(for target: ChoiceTarget) -> some View {
        let restoreAvailable = connection.phase == .choosing && connection.legacyBackupAvailable
        let defaultAvailable = connection.defaultLoginAvailable
        let preferDefault = defaultAvailable && connection.preferredChoice != .isolated
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultPath = (try? CLIBinding.directory(for: .defaultLogin, identity: target.identity, home: home))?.path
        let isolatedPath = (try? operations_isolatedPath(target.identity, home: home))
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("cli.choiceTitle"))
                    .font(.system(size: 16, weight: .semibold)).foregroundColor(.txt)
                Text(t("cli.choiceAccount", arguments: ["account": target.profile]))
                    .font(.system(size: 11)).foregroundColor(.sub)
            }
            if let route = connection.routeDecision {
                Text(AppLocalization.decision(route, language: language))
                    .font(.system(size: 10.5)).foregroundColor(.warn)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let detail = connection.detail, !detail.isEmpty {
                Text(generated(detail)).font(.system(size: 10.5)).foregroundColor(.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if restoreAvailable {
                Button {
                    restoreTarget = target
                    confirmRestore = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.claude)
                            .frame(width: 15, height: 15)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(t("cli.restoreBackupAction")).font(.system(size: 12, weight: .semibold)).foregroundColor(.txt)
                                Text(t("cli.recommended")).font(.system(size: 9.5, weight: .semibold)).foregroundColor(.claude)
                            }
                            Text(t("cli.restoreBackupCardSubtitle")).font(.system(size: 10)).foregroundColor(.sub)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.claude.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.claude.opacity(0.75), lineWidth: 1))
                    .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(choiceActionsDisabled(for: target))
                .opacity(choiceActionsDisabled(for: target) ? 0.45 : 1)
            }
            if defaultAvailable {
                terminalOption(connection.defaultMatches ? openTerminalTitle(.defaultLogin)
                               : t("cli.defaultLoginAction"), choice: .defaultLogin, target: target, prominent: !restoreAvailable && preferDefault,
                               path: defaultPath)
            } else if connection.detail == nil {
                Text(t("cli.defaultUnavailable")).font(.system(size: 11)).foregroundColor(.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
            terminalOption(openTerminalTitle(.isolated),
                           choice: .isolated, target: target, prominent: !restoreAvailable && !preferDefault, path: isolatedPath)
            HStack(spacing: 10) {
                Spacer()
                Button(t("common.cancel")) { choiceTarget = nil }
                    .buttonStyle(.bordered)
            }
        }
        .padding(20).frame(width: 390, alignment: .leading)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .confirmationDialog(t("cli.restoreBackupTitle", arguments: ["account": restoreTarget?.profile ?? target.profile]),
                            isPresented: $confirmRestore, titleVisibility: .visible) {
            Button(t("cli.restoreBackupConfirm"), role: .destructive) {
                guard let target = restoreTarget else { return }
                restoreLegacyBackup(target)
            }
            Button(t("common.cancel"), role: .cancel) { restoreTarget = nil }
        } message: {
            Text(t("cli.restoreBackupBody", arguments: ["account": restoreTarget?.profile ?? target.profile]))
        }
        .onChange(of: confirmRestore) { presented in
            if !presented { restoreTarget = nil }
        }
    }

    private func operations_isolatedPath(_ identity: CLIIdentity, home: URL) throws -> String {
        if let binding = connection.currentBinding, binding.choice == .isolated { return binding.directory.path }
        return try CLIBinding.directory(for: .isolated, identity: identity, home: home).path
    }

    @ViewBuilder private func terminalOption(_ title: String, choice: CLIBindingChoice,
                                             target: ChoiceTarget, prominent: Bool, path: String?) -> some View {
        Button { chooseAndOpen(choice, target: target) } label: {
            HStack(spacing: 10) {
                Circle().stroke(prominent ? Color.claude : Color.sub, lineWidth: prominent ? 5 : 1.5)
                    .frame(width: 15, height: 15)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 12, weight: .semibold)).foregroundColor(.txt)
                        if prominent {
                            Text(t("cli.recommended")).font(.system(size: 9.5, weight: .semibold)).foregroundColor(.claude)
                        }
                    }
                    if let path {
                        Text(path).font(.system(size: 10, design: .monospaced)).foregroundColor(.sub)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(prominent ? Color.claude.opacity(0.06) : Color.warmTint(0.02)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(prominent ? Color.claude.opacity(0.7) : Color.stroke, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(choiceActionsDisabled(for: target))
        .opacity(choiceActionsDisabled(for: target) ? 0.45 : 1)
        .help(path ?? title)
        .accessibilityLabel(title + (path.map { ", " + $0 } ?? ""))
    }

    private func restoreLegacyBackup(_ target: ChoiceTarget) {
        confirmRestore = false
        restoreTarget = nil
        guard !choiceActionsDisabled(for: target), subscriptionDesktop,
              connection.phase == .choosing, connection.legacyBackupAvailable,
              target.profile == connection.expectedProfile, target.profile == store.current,
              store.active?.snapshot?.identity == target.identity else {
            choiceTarget = nil
            connection.contextDidChange()
            return
        }
        officialReportActive = true
        choiceTarget = nil
        Task {
            guard subscriptionDesktop, !controlsLocked, connection.phase == .choosing,
                  connection.legacyBackupAvailable, target.profile == connection.expectedProfile,
                  target.profile == store.current, store.active?.snapshot?.identity == target.identity else {
                connection.contextDidChange()
                return
            }
            await connection.restoreLegacyBackup(for: .init(profile: target.profile, identity: target.identity))
        }
    }

    private func chooseAndOpen(_ choice: CLIBindingChoice, target: ChoiceTarget) {
        guard !choiceActionsDisabled(for: target) else { return }
        let profile = target.profile
        let identity = target.identity
        restoreTarget = nil
        confirmRestore = false
        officialReportActive = true
        choiceTarget = nil
        Task {
            guard subscriptionDesktop, !controlsLocked, profile == connection.expectedProfile, profile == store.current,
                  let currentIdentity = store.active?.snapshot?.identity,
                  currentIdentity == identity else {
                connection.contextDidChange()
                return
            }
            await connection.choose(choice)
        }
    }
}

struct UsageMetric: View {
    let title: String
    let value: Double?
    let reset: String?
    let shortReset: String?
    let resetHelp: String
    var stale = false
    var prominent = false
    @Environment(\.appLanguage) private var language

    private var barColor: Color {
        guard let value, !stale else { return .sub }
        let remaining = value.rounded()
        if remaining <= 20 { return .bad }
        if remaining <= 50 { return .warn }
        return .good
    }

    /// Warm champagne live numbers at rest so semantic bars stay calm without looking stark white,
    /// shifting to warm vermilion only when remaining quota is critically low (<= 20%).
    private var numberColor: Color {
        guard let value else { return .sub }
        if stale { return .staleValue }
        return value.rounded() <= 20 ? .bad : .liveValue
    }

    var body: some View {
        let numColor = numberColor
        let low = !stale && (value?.rounded() ?? 100) <= 20
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.panelSecondary)
                .lineLimit(1).minimumScaleFactor(0.90)
                .frame(height: 14, alignment: .leading)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value == nil ? "—" : pct(value))
                    .font(.system(size: stale ? 20 : (prominent ? 26 : 23), weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundColor(numColor)
                if value != nil {
                    Text("%").font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundColor(numColor.opacity(low ? 0.88 : 0.68))
                }
            }
            .frame(height: 30, alignment: .bottomLeading)
            if !stale {
                Bar(value: value, color: barColor, track: Color(hex: 0xF4E6D0, 0.11), height: 4)
            } else if reset != nil {
                Color.clear.frame(height: 4)
            }
            if let reset {
                Group {
                    if let shortReset {
                        HStack(spacing: 3.5) {
                            Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .medium))
                            Text(shortReset).lineLimit(1).minimumScaleFactor(0.92)
                        }
                    } else {
                        Text(reset).lineLimit(2)
                    }
                }
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundColor(.sub)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(resetHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, value.map { pct($0) + "%" },
                             low ? appText("usage.lowRemaining", language: language) : nil,
                             stale && value != nil ? appText("usage.staleBadge", language: language) : nil, reset]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(resetHelp)
    }
}

struct ProfileCard: View {
    let p: Profile
    let active: Bool
    /// The last-used saved profile while the desktop is API / unknown: kept in place but not marked
    /// current, since it says nothing about the identity the desktop is actually using.
    var savedOnly = false
    let busy: Bool
    let onSwitch: () -> Void
    @Environment(\.appLanguage) private var language
    @State private var hover = false
    @State private var cardHover = false

    /// Every account card shares one height, so empty / loading / failed cards sit on the same
    /// row rhythm as data cards instead of floating at their own height.
    static let height: CGFloat = 156

    private func t(_ key: String, arguments: [String: String] = [:]) -> String {
        appText(key, language: language, arguments: arguments)
    }

    private struct Placeholder {
        let icon: String
        let title: String
        var detail: String?
        var color: Color = .panelSecondary
        var spinner = false
    }

    private var placeholder: Placeholder {
        if !p.signedIn { return Placeholder(icon: "person.crop.circle.badge.plus", title: t(active ? "usage.activeSignIn" : "usage.signInAfterSwitch")) }
        switch p.usageState {
        case .loading: return Placeholder(icon: "", title: t("usage.loading"), spinner: true)
        case .blocked:
            return Placeholder(icon: "shield.lefthalf.filled", title: t("usage.notRequested"), detail: t("usage.afterProtection"))
        case .loginRequired:
            return Placeholder(icon: "person.crop.circle.badge.exclamationmark", title: t("cli.summaryLoginRequired"), color: .warn)
        case .failed:
            return Placeholder(icon: "exclamationmark.triangle", title: t("usage.failed"),
                               detail: p.error.map { AppLocalization.message($0, language: language) }, color: .warn)
        case .notRequested, .cached, .loaded: return Placeholder(icon: "chart.bar", title: t("usage.noData"))
        }
    }

    var body: some View {
        let s = p.snapshot
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            Text(p.name).fixedSize()
                            if let plan = s?.plan { PlanLabel(plan: plan) }
                        }
                        Text(p.name).lineLimit(1)
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.txt)
                    .help([p.name, s?.plan].compactMap { $0 }.joined(separator: " · "))
                    if p.signedIn { CopyableAccountLine(profile: p, fontSize: 11) }
                }
                Spacer(minLength: 0)
                // The top-right slot is shared: other cards put a switch action here, the current card
                // a plain status mark so it never reads as a second, selectable control.
                if active {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                        Text(t("common.current")).font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.panelAccent)
                    .fixedSize().frame(height: 22)
                    .help(t("account.currentHelp"))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(t("account.current"))
                } else if savedOnly {
                    Text(t("common.saved")).font(.system(size: 10, weight: .medium)).foregroundColor(.sub)
                        .padding(.horizontal, 7).frame(height: 22)
                        .background(Capsule().fill(Color.warmTint(0.05)))
                        .overlay(Capsule().stroke(Color.hairline, lineWidth: 0.75))
                        .help(t("account.savedHelp"))
                        .accessibilityLabel(t("account.savedAccessibility"))
                } else {
                    Button(action: onSwitch) {
                        Text(t(p.signedIn ? "common.switch" : "usage.switchSignIn"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(hover ? .txt : .txt.opacity(0.9))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6.5)
                                .fill(Color.warmTint(hover ? 0.13 : 0.06)))
                            .overlay(RoundedRectangle(cornerRadius: 6.5)
                                .stroke(hover ? Color.hairlineStrong : Color.hairline, lineWidth: 1))
                            .contentShape(RoundedRectangle(cornerRadius: 6.5))
                    }
                    .buttonStyle(.plain).disabled(busy).opacity(busy ? 0.45 : 1)
                    .help(t(p.signedIn ? "account.switchHelp" : "usage.switchSignInHelp"))
                    .accessibilityLabel(t(p.signedIn ? "common.switch" : "usage.switchSignIn") + " " + p.name)
                    .onHover { hover = $0 }
                    .animation(.easeOut(duration: 0.12), value: hover)
                }
            }

            if p.signedIn, let snapshot = s,
               [snapshot.session, snapshot.weekly, snapshot.weeklyFable, snapshot.weeklySonnet, snapshot.weeklyOpus].contains(where: { $0 != nil }) {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let sampled = fullDateTime(snapshot.fetchedAt, language: language)
                    let quota = QuotaPresentation(snapshot: snapshot, state: p.usageState,
                                                  language: language, now: context.date)
                    let shown = quota.windows
                    VStack(alignment: .leading, spacing: 0) {
                        Spacer(minLength: 0)
                        HStack(alignment: .top, spacing: 9) {
                            ForEach(shown, id: \.0) { key, window in
                                let shortWindow = key == "usage.fiveHours"
                                let expired = window.resetsAt.map { $0 <= context.date } ?? false
                                if key != shown.first?.0 {
                                    Rectangle()
                                        .fill(Color.hairline)
                                        .frame(width: 1)
                                        .padding(.vertical, 2)
                                }
                                UsageMetric(title: quota.titleForWindow(key, expired: expired, language: language),
                                            value: expired && !quota.historical ? nil : left(window),
                                            reset: quota.historical ? nil : recordedReset(window.resetsAt, language: language, now: context.date),
                                            shortReset: window.resetsAt.flatMap { date in
                                                guard date > context.date else { return nil }
                                                return recordedReset(date, language: language, now: context.date, abbreviated: true)
                                            },
                                            resetHelp: t(shortWindow ? "usage.fiveHoursResetHelp" : key == "usage.weekly"
                                                ? "usage.weeklyResetHelp" : "usage.modelWeeklyResetHelp", arguments: [
                                                    "reset": fullDateTime(window.resetsAt, language: language), "sampled": sampled
                                                ]) + (quota.historical || expired ? "\n" + t("usage.resetDueCachedHelp") : ""),
                                            stale: quota.historical || expired,
                                            prominent: shown.count == 1)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        if let caption = quota.caption {
                            HStack(spacing: 4) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 10, weight: .medium))
                                Text(caption)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundColor(.staleNotice)
                            .padding(.top, 9)
                            .help(t("usage.resetDueCachedHelp") + "\n" + sampled)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            } else {
                let ph = placeholder
                Spacer(minLength: 0)
                VStack(spacing: 6) {
                    if ph.spinner {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: ph.icon).font(.system(size: 16, weight: .light)).foregroundColor(ph.color.opacity(0.85))
                    }
                    Text(ph.title).font(.system(size: 11.5, weight: .regular)).foregroundColor(ph.color)
                        .multilineTextAlignment(.center).lineLimit(2)
                    if let detail = ph.detail {
                        Text(detail).font(.system(size: 9.5)).foregroundColor(.sub)
                            .multilineTextAlignment(.center).lineLimit(2).help(detail)
                    }
                }
                .frame(maxWidth: .infinity)
                .help(p.usageState == .blocked ? t("usage.blockedHelp") : "")
                Spacer(minLength: 0)
            }
        }
        .padding(13)
        .frame(height: Self.height)
        // Current card: one warm hairline and a slightly lifted surface; the mark above names it.
        .background(RoundedRectangle(cornerRadius: 13).fill(active ? Color.cardHi : Color.card))
        .overlay(RoundedRectangle(cornerRadius: 13)
            .stroke(active ? Color.claude.opacity(0.42) : (cardHover && !savedOnly ? Color.hairlineStrong : Color.hairline), lineWidth: 1))
        .overlay(alignment: .top) {
            if active {
                RoundedRectangle(cornerRadius: 13)
                    .fill(LinearGradient(colors: [Color.claude.opacity(0.05), .clear], startPoint: .top, endPoint: .bottom))
                    .frame(height: 44).allowsHitTesting(false)
            }
        }
        .onHover { cardHover = $0 }
        .animation(.easeOut(duration: 0.14), value: cardHover)
    }
}

/// The original "add another account" entry: always the last cell of the account grid, at today's
/// compact card height, whatever the account count. Idle it is one button; editing it holds the name
/// field, Return adds, Esc or 取消 leaves without adding.
struct AddAccountEntry: View {
    var existingNames: [String] = []
    let onAdd: (String) -> Void
    @Environment(\.appLanguage) private var language
    @State private var editing = false
    @State private var name = ""
    @State private var hover = false
    @FocusState private var focused: Bool
    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
    }
    private var isDuplicate: Bool {
        !trimmedName.isEmpty && existingNames.contains { $0.caseInsensitiveCompare(trimmedName) == .orderedSame }
    }
    private var valid: Bool {
        ProfileTransaction.validName(trimmedName) && !isDuplicate
    }

    private func t(_ key: String) -> String { appText(key, language: language) }

    var body: some View {
        Group {
            if editing { editor } else { idle }
        }
        .frame(maxWidth: .infinity)
        .frame(height: ProfileCard.height)
        .background(RoundedRectangle(cornerRadius: 13)
            .fill(editing ? Color.card : Color.card.opacity(hover ? 0.72 : 0.24)))
        .overlay(RoundedRectangle(cornerRadius: 13)
            .stroke(editing ? Color.claude.opacity(0.42) : Color.warmTint(hover ? 0.20 : 0.09),
                    style: StrokeStyle(lineWidth: 1, dash: editing ? [] : [5, 4])))
        .animation(.easeOut(duration: 0.14), value: hover)
        .animation(.easeInOut(duration: 0.16), value: editing)
    }

    private var idle: some View {
        Button { editing = true } label: {
            VStack(spacing: 7) {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.warmTint(hover ? 0.08 : 0.04)))
                Text(t("account.add")).font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(hover ? .txt : .panelSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(t("account.addHelp"))
    }

    private var field: some View {
        TextField(t("account.namePlaceholder"), text: $name)
            .textFieldStyle(.plain).font(.system(size: 11.5)).foregroundColor(.txt)
            .focused($focused)
            .onSubmit(commit)
            .onExitCommand(perform: reset)
            .padding(.horizontal, 9).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.bg))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .stroke(isDuplicate ? Color.warn.opacity(0.8) : focused ? Color.claude.opacity(0.65) : Color.hairline, lineWidth: 1))
            .onAppear { DispatchQueue.main.async { focused = true } }
            .accessibilityLabel(t("account.newName"))
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            Button(t("common.cancel"), action: reset).buttonStyle(.plain)
                .font(.system(size: 10.5)).foregroundColor(.sub)
            Button(t("common.add"), action: commit).buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(valid ? .white : .sub)
                .padding(.horizontal, 11).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(valid ? Color.claude : Color.warmTint(0.06)))
                .disabled(!valid)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(t("account.new")).font(.system(size: 11, weight: .semibold)).foregroundColor(.sub)
            field
            HStack { Spacer(minLength: 0); buttons }
        }
        .padding(.horizontal, 14)
    }

    func commit() {
        guard valid else { return }
        onAdd(name)
        reset()
    }

    func reset() {
        name = ""
        focused = false
        editing = false
    }
}

struct FooterIcon: View {
    let icon: String
    let hover: Bool
    var preservesMenuColor = false

    private var color: Color { hover ? .txt : .panelSecondary }

    private var menuImage: NSImage? {
        guard preservesMenuColor else { return nil }
        let configuration = NSImage.SymbolConfiguration(paletteColors: [NSColor(color)])
        guard let image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        image.isTemplate = false
        return image
    }

    var body: some View {
        Group {
            if let image = menuImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 13, height: 13)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(color)
            }
        }
        .frame(width: 28, height: 28)
        .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Color.warmTint(0.08) : .clear))
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

struct FooterButton: View {
    let icon: String; let help: String
    var accessibilityLabel: String? = nil
    var clearHoverAfterAction = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button {
            action()
            if clearHoverAfterAction { hover = false }
        } label: {
            FooterIcon(icon: icon, hover: hover)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(accessibilityLabel ?? help)
        .onHover { hover = $0 }
    }
}

private final class LanguageMenuController: NSObject {
    weak var anchor: NSView?
    private var onSelect: ((String) -> Void)?

    func show(selection: String, onSelect: @escaping (String) -> Void) {
        guard let anchor else { return }
        self.onSelect = onSelect
        defer { self.onSelect = nil }
        let menu = NSMenu()
        for language in AppLocalization.supportedLanguages {
            let item = NSMenuItem(title: language.selfName, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.code
            item.state = language.code == selection ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    @objc private func selectLanguage(_ item: NSMenuItem) {
        guard let code = item.representedObject as? String else { return }
        onSelect?(code)
    }
}

private struct LanguageMenuAnchor: NSViewRepresentable {
    let controller: LanguageMenuController

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        controller.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        controller.anchor = view
    }
}

struct LanguageMenu: View {
    @Binding var selection: String
    @State private var controller = LanguageMenuController()

    var body: some View {
        FooterButton(icon: "globe", help: "语言 / Language", clearHoverAfterAction: true) {
            controller.show(selection: selection) { selection = $0 }
        }
        .background(LanguageMenuAnchor(controller: controller))
        .accessibilityLabel("语言 / Language")
    }
}

@MainActor
struct Panel: View {
    @ObservedObject var store: Store
    @ObservedObject private var terminalConnection: CLIConnectionController
    @ObservedObject var protection: ProtectionController
    var width: CGFloat = 500
    @ObservedObject private var updater = ApplicationUpdater.shared
    @ObservedObject private var updatePresentation = ApplicationUpdatePresentation.shared
    @Environment(\.appLanguage) private var language
    @State private var quitHover = false
    @State private var bannerDismissHover = false
    @State private var updateNoticeSequence = 0
    let cols = [GridItem(.flexible(), spacing: 10, alignment: .top), GridItem(.flexible(), spacing: 10, alignment: .top)]

    private func t(_ key: String, arguments: [String: String] = [:]) -> String {
        appText(key, language: language, arguments: arguments)
    }

    private func generated(_ message: String) -> String {
        if message == protection.lastDecision.message {
            return AppLocalization.decision(protection.lastDecision, language: language)
        }
        return AppLocalization.message(message, language: language)
    }

    private func dismissUpdateNoticeAfterDelay() {
        updateNoticeSequence += 1
        let sequence = updateNoticeSequence
        guard store.applicationUpdateNotice != nil else { return }
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard updateNoticeSequence == sequence else { return }
            store.applicationUpdateNotice = nil
        }
    }

    /// One timestamp for the newest real sample; unsuccessful attempts never change it.
    private func refreshSummary(now: Date) -> (text: String, color: Color, help: String) {
        let samples = store.profiles.compactMap { profile -> (String, Date)? in
            guard let sample = profile.snapshot, sample.fetchedAt != .distantPast, sample.fetchedAt <= now,
                  [sample.session, sample.weekly, sample.weeklyFable, sample.weeklySonnet, sample.weeklyOpus].contains(where: { $0 != nil }) else { return nil }
            return (profile.name, sample.fetchedAt)
        }
        if let last = samples.map(\.1).max() {
            var help = samples.map { "\($0.0)：\(fullDateTime($0.1, language: language))" }.joined(separator: "\n")
            if let detail = store.usageNotice ?? store.linkedUsageDetails { help += "\n" + generated(detail) }
            if store.usageNotice != nil { return (t("refresh.usingSavedQuota"), .warn, help) }
            if store.linkedUsageDetails != nil { return (t("refresh.partialQuota"), .warn, help) }
            return (t("refresh.sampleAge", arguments: ["age": ago(last, language: language, now: now)]), .sub, help)
        }
        let detail = store.usageNotice ?? store.linkedUsageDetails
        return (t("refresh.never"), .sub, detail.map(generated) ?? t("refresh.neverHelp"))
    }

    private var languageBinding: Binding<String> {
        Binding(get: { store.appLanguage }, set: { store.setAppLanguage($0) })
    }
    init(store: Store, width: CGFloat = 500) {
        self.store = store
        self.terminalConnection = store.cliConnection
        self.protection = store.protection
        self.width = width
    }

    /// Cards in their original order, then the add entry as the last grid cell.
    private var accountGrid: some View {
        LazyVGrid(columns: cols, spacing: 10) {
            ForEach(store.profiles) { p in
                let isSaved = p.name == store.current
                let subscription = protection.desktopScope == .subscription
                ProfileCard(p: p, active: isSaved && subscription, savedOnly: isSaved && !subscription,
                            busy: store.accountSwitchLocked) {
                    Task { await store.switchTo(p.name) }
                }
                .contextMenu {
                    if subscription, p.snapshot?.identity.isComplete == true {
                        Button {
                            Task { await store.openPinnedTerminal(p.name) }
                        } label: {
                            Label(appText("cli.openPinned", language: language, arguments: ["account": p.name]),
                                  systemImage: "terminal")
                        }
                        .disabled(store.terminalChangeLocked)
                    }
                }
            }
            AddAccountEntry(existingNames: store.profiles.map(\.name)) { store.addProfile($0) }
        }
    }

    var body: some View {
        let refreshLocked = store.updating || store.busy != nil || store.refreshing || store.statusRefreshInProgress
        let quitLocked = store.busy != nil || protection.working || store.cliConnection.isBusy
        VStack(spacing: 10) {
            VStack(spacing: 0) {
                Header(store: store, protection: protection, compact: width < 460) {
                    Task { await store.openProtectedClaude() }
                }
                TerminalProtectionCard(store: store, controller: protection, busy: store.busy != nil || store.statusRefreshInProgress)
            }
            .background(RoundedRectangle(cornerRadius: 13).fill(Color.card))
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.hairline, lineWidth: 1))
            if let b = store.banner ?? store.displayedCLIBackupNotice {
                HStack(spacing: 8) {
                    Label(store.banner == nil ? generated(b) : t("banner.lastOperation", arguments: ["message": generated(b)]),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.warn).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        if store.banner != nil { store.banner = nil }
                        else { store.cliBackupNotice = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(bannerDismissHover ? .txt : .sub)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6)
                                .fill(Color.stroke.opacity(bannerDismissHover ? 0.65 : 0)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t("protection.dismissAccessibility"))
                    .accessibilityLabel(t("protection.dismissAccessibility"))
                    .onHover { bannerDismissHover = $0 }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.warn.opacity(0.1)))
            }
            if let offer = store.desktopOnlyOffer {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.warn)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(t("desktopOnly.title"))
                                .font(.system(size: 10.5, weight: .medium)).foregroundColor(.txt)
                            Text(t("desktopOnly.detail", arguments: ["target": offer.target]))
                                .font(.system(size: 10)).foregroundColor(.sub)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 12) {
                        Spacer(minLength: 0)
                        Button(t("common.cancel")) { store.desktopOnlyOffer = nil }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.sub)
                        Button(t("desktopOnly.action")) {
                            Task { await store.confirmDesktopOnlySwitch() }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.claude)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.claude.opacity(0.1)))
                        .disabled(store.busy != nil || store.refreshing || store.statusRefreshInProgress)
                        .opacity(store.busy == nil && !store.refreshing && !store.statusRefreshInProgress ? 1 : 0.45)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.card.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.stroke.opacity(0.5), lineWidth: 1))
                .help(t("desktopOnly.help", arguments: [
                    "reason": generated(offer.reason), "source": offer.source, "target": offer.target
                ]))
            }
            // Capacity counts every grid cell, including the add entry: more than two rows (4 cells) scrolls.
            if store.profiles.count + 1 > 2 * cols.count {
                ScrollView {
                    accountGrid.padding(.bottom, 28)
                }
                .frame(height: 2 * ProfileCard.height + 10 + 28)
                .mask(
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 28)
                    }
                )
            } else {
                accountGrid
            }
            HStack(spacing: 7) {
                FooterButton(icon: "folder", help: t("footer.showDirectory")) {
                    if !store.isDemo { NSWorkspace.shared.activateFileViewerSelecting([parkDir]) }
                }
                if store.sessionMigrationEnabled {
                    FooterButton(icon: "doc.on.doc", help: t("footer.import")) { CopyWindow.show(store) }
                }
                Rectangle().fill(Color.hairline).frame(width: 1, height: 16)
                if let b = store.busy {
                    ProgressView().controlSize(.small)
                    Text(generated(b)).font(.system(size: 11, weight: .medium)).foregroundColor(.claude)
                        .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(-1)
                } else if updatePresentation.isChecking {
                    ProgressView().controlSize(.small)
                    Text(t("settings.checkingForUpdates")).font(.system(size: 11, weight: .medium)).foregroundColor(.sub)
                        .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(-1)
                } else if let notice = store.applicationUpdateNotice {
                    let failed = updater.phase == .failed
                    let current = updater.phase == .current
                    Label(failed ? t("settings.updateFailedShort") : notice,
                          systemImage: failed ? "exclamationmark.triangle.fill" : current ? "checkmark.circle.fill" : "info.circle")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(-1)
                        .foregroundColor(failed ? .warn : current ? .good : .sub)
                        .help(notice)
                        .accessibilityHint(notice)
                } else if store.refreshing || store.statusRefreshInProgress {
                    ProgressView().controlSize(.small)
                    Text(t("common.refreshing")).font(.system(size: 11, weight: .medium)).foregroundColor(.sub)
                        .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(-1)
                } else {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let summary = refreshSummary(now: context.date)
                        Label(summary.text, systemImage: "clock")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .foregroundColor(summary.color)
                            .help(summary.help + "\n" + t("refresh.officialCLIHelp")
                                + (protection.desktopScope == .api ? "\n" + t("api.subscriptionUsageHelp") : ""))
                            .accessibilityHint(summary.help)
                    }
                }
                Spacer(minLength: 4)
                FooterButton(
                    icon: "arrow.clockwise",
                    help: t("footer.refresh"),
                    accessibilityLabel: t("footer.refreshAccessibility")
                ) {
                    Task { await store.refreshAllStatuses() }
                }
                .disabled(refreshLocked)
                .opacity(refreshLocked ? 0.4 : 1)
                AppSettingsMenu(store: store)
                Rectangle().fill(Color.hairline).frame(width: 1, height: 16)
                Button { NSApp.terminate(nil) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "power").font(.system(size: 11, weight: .medium))
                        Text(t("footer.quit")).font(.system(size: 11, weight: .medium))
                    }
                    .fixedSize()
                    .foregroundColor(quitHover && !quitLocked ? .bad : .panelSecondary)
                    .padding(.horizontal, 8).frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7)
                        .fill(quitHover && !quitLocked ? Color.bad.opacity(0.12) : .clear))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help(t("footer.quitHelp"))
                .disabled(quitLocked)
                .opacity(quitLocked ? 0.4 : 1)
                .onHover { quitHover = $0 }
                .animation(.easeOut(duration: 0.12), value: quitHover)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.card.opacity(0.72)))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.hairline, lineWidth: 1))
            .onAppear {
                dismissUpdateNoticeAfterDelay()
                store.presentLegacySymlinksNoticeIfNeeded()
            }
            .onChange(of: store.applicationUpdateNotice) { _ in dismissUpdateNoticeAfterDelay() }
        }
        .padding(12)
        .frame(width: width)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $store.showCLISharingSheet) {
            CLISharingSheet(store: store)
                .environment(\.appLanguage, language)
        }
        .sheet(isPresented: $store.showYearLoginSheet) {
            CLIYearLoginSheet(store: store)
                .environment(\.appLanguage, language)
        }
    }
}

@MainActor
struct DemoPanel: View {
    let store: Store
    let initialViewportHeight: CGFloat
    let maxContentHeight: CGFloat
    let onContentHeightChange: (CGFloat) -> Void

    var body: some View {
        PanelViewport(store: store,
                      initialViewportHeight: initialViewportHeight,
                      maxContentHeight: maxContentHeight,
                      onContentHeightChange: onContentHeightChange)
    }
}
