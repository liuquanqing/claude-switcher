import Foundation
import SwitcherCore

/// Desktop and terminal keep separate official logins. After a new desktop sign-in this opens the
/// terminal's own authorization page, so the user only has to approve it.
@MainActor extension Store {
    static let terminalSignInOfferedKey = "terminalSignInOffered"

    func updateTerminalSignIn(_ change: (inout TerminalSignInFollowUp) -> Void) {
        let before = terminalSignIn.offered
        change(&terminalSignIn)
        guard !isDemo, terminalSignIn.offered != before else { return }
        UserDefaults.standard.set(terminalSignIn.offered.sorted(), forKey: Self.terminalSignInOfferedKey)
    }

    var terminalSignInState: TerminalSignInFollowUp.Terminal {
        if cliConnection.phase == .mismatched || cliConnection.phase == .waitingForLogin { return .notOurs }
        switch cliStatus {
        case .needsLogin: return cliStatusCheckedAt == nil ? .unknown : .signedOut
        case .matched, .reported: return .signedIn
        case .different, .otherAuthentication, .unsupportedStorage: return .notOurs
        case .refreshNeeded, .unverified: return .unknown
        }
    }

    /// Runs in the switch itself, so a refresh already in flight or a quick switch back cannot hide it.
    func observeSwitchedDesktop() {
        guard !isDemo, protection.desktopScope == .subscription else { return }
        let seen = LocalAccountObservation.read(desktop: liveDir.appendingPathComponent("config.json"), cli: claudeJSON,
                                                profile: current, scope: protection.desktopScope)
        updateTerminalSignIn { $0.observeDesktop(account: seen.desktopAccountID, signedIn: seen.desktopSignedIn, switched: true) }
    }

    var desktopLoginRevision: String? {
        isDemo ? "demo" : try? DesktopUsageContext.read(profile: current, directory: liveDir).loginRevision
    }

    /// Last check before a window opens by itself: network and status checks ran since the decision.
    /// Failing here leaves the request waiting for the desktop's new login to be confirmed.
    /// The launcher repeats this check with the returned pin, however late Terminal runs it.
    @discardableResult func requireCurrentDesktopLogin(for binding: CLIBinding) throws -> CLITerminalLaunch.DesktopLoginPin {
        guard let revision = desktopLoginRevision,
              terminalSignIn.isVerified(account: binding.identity.accountID, revision: revision) else {
            throw CLITerminalFailure.statusUnconfirmed
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let pin = try CLITerminalLaunch.DesktopLoginPin(support: support, revision: revision,
            settingsFiles: isDemo ? [] : CLITerminalLaunch.DesktopLoginPin.settingsFiles(for: binding, home: home))
        // The pin has checked the files; this also covers the app's own environment.
        guard isDemo || cliConfiguration().allowsSubscriptionMutation else { throw CLITerminalFailure.statusUnconfirmed }
        return pin
    }

    /// Terminal accepting the launcher is not yet an authorization page. The one automatic offer is
    /// used up only when the official sign-in has really started.
    @discardableResult private func recordStartedSignIn() -> Bool {
        guard let account = cliConnection.startedAutomaticSignIn else { return false }
        updateTerminalSignIn { $0.didAttempt(account: account, opened: true) }
        return true
    }

    func continueWithTerminalSignIn() async {
        recordStartedSignIn()
        // Two official pages at once would only confuse. The request waits until this one is settled.
        guard terminalSignIn.pending != nil, !terminalSignInContinuing, yearAuthorization == nil, followsInPanel,
              protection.desktopScope == .subscription, !terminalSelectionBusy, !automaticRefreshInProgress else { return }
        terminalSignInContinuing = true
        defer { terminalSignInContinuing = false }
        if cliStatus == .unverified { await refreshCLI() }
        // Identity comes from the verified desktop profile, never from the CLI's own metadata.
        let identity = active?.snapshot?.identity
        let confirmed = identity.map { $0.isComplete && (isDemo || desktopMatchesCLI($0)) } ?? false
        guard terminalSignIn.next(account: confirmed ? identity?.accountID : nil,
                                  revision: desktopLoginRevision, terminal: terminalSignInState) == .start,
              !terminalSelectionBusy, let identity, let account = identity.accountID,
              // Sign in exactly where the status was read: the routed directory, or the account's own
              // directory when only leftover account text blocks its route.
              let choice = isDemo ? .isolated : currentCLIRoute()?.choice ?? conflictingBinding()?.choice else { return }
        await cliConnection.continueDesktopSignIn(choice, for: CLIConnectionContext(profile: current, identity: identity))
        switch cliConnection.phase {
        case .waitingForLogin where cliConnection.signInIsAutomatic:
            updateTerminalSignIn { $0.didAttempt(account: account, opened: false) }
            // Terminal may still be starting; later refreshes also look for a slow start.
            for _ in 0..<40 {
                guard !recordStartedSignIn(), cliConnection.phase == .waitingForLogin,
                      cliConnection.signInIsAutomatic else { return }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        case .failed, .mismatched:
            updateTerminalSignIn { $0.didAttempt(account: account, opened: false) }
        default: break // Unknown for now: the request stays until it lapses.
        }
    }
}
