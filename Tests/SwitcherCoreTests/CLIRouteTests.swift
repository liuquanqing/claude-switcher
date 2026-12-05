import XCTest
@testable import SwitcherCore

final class CLIRouteTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/fixture", isDirectory: true)
    private let a = CLIIdentity(accountID: "11111111-1111-1111-1111-111111111111", organizationID: "org-a", email: "a@example.test")
    private let b = CLIIdentity(accountID: "22222222-2222-2222-2222-222222222222", organizationID: "org-b", email: "b@example.test")
    private var keyedA: URL { try! CLIBinding.directory(for: .isolated, identity: a, home: home) }
    private var defaultDir: URL { home.appendingPathComponent(".claude", isDirectory: true) }

    private func resolve(binding: CLIBinding? = nil, keyedExists: Bool = false, legacyExists: Bool = false,
                         isolated: CLIIdentity? = nil, defaultMeta: CLIIdentity? = nil) -> CLIRoute.Resolution {
        CLIRoute.resolve(identity: a, binding: binding, home: home, keyedIsolated: keyedA, keyedExists: keyedExists,
                         legacyIsolated: home.appendingPathComponent(".claude-switcher-cli/A", isDirectory: true),
                         legacyExists: legacyExists, isolatedMetadata: isolated, defaultMetadata: defaultMeta)
    }

    func testBindingWins() {
        let isolatedBinding = CLIBinding(identity: a, choice: .isolated, directory: keyedA)
        XCTAssertEqual(resolve(binding: isolatedBinding, defaultMeta: a), .init(choice: .isolated, directory: keyedA))
        let defaultBinding = CLIBinding(identity: a, choice: .defaultLogin, directory: defaultDir)
        XCTAssertEqual(resolve(binding: defaultBinding, keyedExists: true, isolated: a), .init(choice: .defaultLogin, directory: defaultDir))
    }

    func testForeignBindingIsIgnored() {
        let foreign = CLIBinding(identity: b, choice: .defaultLogin, directory: defaultDir)
        XCTAssertEqual(resolve(binding: foreign).choice, .isolated)
    }

    func testIsolatedHoldingAccountBeatsDefault() {
        XCTAssertEqual(resolve(keyedExists: true, isolated: a, defaultMeta: a), .init(choice: .isolated, directory: keyedA))
    }

    func testDefaultHoldingAccountBeatsEmptyIsolatedDirectory() {
        XCTAssertEqual(resolve(keyedExists: true, isolated: nil, defaultMeta: a), .init(choice: .defaultLogin, directory: defaultDir))
    }

    func testAnotherAccountInDefaultNeverRoutesThere() {
        XCTAssertEqual(resolve(defaultMeta: b), .init(choice: .isolated, directory: keyedA))
    }

    func testLegacyDirectoryIsReusedWhenKeyedMissing() {
        let route = resolve(legacyExists: true, isolated: a)
        XCTAssertEqual(route.directory.lastPathComponent, "A")
        XCTAssertEqual(route.choice, .isolated)
    }

    func testRouteFileContentsHaveNoTrailingSlash() {
        XCTAssertEqual(CLIRoute.Resolution(choice: .defaultLogin, directory: defaultDir).fileContents, "/Users/fixture/.claude")
    }
}
