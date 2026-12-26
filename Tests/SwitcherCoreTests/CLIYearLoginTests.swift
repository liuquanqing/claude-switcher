import Security
import XCTest
@testable import SwitcherCore

/// Fictional tokens, a scripted `claude`, and a temporary keychain file only.
final class CLIYearLoginTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private let organization = "22222222-2222-4222-8222-222222222222"
    private var identity: CLIIdentity { .init(accountID: "11111111-1111-4111-8111-111111111111", organizationID: organization, email: nil) }
    private let token = "sk-ant-oat01-" + String(repeating: "Fixture_-0", count: 9)

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("year test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try fm.removeItem(at: home) }

    private func page(_ changes: [String: String?] = [:], base: String = "https://claude.com/cai/oauth/authorize") -> String {
        var values: [String: String?] = ["scope": "user:inference", "redirect_uri": "http://localhost:5555/callback", "orgUUID": organization]
        values.merge(changes) { $1 }
        var parts = URLComponents(string: base)!
        parts.queryItems = values.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
        return parts.string!
    }

    func testOnlyAPageLockedToThisOrganizationMayOpen() throws {
        XCTAssertNoThrow(try CLIYearSignIn.authorizationPage(page() + "\n", organization: organization.uppercased()))
        let refused = [page(["orgUUID": nil]), page(["orgUUID": "99999999-9999-4999-8999-999999999999"]),
                       page() + "&orgUUID=" + organization, page(["scope": "user:inference user:profile"]),
                       page(["redirect_uri": "https://example.test/callback"]), page(base: "http://claude.com/cai/oauth/authorize"),
                       page(base: "https://claude.com.example.test/oauth/authorize"), page(base: "https://claude.com/other"),
                       page() + "\n" + page(), "", "not a page"]
        for text in refused {
            XCTAssertThrowsError(try CLIYearSignIn.authorizationPage(text, organization: organization), text)
        }
    }

    func testOnlyOneCompleteTokenIsAccepted() {
        func read(_ text: String) -> String? { CLIYearSignIn.token(in: Data(text.utf8)) }
        XCTAssertEqual(read("\u{1B}[38;5;220m\(token)\u{1B}[39m\r\r\n Store this"), token)
        XCTAssertEqual(read("\(token)\r\n again \(token)\r\n"), token)
        XCTAssertNil(read(token)) // The rest may still be on its way.
        XCTAssertNil(read(String(token.prefix(30)) + "\r\n"))
        XCTAssertNil(read("\(token)\r\n\(token)x\r\n"))
        XCTAssertNil(read("export CLAUDE_CODE_OAUTH_TOKEN=<token>\r\n"))
    }

    private actor Opened { var urls: [URL] = []; func add(_ url: URL) { urls.append(url) } }

    private func signIn(_ body: String, timeout: TimeInterval = 20, opens: Bool = true) async throws -> (String, [URL]) {
        let script = home.appendingPathComponent("claude")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$$\" > '\(home.path)/pid'\n\(body)\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let opened = Opened(), marker = home.appendingPathComponent("opened")
        do {
            let result = try await CLIYearSignIn.run(executable: script, environment: ["PATH": "/usr/bin:/bin", "HOME": home.path],
                                                     identity: identity, timeout: timeout) { url in
                await opened.add(url)
                try? Data().write(to: marker)
                return opens
            }
            return (result, await opened.urls)
        } catch {
            let count = await opened.urls.count
            if count > 0 { try Data().write(to: home.appendingPathComponent("page-was-shown")) }
            throw error
        }
    }
    private var pageWasShown: Bool { fm.fileExists(atPath: home.appendingPathComponent("page-was-shown").path) }
    private func assertStopped(file: StaticString = #filePath, line: UInt = #line) async throws {
        let pid = try XCTUnwrap(Int32(String(contentsOf: home.appendingPathComponent("pid"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)), file: file, line: line)
        for _ in 0..<40 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "helper still running", file: file, line: line)
    }

    func testSignInOpensTheLockedPageThenReturnsTheToken() async throws {
        let body = """
        [ -t 0 ] && [ -t 1 ] || exit 9
        printf '%s\\n' "$@" > "$HOME/args"
        printf '%s' "$CLAUDE_CONFIG_DIR" > "$HOME/config"
        "$BROWSER" '\(page())'
        while [ ! -e "$HOME/opened" ]; do sleep 0.05; done
        printf 'Your OAuth token (valid for 1 year):\\n\\n\\033[38;5;220m\(token)\\033[39m\\n\\n Store this token\\n'
        exec sleep 30
        """
        let (value, urls) = try await signIn(body)
        XCTAssertEqual(value, token)
        XCTAssertEqual(urls.count, 1)
        XCTAssertTrue(urls[0].absoluteString.contains("orgUUID=" + organization))
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent("args"), encoding: .utf8),
                       "--setting-sources\n\n--settings\n{\"forceLoginOrgUUID\":\"\(organization)\"}\nsetup-token\n")
        let config = try String(contentsOf: home.appendingPathComponent("config"), encoding: .utf8)
        XCTAssertTrue(config.contains("switcher-year-"))
        XCTAssertFalse(fm.fileExists(atPath: URL(fileURLWithPath: config).deletingLastPathComponent().path))
        try await assertStopped()
    }

    func testSignInRefusesAnUnlockedPageAndATokenWithoutOne() async throws {
        for body in ["\"$BROWSER\" '\(page(["orgUUID": nil]))'\nexec sleep 30", "printf '\(token)\\n'\nexec sleep 30"] {
            do { _ = try await signIn(body); XCTFail("accepted") } catch { XCTAssertEqual(error.localizedDescription, CLIYearSignIn.wrongPage.localizedDescription) }
            XCTAssertFalse(pageWasShown)
            try await assertStopped()
        }
    }

    func testSignInEndsWhenTheHelperExitsTimesOutOrIsCancelled() async throws {
        do { _ = try await signIn("exit 0"); XCTFail("accepted") } catch { XCTAssertEqual(error.localizedDescription, CLIYearSignIn.failed.localizedDescription) }
        do { _ = try await signIn("exec sleep 30", timeout: 0.6); XCTFail("accepted") } catch { XCTAssertEqual(error.localizedDescription, CLIYearSignIn.timedOut.localizedDescription) }
        try await assertStopped()
        try fm.removeItem(at: home.appendingPathComponent("pid"))
        let task = Task { try await self.signIn("exec sleep 30") }
        for _ in 0..<100 where !fm.fileExists(atPath: home.appendingPathComponent("pid").path) { try await Task.sleep(nanoseconds: 50_000_000) }
        task.cancel()
        do { _ = try await task.value; XCTFail("accepted") } catch { XCTAssertTrue(error is CancellationError) }
        try await assertStopped()
    }

    func testKeychainKeepsOneTokenPerAccountAndOrganization() throws {
        var file: SecKeychain?
        let password = "fixture"
        XCTAssertEqual(SecKeychainCreate(home.appendingPathComponent("year.keychain").path, UInt32(password.utf8.count), password, false, nil, &file), errSecSuccess)
        let keychain = try XCTUnwrap(file)
        defer { SecKeychainDelete(keychain) }
        let store = CLIYearLogin.Store.keychain(search: keychain)
        let other = CLIIdentity(accountID: identity.accountID, organizationID: "33333333-3333-4333-8333-333333333333", email: nil)
        XCTAssertNil(try store.info(identity)); XCTAssertNil(try store.token(identity))
        let now = Date()
        try store.save(identity, token, .init(createdAt: now.addingTimeInterval(-366 * 86400)))
        XCTAssertEqual(try store.info(identity)?.isUsable(), false)
        XCTAssertNil(try store.token(identity), "expired")
        try store.save(identity, token + "2", .init(createdAt: now))
        XCTAssertEqual(try store.token(identity), token + "2")
        XCTAssertEqual(try store.info(identity)?.expiresAt.timeIntervalSince(now) ?? 0, 365 * 86400, accuracy: 1)
        XCTAssertNil(try store.token(other)); XCTAssertNil(try store.info(other))
        XCTAssertThrowsError(try store.save(identity, "not a token", .init(createdAt: now)))
        XCTAssertEqual(try store.token(identity), token + "2")
        XCTAssertEqual(SecKeychainSetUserInteractionAllowed(false), errSecSuccess)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        XCTAssertEqual(SecKeychainLock(keychain), errSecSuccess)
        XCTAssertThrowsError(try store.token(identity), "a locked keychain is not a missing login")
        XCTAssertEqual(try store.info(identity)?.isUsable(), true)
        XCTAssertThrowsError(try store.requireUnlocked())
        XCTAssertNil(try store.info(other), "an account without a one-year login must not need the keychain unlocked")
        XCTAssertNil(try store.token(other), "an account without a one-year login must not need the keychain unlocked")
        XCTAssertEqual(SecKeychainUnlock(keychain, UInt32(password.utf8.count), password, true), errSecSuccess)
        XCTAssertNoThrow(try store.requireUnlocked())
        try store.remove(identity)
        XCTAssertThrowsError(try store.remove(identity), "nothing was removed")
        XCTAssertNil(try store.info(identity))
    }

    func testKeychainNeverReachesPastItsOwnFile() throws {
        func make(_ name: String) throws -> SecKeychain {
            var file: SecKeychain?
            XCTAssertEqual(SecKeychainCreate(home.appendingPathComponent(name).path, 1, "x", false, nil, &file), errSecSuccess)
            return try XCTUnwrap(file)
        }
        let first = try make("first.keychain"), second = try make("second.keychain")
        defer { SecKeychainDelete(first); SecKeychainDelete(second) }
        let one = CLIYearLogin.Store.keychain(search: first), two = CLIYearLogin.Store.keychain(search: second)
        try one.save(identity, token + "1", .init(createdAt: Date()))
        XCTAssertNil(try two.info(identity)); XCTAssertNil(try two.token(identity))
        try two.save(identity, token + "2", .init(createdAt: Date()))
        XCTAssertEqual(try one.token(identity), token + "1")
        XCTAssertEqual(SecKeychainLock(second), errSecSuccess)
        XCTAssertEqual(try one.token(identity), token + "1", "another keychain's lock does not matter")
        try one.remove(identity)
        XCTAssertNil(try one.info(identity)); XCTAssertNotNil(try two.info(identity))
    }
}
