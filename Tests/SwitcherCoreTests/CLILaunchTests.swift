import Darwin
import XCTest
@testable import SwitcherCore

var launchFixtureScript: String {
    let driver = Bundle(for: CLILaunchTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CLILaunchFixture")
    return CLIRouteShim.scriptSource(executable: driver)
}

final class CLILaunchTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var support: URL { CLILaunchRoute.support(home) }
    private var route: URL { support.appendingPathComponent("ClaudeSwitcher/current-cli-dir") }
    private var profile: URL { support.appendingPathComponent("Claude-Profiles/.current") }
    private var config: URL { support.appendingPathComponent("Claude/config.json") }
    private var mode: URL { support.appendingPathComponent("Claude/claude_desktop_config.json") }
    private var shim: URL { CLIRouteShim.shimURL(home: home) }
    private var real: URL { home.appendingPathComponent(".local/bin/claude") }
    private var a: CLIBinding!
    private var b: CLIBinding!

    private func binding(_ name: String, _ choice: CLIBindingChoice) throws -> CLIBinding {
        let identity = CLIIdentity(accountID: name, organizationID: "org-" + name, email: "private@example.test")
        let dir = try CLIBinding.directory(for: choice, identity: identity, home: home)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if choice == .isolated { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.deletingLastPathComponent().path) }
        try report(for: .init(identity: identity, choice: choice, directory: dir))
        return .init(identity: identity, choice: choice, directory: dir)
    }

    private func report(for binding: CLIBinding, extra: [String: Any] = [:]) throws {
        var fields: [String: Any] = ["loggedIn": true, "authMethod": "claude.ai",
                                     "accountId": binding.identity.accountID!, "orgId": binding.identity.organizationID!,
                                     "configDirectory": binding.directory.path]
        fields.merge(extra, uniquingKeysWith: { _, value in value })
        try CLIJSON.encode(fields).write(to: binding.directory.appendingPathComponent("status"))
    }

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("launch test-" + UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        for file in [route, profile, config, real] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        a = try binding("A", .defaultLogin)
        b = try binding("B", .isolated)
        let script = #"""
        #!/bin/sh
        set -eu
        cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
        if [ -n "${PROXY_TRACE-}" ]; then
          printf '%s %s %s %s %s %s %s [%s][%s]\n' "$1" "${HTTP_PROXY-}" "${HTTPS_PROXY-}" "${http_proxy-}" "${https_proxy-}" "${NO_PROXY-}" "${no_proxy-}" "${ALL_PROXY-}" "${all_proxy-}" >> "$HOME/proxy-trace"
        fi
        if [ "$*" = 'auth status' ]; then
          echo "private status stderr" >&2
          if [ -n "${TRACE-}" ]; then
            printf '%s\n' "$PWD" "$cfg" "$@" >> "$HOME/trace"
            if read -r ignored; then exit 1; fi
          fi
          if [ -n "${DELAY-}" ]; then sleep "$DELAY"; fi
          if [ -n "${MUTATE-}" ]; then /bin/sh "$HOME/mutate"; fi
          if [ -n "${FINISH-}" ]; then touch "$HOME/finished"; fi
          if [ -n "${CLAUDE_CODE_OAUTH_TOKEN-}" ]; then cat "$cfg/status-year"; exit 0; fi
          cat "$cfg/status"
          exit "${RC-0}"
        fi
        if [ -n "${TRACE-}" ]; then
          printf '%s\n' "$PWD" "$cfg" "$@" >> "$HOME/trace"
          cat
          echo 'business stderr' >&2
          exit 42
        fi
        if [ "${1-}" = parent ]; then
          printf '%s\n' "$CLAUDE_SWITCHER_SELECTION" "$CLAUDE_SWITCHER_MANAGED" "${CLAUDE_CONFIG_DIR-}" > "$HOME/markers"
          cp "$HOME/next" "$HOME/Library/Application Support/ClaudeSwitcher/current-cli-dir"
          case "$2" in
            shell) /bin/sh -c 'claude child' ;;
            background) (claude child &) ;;
            hook|mcp) /usr/bin/env CLAUDECODE=1 claude child ;;
            hidden) /usr/bin/env -u CLAUDE_CODE_OAUTH_TOKEN claude child ;;
            explicit) CLAUDE_CONFIG_DIR="$HOME/elsewhere" claude child ;;
          esac
          exit 0
        fi
        printf '%s' "${CLAUDE_CODE_OAUTH_TOKEN-none}" > "$HOME/seen-token"
        printf '%s|%s|%s\n' "${CLAUDE_CONFIG_DIR-native}" "${CLAUDE_SWITCHER_MANAGED-unmanaged}" "$*"
        """#
        try Data(script.utf8).write(to: real)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.path)
        try CLIRouteShim.install(home: home, environment: [:], source: launchFixtureScript)
        try publish(a)
    }

    override func tearDownWithError() throws {
        if let home { try fm.removeItem(at: home) }
    }

    @discardableResult private func publish(_ binding: CLIBinding) throws -> String {
        let name = binding.identity.accountID!
        try Data(name.utf8).write(to: profile)
        try CLIJSON.encode(["lastKnownAccountUuid": name, "oauth:tokenCacheV2": "fiction-" + name]).write(to: config)
        let result = try CLILaunchRoute.contents(binding: binding, profile: name, home: home, version: { "19.9903.1" })
        try CLIPrivateFile.write(Data(result.utf8), to: route)
        return result
    }

    private struct Result {
        var code: Int32
        var out: String
        var err: String
        func denied(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(code, 78, err, file: file, line: line)
            XCTAssertEqual(out, "", file: file, line: line)
            XCTAssertTrue(err.hasPrefix("claude-route: "), err, file: file, line: line)
            XCTAssertFalse(err.contains("private"), file: file, line: line)
        }
        func launched(_ dir: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(code, 0, err, file: file, line: line)
            XCTAssertTrue(out.hasPrefix(dir + "|"), out, file: file, line: line)
            XCTAssertEqual(err, "", file: file, line: line)
        }
    }

    private func run(_ args: [String] = [], _ extra: [String: String] = [:], direct: URL? = nil,
                     cwd: URL? = nil, input: String? = nil) throws -> Result {
        let task = Process(), out = Pipe(), err = Pipe()
        task.executableURL = direct ?? shim
        task.currentDirectoryURL = cwd ?? home
        task.environment = ["HOME": home.path, "PATH": shim.deletingLastPathComponent().path + ":/usr/bin:/bin",
                            "FIXTURE_HOME": home.path].merging(extra, uniquingKeysWith: { _, new in new })
        task.arguments = args
        if let input {
            let file = home.appendingPathComponent("stdin")
            try Data(input.utf8).write(to: file)
            task.standardInput = try FileHandle(forReadingFrom: file)
        } else {
            task.standardInput = FileHandle.nullDevice
        }
        task.standardOutput = out
        task.standardError = err
        try task.run()
        task.waitUntilExit()
        return Result(code: task.terminationStatus,
                      out: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                      err: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func yearStatus(_ binding: CLIBinding, _ extra: [String: Any] = [:]) throws {
        var fields: [String: Any] = ["loggedIn": true, "authMethod": "oauth_token", "configDirectory": binding.directory.path]
        fields.merge(extra, uniquingKeysWith: { _, value in value })
        try CLIJSON.encode(fields).write(to: binding.directory.appendingPathComponent("status-year"))
    }
    private func year(_ binding: CLIBinding, organization: String? = nil, _ token: String) throws {
        let name = "year-\(binding.identity.accountID!)-\(organization ?? binding.identity.organizationID!)"
        try Data(token.utf8).write(to: home.appendingPathComponent(name))
    }
    private var seenToken: String? { try? String(contentsOf: home.appendingPathComponent("seen-token"), encoding: .utf8) }

    func testYearLoginReachesOnlyTheLaunchedCLI() throws {
        for binding in [a!, b!] {
            try publish(binding)
            try report(for: binding, extra: ["loggedIn": false, "authMethod": "none"])
            try run(["hello"], ["RC": "1"]).denied()
            XCTAssertNil(seenToken)
            try year(binding, "year-private-" + binding.identity.accountID!)
            try yearStatus(binding)
            let result = try run(["hello"])
            result.launched(binding.choice == .isolated ? binding.directory.path : "native")
            XCTAssertEqual(seenToken, "year-private-" + binding.identity.accountID!)
            XCTAssertFalse(result.out.contains("year-private"))
            try fm.removeItem(at: home.appendingPathComponent("seen-token"))
        }
    }

    func testYearLoginIsOnlyForTheOfficialInstallLocations() throws {
        let wrapper = home.appendingPathComponent("my launcher")
        try fm.copyItem(at: real, to: wrapper)
        try publish(b)
        try year(b, "year-private")
        try yearStatus(b)
        try run(["hello"], ["CLAUDE_SWITCHER_REAL_BIN": wrapper.path]).launched(b.directory.path)
        XCTAssertEqual(seenToken, "none")
        try report(for: b, extra: ["loggedIn": false, "authMethod": "none"])
        try run(["hello"], ["CLAUDE_SWITCHER_REAL_BIN": wrapper.path, "RC": "1"]).denied()
        try run(["hello"]).launched(b.directory.path)
        XCTAssertEqual(seenToken, "year-private")
    }

    func testYearAuthorizationNeedsTheDesktopsCurrentOrganization() throws {
        func confirm(_ identity: CLIIdentity, _ profile: String = "B") throws {
            try CLILaunchRoute.confirmDesktop(identity, profile: profile, home: home) { "19.9903.1" }
        }
        // An account that only ever used the default folder has no folder of its own yet.
        try publish(a)
        XCTAssertFalse(fm.fileExists(atPath: try CLIBinding.directory(for: .isolated, identity: a.identity, home: home).path))
        try confirm(a.identity, "A")
        try publish(b)
        try confirm(b.identity)
        XCTAssertThrowsError(try confirm(a.identity))
        var desktop = try CLIJSON.object(Data(contentsOf: config))
        for (organization, agrees) in [("org-B", true), ("org-new", false)] {
            desktop["lastKnownOrgUuid"] = organization
            try CLIJSON.encode(desktop).write(to: config)
            if agrees { try confirm(b.identity) } else { XCTAssertThrowsError(try confirm(b.identity)) }
        }
    }

    func testYearLoginOfAnotherOrganizationIsNeverUsed() throws {
        try publish(b)
        try report(for: b, extra: ["loggedIn": false, "authMethod": "none"])
        try year(b, organization: "org-other", "year-private")
        try year(a, "year-private")
        try yearStatus(b)
        try run(["hello"], ["RC": "1"]).denied()
        XCTAssertNil(seenToken)
    }

    func testYearLoginStopsWhenTheCLIDisagreesOrTheKeychainIsLocked() throws {
        try publish(b)
        try year(b, "year-private")
        for extra in [["authMethod": "claude.ai"], ["authMethod": "api_key"], ["accountId": "A"], ["orgId": "org-A"],
                      ["loggedIn": false], ["configDirectory": a.directory.path]] as [[String: Any]] {
            try yearStatus(b, extra)
            try run(["hello"]).denied()
        }
        try yearStatus(b)
        // Text left by another account in this directory still blocks it.
        let identity = b.directory.appendingPathComponent(".claude.json")
        try CLIJSON.encode(["oauthAccount": ["accountUuid": "A", "organizationUuid": "org-A"]]).write(to: identity)
        try run(["hello"]).denied()
        try fm.removeItem(at: identity)
        // A token from the user's own shell is still refused rather than replaced.
        try run(["hello"], ["CLAUDE_CODE_OAUTH_TOKEN": "private-own"]).denied()
        try year(b, "locked")
        try run(["hello"]).denied()
        XCTAssertNil(seenToken)
        try year(b, "year-private")
        try run(["hello"]).launched(b.directory.path)
    }

    func testYearLoginFollowsInheritedAccountAndLeavesExplicitDirectoriesAlone() throws {
        try publish(b)
        let next = try CLILaunchRoute.contents(binding: b, profile: "B", home: home, version: { "19.9903.1" })
        try Data(next.utf8).write(to: home.appendingPathComponent("next"))
        try publish(a)
        for (binding, token) in [(a!, "year-private-A"), (b!, "year-private-B")] { try year(binding, token); try yearStatus(binding) }
        for way in ["shell", "hidden"] {
            try publish(a)
            try run(["parent", way]).launched("native")
            XCTAssertEqual(seenToken, "year-private-A", way)
        }
        // A command that names another directory must not take the parent's login with it.
        try publish(a)
        try run(["parent", "explicit"]).launched(home.appendingPathComponent("elsewhere").path)
        XCTAssertEqual(seenToken, "none")
        try publish(a)
        try run(["hello"], ["CLAUDE_CONFIG_DIR": home.appendingPathComponent("elsewhere").path])
            .launched(home.appendingPathComponent("elsewhere").path)
        XCTAssertEqual(seenToken, "none")
    }

    func testStatusChecksSelectedDirectoryWithoutConsumingInputOrChangingArguments() throws {
        let project = home.appendingPathComponent("测试 project", isDirectory: true)
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        // PWD is physical (/private/var/...) even if the temporary HOME uses /var.
        let physical = try XCTUnwrap(realpath(project.path, nil))
        defer { free(physical) }
        let cwd = String(cString: physical)
        let trace = home.appendingPathComponent("trace")
        let input = "two lines\n输入\n"
        let args = ["-p", "hello world", "", "--", "$HOME", "'quoted'"]
        for binding in [a!, b!] {
            try publish(binding)
            let result = try run(args, ["TRACE": "1"], cwd: project, input: input)
            XCTAssertEqual(result.code, 42, result.err)
            XCTAssertEqual(result.out, input)
            XCTAssertEqual(result.err, "business stderr\n")
            let location = [cwd, binding.directory.path]
            let expected = location + ["auth", "status"] + location + args
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), expected.joined(separator: "\n") + "\n")
            try fm.removeItem(at: trace)
        }
        try run(args, ["TRACE": "1", "RC": "1"], cwd: project, input: input).denied()
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "\(cwd)\n\(b.directory.path)\nauth\nstatus\n")
    }

    func testProxyListenerCheckUsesOnlyTheSelectedLoopbackPort() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                guard Darwin.bind(fd, ptr, len) == 0, getsockname(fd, ptr, &len) == 0 else {
                    throw SafetyError("Cannot create temporary local test socket")
                }
            }
        }
        let proxy = try CLILoopbackProxy(host: "127.0.0.1", port: Int(UInt16(bigEndian: addr.sin_port)))
        let start = DispatchTime.now()
        XCTAssertThrowsError(try proxy.checkListener())
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds, 1_500_000_000)
        XCTAssertEqual(listen(fd, 1), 0)
        XCTAssertNoThrow(try proxy.checkListener())
    }

    func testProxyFollowsSelectedAccountForStatusAndPromptWithoutSharedSettings() throws {
        let trace = home.appendingPathComponent("proxy-trace")
        for (account, port) in [(a!, 19765), (b!, 19766)] {
            try publish(account)
            let url = "http://127.0.0.1:\(port)"
            try Data("HTTPSEnable : 1\nHTTPSProxy : localhost\nHTTPSPort : \(port)\n".utf8)
                .write(to: home.appendingPathComponent("proxy"))
            let stale = ["HTTP_PROXY": "old", "https_proxy": "old", "ALL_PROXY": "old",
                         "all_proxy": "old", "NO_PROXY": "*", "no_proxy": "*", "PROXY_TRACE": "1"]
            let result = try run(["-p", "test"], stale)
            result.launched(account.choice == .isolated ? account.directory.path : "native")
            let expected = "\(url) \(url) \(url) \(url) localhost,127.0.0.1,::1 localhost,127.0.0.1,::1 [][]\n"
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "auth " + expected + "-p " + expected)
            try fm.removeItem(at: trace)
            XCTAssertFalse(fm.fileExists(atPath: account.directory.appendingPathComponent("settings.json").path))
        }
    }

    func testUnusableProxyAndDriftRejectWithoutFallback() throws {
        try publish(b)
        let path = home.appendingPathComponent("proxy")
        let trace = home.appendingPathComponent("proxy-trace")
        for value in ["", "HTTPSEnable : 0", "HTTPSEnable : 1\nHTTPSProxy : example.invalid\nHTTPSPort : 8080",
                      "HTTPSEnable : 1\nHTTPSProxy : 127.0.0.1\nHTTPSPort : 65536",
                      "HTTPSEnable : 1\nHTTPEnable : 1\nHTTPProxy : localhost\nHTTPPort : 1082"] {
            try Data(value.utf8).write(to: path)
            try run(["-p"], ["PROXY_TRACE": "1"]).denied()
            XCTAssertFalse(fm.fileExists(atPath: trace.path))
        }
        try Data("HTTPEnable : 1\nHTTPProxy : 127.0.0.1\nHTTPPort : 12345".utf8).write(to: path)
        try Data(#"printf 'HTTPEnable : 1\nHTTPProxy : 127.0.0.1\nHTTPPort : 23456' > "$HOME/proxy""#.utf8)
            .write(to: home.appendingPathComponent("mutate"))
        let result = try run(["-p"], ["PROXY_TRACE": "1", "MUTATE": "1"])
        result.denied()
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8).split(separator: "\n").count, 1)
    }

    func testUnmanagedDirectoriesAndAPIModeLeaveCallerNetworkAlone() throws {
        try Data().write(to: home.appendingPathComponent("proxy"))
        let trace = home.appendingPathComponent("proxy-trace")
        let vars = ["PROXY_TRACE": "1", "HTTP_PROXY": "custom", "ALL_PROXY": "custom", "NO_PROXY": "*"]
        try run(["-p"], vars.merging(["CLAUDE_CONFIG_DIR":"/explicit"]) { _,new in new }).launched("/explicit")
        try CLIJSON.encode(["deploymentMode":"3p"]).write(to: mode)
        try CLIPrivateFile.write(Data(try CLILaunchRoute.apiContents(home: home).utf8), to: route)
        try run(["-p"],vars).launched("native")
        let lines = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        for line in lines {
            XCTAssertTrue(line.hasPrefix("-p custom "))
            XCTAssertTrue(line.hasSuffix("*  [custom][]"))
        }
    }

    func testT3ExistingSettingsLinkOnlyAcceptsOriginalWithoutOverrides() throws {
        try publish(b)
        let original = a.directory.appendingPathComponent("settings.json")
        let linked = b.directory.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: original)
        try fm.createSymbolicLink(at: linked, withDestinationURL: original)
        try run().launched(b.directory.path)
        try Data(#"{"env":{"ANTHROPIC_BASE_URL":"https://example.invalid"}}"#.utf8).write(to: original)
        try run().denied()
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: linked.path), original.path)
        try fm.removeItem(at: linked)
        try fm.createSymbolicLink(atPath: linked.path, withDestinationPath: "../../.claude/settings.json")
        try run().denied()
        try Data(#"{"theme":"dark"}"#.utf8).write(to: original)
        try run().launched(b.directory.path)
        // A link to any other file is refused, even an ordinary one.
        let foreign = home.appendingPathComponent("dotfiles.json")
        try Data("{}".utf8).write(to: foreign)
        try fm.removeItem(at: linked)
        try fm.createSymbolicLink(at: linked, withDestinationURL: foreign)
        try run().denied()
        try fm.removeItem(at: linked)
        try fm.createSymbolicLink(atPath: linked.path, withDestinationPath: "../../.claude/settings.json")
        try run().launched(b.directory.path)
        try fm.removeItem(at: original)
        try run().denied()
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: linked.path), "../../.claude/settings.json")
    }

    func testDesktopUpgradeRequiresNewVerifiedSelectionAndSupportedSchema() throws {
        let next = try CLILaunchRoute.contents(binding: a, profile: "A", home: home, version: { "19.9903.2" })
        try run([], ["FIXTURE_VERSION":"19.9903.2"]).denied()
        try CLIPrivateFile.write(Data(next.utf8), to: route)
        try run([], ["FIXTURE_VERSION":"19.9903.2"]).launched("native")
        let upgraded = try CLILaunchRoute.contents(binding: a, profile: "A", home: home, version: { "20.3155.1" })
        try run([], ["FIXTURE_VERSION":"20.3155.1"]).denied()
        try CLIPrivateFile.write(Data(upgraded.utf8), to: route)
        try run([], ["FIXTURE_VERSION":"20.3155.1"]).launched("native")
        for unsupported in ["18.9.9", "20.0.0-beta.1", "21.0.0"] {
            XCTAssertThrowsError(try CLILaunchRoute.contents(binding: a, profile: "A", home: home, version: { unsupported })) {
                XCTAssertTrue($0.localizedDescription.contains(unsupported), "the user can tell a version problem from a login problem")
            }
        }
        XCTAssertThrowsError(try CLILaunchRoute.contents(binding: a, profile: "A", home: home, version: { "unknown" }))
        try Data("{}".utf8).write(to: config)
        for version in ["19.9903.2", "20.3155.1"] {
            XCTAssertThrowsError(try CLILaunchRoute.contents(binding: a, profile: "A", home: home, version: { version }))
        }
    }

    func testT1RepeatedSwitchAndStableRefresh() throws {
        let original = try publish(a)
        XCTAssertEqual(try publish(a), original)
        XCTAssertFalse(original.contains("private@"))
        XCTAssertFalse(original.contains("fiction-"))
        for _ in 0..<20 {
            try publish(b)
            try run(["-p", "hello world"]).launched(b.directory.path)
            try publish(a)
            try run().launched("native")
        }
        XCTAssertNotEqual(try publish(a), original)
        try CLIPrivateFile.write(Data("INVALID".utf8), to: route)
        try run().denied()
        XCTAssertNotEqual(try publish(a), original)
    }
}

extension CLILaunchTests {
    func testT1SwitchDuringStatusAndExternalChanges() throws {
        func duringStatus(_ mutation: String) throws {
            try Data(mutation.utf8).write(to: home.appendingPathComponent("mutate"))
            try run(["-p", "request"], ["MUTATE": "1"]).denied()
        }
        let next = try publish(b)
        try Data(next.utf8).write(to: home.appendingPathComponent("next"))
        let back = try publish(a)
        try Data(back.utf8).write(to: home.appendingPathComponent("back"))
        try publish(b)
        try publish(a)
        try duringStatus(#"""
        route="$HOME/Library/Application Support/ClaudeSwitcher/current-cli-dir"
        cp "$HOME/next" "$route"
        cp "$HOME/back" "$route"
        """#)
        try publish(a)
        try duringStatus(#"echo B > "$HOME/Library/Application Support/Claude-Profiles/.current""#)
        try publish(a)
        try duringStatus(#"echo '{}' > "$HOME/Library/Application Support/Claude/config.json""#)
        try publish(a)
        try duringStatus(#"echo '{"deploymentMode":"3p"}' > "$HOME/Library/Application Support/Claude/claude_desktop_config.json""#)
        try fm.removeItem(at: mode)
        try publish(a)
        try duringStatus(#"echo '{"env":{"ANTHROPIC_API_KEY":"dummy"}}' > "$HOME/.claude/settings.json""#)
    }

    /// Claude Desktop saves UI preferences into the same file that can carry the mode, many times an hour.
    func testDesktopPreferenceWritesKeepTheVerifiedSelection() throws {
        let explicit = support.appendingPathComponent("Claude-3p/claude_desktop_config.json")
        try fm.createDirectory(at: explicit.deletingLastPathComponent(), withIntermediateDirectories: true)
        func save(_ json: String, to file: URL) throws { try Data(json.utf8).write(to: file, options: .atomic) }
        func preferences(_ value: String) throws { try save(#"{"preferences":{"sidebarMode":"\#(value)"}}"#, to: mode) }
        // With and without the explicit mode file that only some installations have.
        for hasExplicitMode in [false, true] {
            if hasExplicitMode { try save(#"{"deploymentMode":"1p"}"#, to: explicit) }
            try preferences("chat")
            let original = try publish(b)
            for value in ["code", "chat"] {
                try preferences(value)
                try run(["-p", "request"]).launched(b.directory.path)
            }
            XCTAssertEqual(try publish(b), original, "A preference write is not a new selection.")
            try save(#"echo '{"preferences":{"sidebarMode":"late"}}' > "$HOME/Library/Application Support/Claude/claude_desktop_config.json""#,
                     to: home.appendingPathComponent("mutate"))
            try run(["-p", "request"], ["MUTATE": "1"]).launched(b.directory.path)
        }

        for changed in [#"{"deploymentMode":"3p"}"#, #"{"deploymentMode":null}"#, "not json"] {
            for file in [mode, explicit] {
                let saved = try Data(contentsOf: file)
                try save(changed, to: file)
                try run(["-p", "request"]).denied()
                try saved.write(to: file, options: .atomic)
                try run().launched(b.directory.path)
            }
        }
        for file in [mode, explicit] {
            let saved = try Data(contentsOf: file)
            try fm.removeItem(at: file)
            try run(["-p", "request"]).denied()
            try saved.write(to: file)
        }
        // Both files agreeing on API is a different scope, never a preference write.
        for file in [mode, explicit] { try save(#"{"deploymentMode":"3p"}"#, to: file) }
        try run(["-p", "request"]).denied()
        try CLIPrivateFile.write(Data(CLILaunchRoute.apiContents(home: home).utf8), to: route)
        try save(#"{"deploymentMode":"3p","preferences":{"sidebarMode":"code"}}"#, to: mode)
        try run().launched("native")
        for file in [mode, explicit] { try save(#"{"deploymentMode":"1p"}"#, to: file) }
        try run(["-p", "request"]).denied()
    }

    func testT1WaitBoundaryAndLateCompletion() throws {
        try run([], ["DELAY": "1"]).launched("native")
        try run([], ["DELAY": "4.45"]).launched("native")
        let start = Date()
        let timed = try run(["-p"], ["DELAY": "5.4", "FINISH": "1"])
        timed.denied()
        XCTAssertTrue(timed.err.contains("超时"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.4)
        let done = home.appendingPathComponent("finished").path
        let deadline = Date().addingTimeInterval(2)
        while !fm.fileExists(atPath: done) && Date() < deadline { usleep(50_000) }
        XCTAssertTrue(fm.fileExists(atPath: done), "The late status process must not be killed.")
        try run().launched("native")
    }

    func testT2DescendantsKeepOriginalAccountAndDetachedSelection() throws {
        let isolated = try binding("A", .isolated)
        for original in [a!, isolated] {
            let expected = original.choice == .isolated ? original.directory.path : "native"
            let next = try publish(b)
            try Data(next.utf8).write(to: home.appendingPathComponent("next"))
            for kind in ["shell", "hook", "mcp", "background"] {
                try publish(original)
                try run(["parent", kind]).launched(expected)
            }
            let saved = try String(contentsOf: home.appendingPathComponent("markers"), encoding: .utf8)
                .components(separatedBy: "\n")
            var env = [CLILaunchRoute.selectionKey: saved[0], CLILaunchRoute.managedKey: saved[1], "TMUX": "fixture"]
            if !saved[2].isEmpty { env["CLAUDE_CONFIG_DIR"] = saved[2] }
            // Simulate a detached multiplexer replaying a departed parent's environment.
            try publish(b)
            try run([], env).launched(expected)
            let inherited = try XCTUnwrap(CLILaunchRoute.Inheritance.read(env))
            let reused = CLILaunchRoute.Inheritance(generation: inherited.generation, parentPID: getpid(), target: inherited.target)
            env.merge(try reused.environment(), uniquingKeysWith: { _, new in new })
            try run([], env).launched(expected)
            try report(for: original, extra: ["accountId": "B", "orgId": "org-B"])
            try run([], env).denied()
            var explicit = env
            explicit["CLAUDE_CONFIG_DIR"] = home.appendingPathComponent("custom").path
            let bypass = try run([], explicit)
            bypass.launched(explicit["CLAUDE_CONFIG_DIR"]!)
            XCTAssertTrue(bypass.out.contains("|unmanaged|"))
            for key in [CLILaunchRoute.selectionKey, CLILaunchRoute.managedKey] {
                var filtered = env
                filtered.removeValue(forKey: key)
                try run([], filtered).denied()
            }
            try report(for: original)
        }
        try run([], ["CLAUDECODE": "1"]).denied()
        try run([], ["CLAUDECODE": "1", "CLAUDE_CONFIG_DIR": isolated.directory.path]).denied()
        try run([], ["CLAUDE_CODE_SESSION_ID": "fiction"]).denied()
    }

    func testT3IdentityOrganizationDirectoryAndReportIntegrity() throws {
        let wrongDirectory = CLIBinding(identity: a.identity, choice: .isolated, directory: b.directory)
        XCTAssertThrowsError(try CLILaunchRoute.inheritanceEnvironment(binding: wrongDirectory, home: home))
        for invalid: [String: Any] in [
            ["accountId": "B"], ["orgId": "org-B"], ["organizationId": "org-B"],
            ["loggedIn": false], ["loggedIn": 1], ["authMethod": "api_key"],
            ["configDirectory": b.directory.path], ["configDirectory": a.directory.path + "/"],
            ["configDirectory": a.directory.path.uppercased()], ["accountId": NSNull()]
        ] {
            try report(for: a, extra: invalid)
            try run(["-p", "private"]).denied()
        }
        try report(for: a)
        try run([], ["RC": "1"]).denied()
        try Data("nonsense".utf8).write(to: a.directory.appendingPathComponent("status"))
        try run().denied()
        try report(for: a, extra: ["accountId": NSNull(), "email": "fiction@example.test"])
        let metadata = home.appendingPathComponent(".claude.json")
        try CLIJSON.encode(["oauthAccount": ["accountUuid": "A", "organizationUuid": "org-A",
                                               "emailAddress": "fiction@example.test"]]).write(to: metadata)
        try run().launched("native")
        try report(for: a, extra: ["accountId": NSNull(), "email": "other@example.test"])
        try run().denied()
        try report(for: a)
        try CLIJSON.encode(["oauthAccount": ["accountUuid": "B", "organizationUuid": "org-B"]]).write(to: metadata)
        try run().denied()
        try publish(b)
        let moved = home.appendingPathComponent("moved")
        try fm.moveItem(at: b.directory, to: moved)
        try fm.createSymbolicLink(at: b.directory, withDestinationURL: moved)
        try run().denied()
        try fm.removeItem(at: b.directory)
        try fm.copyItem(at: moved, to: b.directory)
        try run().denied()
    }

    func testT3DesktopUnavailableModesAndOverrides() throws {
        try run([], ["FIXTURE_WINDOWS": "0"]).launched("native")
        for extra in [["FIXTURE_WINDOWS": "2"], ["FIXTURE_VERSION": ""], ["FIXTURE_VERSION": "20"],
                      ["SSH_CLIENT": "fixture"], ["SSH_TTY": "fixture"], ["ANTHROPIC_AUTH_TOKEN": "private"],
                      ["CLAUDE_CODE_OAUTH_TOKEN": "private"], ["CLAUDE_ENV_FILE": "private"]] {
            try run([], extra).denied()
        }
        try run(["--settings", "{}"]).denied()
        let project = home.appendingPathComponent("project/.claude")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try CLIJSON.encode(["apiKeyHelper": "private"]).write(to: project.appendingPathComponent("settings.local.json"))
        try run(cwd: project.deletingLastPathComponent()).denied()
        for fields in [[:], ["lastKnownAccountUuid": "A"], ["lastKnownAccountUuid": "B", "oauth:tokenCacheV2": "fiction-A"],
                       ["lastKnownAccountUuid": "A", "oauth:tokenCacheV2": "changed"],
                       ["lastKnownAccountUuid": "A", "oauth:tokenCacheV2": "fiction-A", "lastKnownOrgUuid": "org-B"]] {
            try CLIJSON.encode(fields).write(to: config)
            try run().denied()
        }
        try publish(a)
        try CLIJSON.encode(["deploymentMode": "unknown"]).write(to: mode)
        try run().denied()
        try CLIJSON.encode(["deploymentMode": "3p"]).write(to: mode)
        try run().denied()
        let api = try CLILaunchRoute.apiContents(home: home)
        try CLIPrivateFile.write(Data(api.utf8), to: route)
        XCTAssertEqual(try CLILaunchRoute.apiContents(home: home), api)
        let result = try run([], ["ANTHROPIC_API_KEY": "fiction"])
        result.launched("native")
        XCTAssertTrue(result.out.contains("|unmanaged|"))
        try fm.removeItem(at: mode)
        try run().denied()
        try run([], ["CLAUDE_CONFIG_DIR": "/explicit"]).launched("/explicit")
        try run([], ["TERM_PROGRAM": "fixture-ide"], direct: real).launched("native")
    }

    func testT6UpgradeAndUninstallPreserveChoices() throws {
        let old = Data(CLIRouteShim.scriptSource(executable: home.appendingPathComponent("Previous App")).utf8)
        try old.write(to: shim)
        let bin = shim.deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        XCTAssertFalse(CLIRouteShim.isInstalled(home: home, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.install(home: home, environment: [:], confirmUpgrade: true))
        XCTAssertEqual(try Data(contentsOf: shim), old)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        let sharing = route.deletingLastPathComponent().appendingPathComponent("cli-sharing.json")
        let saved = Data("fixture choices".utf8)
        try saved.write(to: sharing)
        XCTAssertTrue(CLIRouteShim.isInstalled(home: home, environment: [:]))
        XCTAssertTrue(CLIRouteShim.needsUpgrade(home: home))
        XCTAssertThrowsError(try CLIRouteShim.install(home: home, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: shim), old)
        try CLIRouteShim.install(home: home, environment: [:], confirmUpgrade: true)
        XCTAssertFalse(CLIRouteShim.needsUpgrade(home: home))
        try CLIRouteShim.install(home: home, environment: [:], confirmUpgrade: true, source: launchFixtureScript)
        try CLIPrivateFile.write(Data(b.directory.path.utf8), to: route)
        try run().denied()
        try publish(b)
        try run().launched(b.directory.path)
        try CLIRouteShim.uninstall(home: home, supportDirectory: route.deletingLastPathComponent(), environment: [:])
        XCTAssertFalse(CLIRouteShim.isInstalled(home: home, environment: [:]))
        XCTAssertFalse(fm.fileExists(atPath: route.path))
        try run(direct: real).launched("native")
        try CLIRouteShim.install(home: home, environment: [:], source: launchFixtureScript)
        try run().denied()
        try publish(a)
        try run().launched("native")
        XCTAssertEqual(try Data(contentsOf: sharing), saved)
        let edited = old + Data("# local edit".utf8)
        try edited.write(to: shim)
        XCTAssertThrowsError(try CLIRouteShim.install(home: home, environment: [:], confirmUpgrade: true))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: home, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: shim), edited)
    }
}
