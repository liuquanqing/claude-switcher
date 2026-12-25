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

    func continueWithTerminalSignIn(open: (() async -> Void)? = nil) async {
        if cliConnection.phase != .waitingForLogin, terminalSignInIsAutomatic { terminalSignInIsAutomatic = false }
        guard terminalSignIn.pending != nil, !terminalSignInContinuing, followsInPanel,
              protection.desktopScope == .subscription, !terminalSelectionBusy, !automaticRefreshInProgress else { return }
        terminalSignInContinuing = true
        defer { terminalSignInContinuing = false }
        if cliStatus == .unverified { await refreshCLI() }
        // Identity comes from the verified desktop profile, never from the CLI's own metadata.
        guard let account = active?.snapshot?.identity.accountID else {
            _ = terminalSignIn.next(account: nil, terminal: .unknown)
            return
        }
        guard terminalSignIn.next(account: account, terminal: terminalSignInState) == .start,
              !terminalSelectionBusy else { return }
        if let open { await open() } else { await openTerminalFromHeader(allowSignIn: true) }
        let opened = cliConnection.phase == .waitingForLogin
        updateTerminalSignIn { $0.didAttempt(account: account, opened: opened) }
        terminalSignInIsAutomatic = opened
    }
}
