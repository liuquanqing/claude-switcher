import XCTest
@testable import SwitcherCore

final class TerminalSignInFollowUpTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func signedIn(_ account: String = "acct-a", offered: Set<String> = []) -> TerminalSignInFollowUp {
        var flow = TerminalSignInFollowUp(offered: offered)
        flow.observeDesktop(previous: (nil, false), account: account, signedIn: true, now: now)
        return flow
    }

    func testNewDesktopSignInStartsOnceTheTerminalIsKnownToBeSignedOut() {
        var flow = signedIn("ACCT-A")
        XCTAssertEqual(flow.next(account: nil, terminal: .unknown, now: now), .wait)
        XCTAssertEqual(flow.next(account: "acct-a", terminal: .unknown, now: now), .wait)
        XCTAssertEqual(flow.next(account: "acct-a", terminal: .signedOut, now: now), .start)
        flow.didAttempt(account: "acct-a", opened: true)
        XCTAssertEqual(flow.next(account: "acct-a", terminal: .signedOut, now: now), .none)
    }

    func testStateFoundAtLaunchAndTokenRefreshAreNotSignIns() {
        var flow = TerminalSignInFollowUp()
        flow.observeDesktop(previous: nil, account: "acct-a", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
        flow.observeDesktop(previous: ("acct-a", true), account: "ACCT-A", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
    }

    func testSwitchingToAnotherSignedInAccountFollowsThatAccountOnly() {
        var flow = signedIn("acct-a")
        flow.observeDesktop(previous: ("acct-a", true), account: "acct-b", signedIn: true, now: now)
        XCTAssertEqual(flow.pending, "acct-b")
        XCTAssertEqual(flow.next(account: "acct-a", terminal: .signedOut, now: now), .wait)
        XCTAssertEqual(flow.next(account: "acct-b", terminal: .signedOut, now: now), .start)
        flow.observeDesktop(previous: ("acct-b", true), account: nil, signedIn: false, now: now)
        XCTAssertNil(flow.pending)
    }

    func testAnIgnoredPageIsNotReopenedUntilTheTerminalHasSignedInOnce() {
        var flow = signedIn()
        flow.didAttempt(account: "ACCT-A", opened: true)
        flow.observeDesktop(previous: ("acct-b", true), account: "acct-a", signedIn: true, now: now)
        XCTAssertNil(flow.pending)
        var relaunched = signedIn("acct-a", offered: flow.offered)
        XCTAssertNil(relaunched.pending)
        relaunched.didVerifyTerminal(account: "Acct-A")
        relaunched.observeDesktop(previous: ("acct-b", true), account: "acct-a", signedIn: true, now: now)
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
            XCTAssertEqual(flow.next(account: "acct-a", terminal: terminal, now: now), .none)
            XCTAssertNil(flow.pending)
        }
    }

    func testAnUnmetRequestLapses() {
        var flow = signedIn()
        XCTAssertEqual(flow.next(account: "acct-a", terminal: .signedOut, now: now.addingTimeInterval(900)), .start)
        XCTAssertEqual(flow.next(account: "acct-a", terminal: .signedOut, now: now.addingTimeInterval(901)), .none)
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
