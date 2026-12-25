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

    func continueWithTerminalSignIn() async {
        guard terminalSignIn.pending != nil, !terminalSignInContinuing, followsInPanel,
              protection.desktopScope == .subscription, !terminalSelectionBusy, !automaticRefreshInProgress else { return }
        terminalSignInContinuing = true
        defer { terminalSignInContinuing = false }
        if cliStatus == .unverified { await refreshCLI() }
        // Identity comes from the verified desktop profile, never from the CLI's own metadata.
        let identity = active?.snapshot?.identity
        let confirmed = identity.map { $0.isComplete && (isDemo || desktopMatchesCLI($0)) } ?? false
        guard terminalSignIn.next(account: confirmed ? identity?.accountID : nil, terminal: terminalSignInState) == .start,
              !terminalSelectionBusy, let identity, let account = identity.accountID else { return }
        let expected = CLIConnectionContext(profile: current, identity: identity)
        // A blocked route means leftover account text; the account's own directory is the safe target.
        await cliConnection.continueDesktopSignIn(isDemo ? .isolated : currentCLIRoute()?.choice ?? .isolated, for: expected)
        switch cliConnection.phase {
        case .waitingForLogin where cliConnection.signInIsAutomatic:
            updateTerminalSignIn { $0.didAttempt(account: account, opened: true) }
        case .failed, .mismatched:
            updateTerminalSignIn { $0.didAttempt(account: account, opened: false) }
        default: break // Unknown for now: the request stays until it lapses.
        }
    }
}
