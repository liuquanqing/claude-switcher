import XCTest
@testable import SwitcherCore

final class TerminalSignInFollowUpTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func signedIn(_ account: String = "acct-a", offered: Set<String> = []) -> TerminalSignInFollowUp {
        var flow = TerminalSignInFollowUp(offered: offered)
        flow.observeDesktop(account: nil, signedIn: false, now: now)
        flow.observeDesktop(account: account, signedIn: true, now: now)
        flow.didVerifyDesktop(account: account, revision: "r1")
        return flow
    }

    func testNewDesktopSignInStartsOnceTheTerminalIsKnownToBeSignedOut() {
        var flow = signedIn("ACCT-A")
        XCTAssertEqual(flow.next(account: nil, revision: "r1", terminal: .unknown, now: now), .wait)
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .unknown, now: now), .wait)
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .start)
        flow.didAttempt(account: "acct-a", opened: true)
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .none)
    }

    func testStateFoundAtLaunchAndTokenRefreshAreNotSignIns() {
        var flow = TerminalSignInFollowUp()
        flow.observeDesktop(account: "acct-a", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
        flow.observeDesktop(account: "ACCT-A", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
    }

    func testAnUnreadableConfigurationIsNeitherASignOutNorASignIn() {
        var flow = TerminalSignInFollowUp()
        flow.observeDesktop(account: "acct-a", signedIn: true, now: now)
        flow.observeDesktop(account: nil, signedIn: nil, now: now)
        flow.observeDesktop(account: "acct-a", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
        var waiting = signedIn()
        waiting.observeDesktop(account: nil, signedIn: nil, now: now)
        XCTAssertEqual(waiting.pending, "acct-a")
    }

    func testSwitchingToAnotherSignedInAccountFollowsThatAccountOnly() {
        var flow = signedIn("acct-a")
        flow.observeDesktop(account: "acct-b", signedIn: true, now: now)
        XCTAssertEqual(flow.pending, "acct-b")
        flow.didAttempt(account: "acct-a", opened: false)
        XCTAssertEqual(flow.pending, "acct-b", "a late result for the old account keeps the new request")
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .wait)
        flow.didVerifyDesktop(account: "acct-b", revision: "r1")
        XCTAssertEqual(flow.next(account: "acct-b", revision: "r1", terminal: .signedOut, now: now), .start)
        flow.observeDesktop(account: nil, signedIn: false, now: now)
        XCTAssertNil(flow.pending)
    }

    func testASavedIdentityCountsOnlyAfterTheDesktopConfirmsItAgain() {
        // Same account ID, possibly another organization: leaving and returning must not skip the check.
        var flow = TerminalSignInFollowUp()
        flow.observeDesktop(account: "acct-a", signedIn: false, now: now)
        flow.observeDesktop(account: "acct-a", signedIn: true, now: now)
        XCTAssertTrue(flow.awaitsDesktopIdentity)
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .wait)
        flow.observeDesktop(account: "acct-b", signedIn: true, switched: true, now: now)
        flow.didVerifyDesktop(account: "acct-b", revision: "r1")
        XCTAssertEqual(flow.next(account: "acct-b", revision: "r1", terminal: .signedOut, now: now), .start)
        flow.observeDesktop(account: "acct-a", signedIn: true, switched: true, now: now)
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .wait)
        flow.didVerifyDesktop(account: "acct-b", revision: "r1")
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .wait)
        flow.didVerifyDesktop(account: "ACCT-A", revision: "r1")
        XCTAssertFalse(flow.awaitsDesktopIdentity)
        XCTAssertTrue(flow.isVerified(account: "ACCT-A", revision: "r1"))
        XCTAssertFalse(flow.isVerified(account: "acct-a", revision: "r2"))
        XCTAssertFalse(flow.isVerified(account: "acct-a", revision: nil))
        XCTAssertFalse(flow.isVerified(account: "acct-b", revision: "r1"))
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r2", terminal: .signedOut, now: now), .wait,
                       "another desktop login under the same account ID needs its own check")
        XCTAssertTrue(flow.awaitsDesktopIdentity)
        flow.didVerifyDesktop(account: "acct-a", revision: "r1")
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now), .start)
    }

    func testASwitchByThisAppIsAnEventEvenWithoutAReadableBaseline() {
        var flow = TerminalSignInFollowUp()
        flow.observeDesktop(account: nil, signedIn: nil, now: now)
        flow.observeDesktop(account: "acct-b", signedIn: true, switched: true, now: now)
        XCTAssertEqual(flow.pending, "acct-b")
        flow.didAttempt(account: "acct-b", opened: false)
        flow.observeDesktop(account: "acct-b", signedIn: true, switched: true, now: now)
        XCTAssertNil(flow.pending)
        flow.observeDesktop(account: "acct-a", signedIn: true, switched: true, now: now)
        flow.observeDesktop(account: "acct-b", signedIn: true, switched: true, now: now)
        XCTAssertEqual(flow.pending, "acct-b", "a quick round trip is still seen")
    }

    func testAnIgnoredPageIsNotReopenedUntilTheTerminalHasSignedInOnce() {
        var flow = signedIn()
        flow.didAttempt(account: "ACCT-A", opened: true)
        flow.observeDesktop(account: "acct-b", signedIn: true, now: now)
        flow.observeDesktop(account: "acct-a", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
        var relaunched = signedIn("acct-a", offered: flow.offered)
        XCTAssertNil(relaunched.pending)
        relaunched.didVerifyTerminal(account: "Acct-A")
        relaunched.observeDesktop(account: "acct-b", signedIn: true, now: now)
        relaunched.observeDesktop(account: "acct-a", signedIn: true, now: now)
        XCTAssertEqual(relaunched.pending, "acct-a")
    }

    func testAPageThatNeverOpenedDoesNotUseUpTheOffer() {
        var flow = signedIn()
        flow.didAttempt(account: "acct-a", opened: false)
        XCTAssertNil(flow.pending)
        XCTAssertTrue(flow.offered.isEmpty)
    }

    func testSignedInOrForeignTerminalIsLeftAlone() {
        for terminal in [TerminalSignInFollowUp.Terminal.signedIn, .notOurs] {
            var flow = signedIn()
            XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: terminal, now: now), .none)
            XCTAssertNil(flow.pending)
        }
    }

    func testAnUnmetRequestLapses() {
        var flow = signedIn()
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now.addingTimeInterval(900)), .start)
        XCTAssertEqual(flow.next(account: "acct-a", revision: "r1", terminal: .signedOut, now: now.addingTimeInterval(901)), .none)
        XCTAssertNil(flow.pending)
    }

    func testLeftoverAccountTextIsNotAnotherAccountOnceSignedOut() {
        let mine = CLIIdentity(accountID: "acct-a", organizationID: "org-a", email: "a@example.invalid")
        let other = CLIIdentity(accountID: "acct-b", organizationID: "org-b", email: "b@example.invalid")
        func assess(_ binding: CLIBinding?, _ saved: CLIIdentity?, signedOut: Bool, defaults: CLIIdentity? = nil) -> CLILocalRecord {
            CLILocalRecordPolicy.assess(binding: binding, bindingMetadata: saved, defaultMetadata: defaults,
                                        isolatedMetadata: saved, expected: mine, isolatedSignedOut: signedOut)
        }
        let isolated = CLIBinding(identity: mine, choice: .isolated, directory: URL(fileURLWithPath: "/tmp/fixture"))
        for binding in [isolated, nil] {
            XCTAssertEqual(assess(binding, other, signedOut: false), .differentAccount)
            XCTAssertEqual(assess(binding, other, signedOut: true), .notPrepared)
            XCTAssertEqual(assess(binding, mine, signedOut: true), .sameAccount(.isolated))
        }
        let standard = CLIBinding(identity: mine, choice: .defaultLogin, directory: URL(fileURLWithPath: "/tmp/fixture"))
        XCTAssertEqual(assess(standard, other, signedOut: true), .differentAccount)
        XCTAssertEqual(assess(nil, other, signedOut: true, defaults: other), .differentAccount)
    }
}
