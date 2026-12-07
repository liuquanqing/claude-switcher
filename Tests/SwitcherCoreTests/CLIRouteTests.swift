import XCTest
import Darwin
@testable import SwitcherCore

final class CLIRouteTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/fixture", isDirectory: true)
    private let a = CLIIdentity(accountID: "11111111-1111-1111-1111-111111111111", organizationID: "org-a", email: "a@example.test")
    private let b = CLIIdentity(accountID: "22222222-2222-2222-2222-222222222222", organizationID: "org-b", email: "b@example.test")
    private var keyedA: URL { try! CLIBinding.directory(for: .isolated, identity: a, home: home) }
    private var defaultDir: URL { home.appendingPathComponent(".claude", isDirectory: true) }

    private func resolve(binding: CLIBinding? = nil, keyedExists: Bool = false, legacyExists: Bool = false,
                         isolated: CLIIdentity? = nil, defaultMeta: CLIIdentity? = nil) -> CLIRoute.Resolution? {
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
        XCTAssertEqual(resolve(binding: foreign)?.choice, .isolated)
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

    func testLegacyDirectoryIsReusedWhenKeyedMissingAndMatchingOrEmpty() {
        let matched = resolve(legacyExists: true, isolated: a)
        XCTAssertEqual(matched?.directory.lastPathComponent, "A")
        XCTAssertEqual(matched?.choice, .isolated)

        let empty = resolve(legacyExists: true, isolated: nil)
        XCTAssertEqual(empty?.directory.lastPathComponent, "A")
        XCTAssertEqual(empty?.choice, .isolated)
    }

    func testLegacyDirectoryHoldingAnotherAccountIsNeverReusedAsFallback() {
        let route = resolve(legacyExists: true, isolated: b)
        XCTAssertEqual(route, .init(choice: .isolated, directory: keyedA))
    }

    func testBoundOrKeyedDirectoryHoldingForeignOrUnreadableIdentityFailsClosed() {
        // Explicit default binding where ~/.claude was re-logged-in as B -> nil (refuse stale route)
        let defaultBinding = CLIBinding(identity: a, choice: .defaultLogin, directory: defaultDir)
        XCTAssertNil(CLIRoute.resolve(identity: a, binding: defaultBinding, home: home,
                                      keyedIsolated: keyedA, keyedExists: false,
                                      legacyIsolated: nil, legacyExists: false,
                                      isolatedMetadata: .missing, defaultMetadata: .identity(b)))
        XCTAssertNil(CLIRoute.resolve(identity: a, binding: defaultBinding, home: home,
                                      keyedIsolated: keyedA, keyedExists: false,
                                      legacyIsolated: nil, legacyExists: false,
                                      isolatedMetadata: .missing, defaultMetadata: .unreadable))
        // Keyed isolated dir holding another account or corrupt metadata -> nil
        XCTAssertNil(CLIRoute.resolve(identity: a, binding: nil, home: home,
                                      keyedIsolated: keyedA, keyedExists: true,
                                      legacyIsolated: nil, legacyExists: false,
                                      isolatedMetadata: .identity(b), defaultMetadata: .missing))
        XCTAssertNil(CLIRoute.resolve(identity: a, binding: nil, home: home,
                                      keyedIsolated: keyedA, keyedExists: true,
                                      legacyIsolated: nil, legacyExists: false,
                                      isolatedMetadata: .unreadable, defaultMetadata: .missing))
    }

    func testRouteFileContentsHaveNoTrailingSlash() {
        XCTAssertEqual(CLIRoute.Resolution(choice: .defaultLogin, directory: defaultDir).fileContents, "/Users/fixture/.claude")
    }

    func testDefaultPrepareIsolatedDirectoryCreatesZeroSymlinksAndMode700() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-zero-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects/secret"), withIntermediateDirectories: true)
        try Data("{\"msg\":\"account-a-secret\"}\n".utf8).write(to: defaultClaude.appendingPathComponent("projects/secret/s1.jsonl"))
        try Data("{\"theme\":\"dark\"}\n".utf8).write(to: defaultClaude.appendingPathComponent("settings.json"))

        let isolated = try CLIBinding.directory(for: .isolated, identity: b, home: tempHome)
        try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome)

        let children = try fm.contentsOfDirectory(atPath: isolated.path)
        XCTAssertTrue(children.isEmpty, "Default prepareIsolatedDirectory must create zero symlinks")
        var info = stat()
        XCTAssertEqual(Darwin.lstat(isolated.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        var rootInfo = stat()
        XCTAssertEqual(Darwin.lstat(isolated.deletingLastPathComponent().path, &rootInfo), 0)
        XCTAssertEqual(rootInfo.st_mode & 0o777, 0o700)
    }

    func testOptInSharingLinksSelectedEntriesAndRevokesWhenDisabled() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-optin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects/demo"), withIntermediateDirectories: true)
        try Data("{\"msg\":\"hi\"}\n".utf8).write(to: defaultClaude.appendingPathComponent("projects/demo/s1.jsonl"))
        try Data("{\"theme\":\"dark\",\"env\":{\"HTTPS_PROXY\":\"http://127.0.0.1:1082\"}}\n".utf8)
            .write(to: defaultClaude.appendingPathComponent("settings.json"))
        try Data("{\"oauthAccount\":{\"emailAddress\":\"x@y\"}}\n".utf8)
            .write(to: defaultClaude.appendingPathComponent(".claude.json"))
        try Data("{\"claudeAiOauth\":{}}\n".utf8)
            .write(to: defaultClaude.appendingPathComponent(".credentials.json"))
        let rulesTarget = tempHome.appendingPathComponent("real-CLAUDE.md")
        try Data("# Global\n".utf8).write(to: rulesTarget)
        try fm.createSymbolicLink(atPath: defaultClaude.appendingPathComponent("CLAUDE.md").path, withDestinationPath: rulesTarget.path)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("paste-cache"), withIntermediateDirectories: true)
        try Data("line1\n".utf8).write(to: defaultClaude.appendingPathComponent("history.jsonl"))

        let isolated = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let prefs = CLIRoute.SharePreferences(enabled: true, entries: [.projects, .settings, .claudeMD, .history])
        try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome, sharing: prefs)

        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("projects").path),
                       defaultClaude.appendingPathComponent("projects").path)
        // settings.json is synced as a verified 0600 snapshot copy (NOT a mutable live symlink)
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("settings.json").path))
        XCTAssertEqual(try String(contentsOf: isolated.appendingPathComponent("settings.json"), encoding: .utf8),
                       "{\"theme\":\"dark\",\"env\":{\"HTTPS_PROXY\":\"http://127.0.0.1:1082\"}}\n")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("CLAUDE.md").path),
                       defaultClaude.appendingPathComponent("CLAUDE.md").path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("history.jsonl").path),
                       defaultClaude.appendingPathComponent("history.jsonl").path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("paste-cache").path),
                       defaultClaude.appendingPathComponent("paste-cache").path)
        XCTAssertFalse(fm.fileExists(atPath: isolated.appendingPathComponent(".claude.json").path))
        XCTAssertFalse(fm.fileExists(atPath: isolated.appendingPathComponent(".credentials.json").path))

        // Disabling revokes Switcher-managed symlinks and verified settings snapshot cleanly
        try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome, sharing: .disabled)
        XCTAssertNil(try? fm.attributesOfItem(atPath: isolated.appendingPathComponent("projects").path))
        XCTAssertNil(try? fm.attributesOfItem(atPath: isolated.appendingPathComponent("settings.json").path))
        XCTAssertNil(try? fm.attributesOfItem(atPath: isolated.appendingPathComponent("CLAUDE.md").path))
        // Source files in ~/.claude remain untouched
        XCTAssertTrue(fm.fileExists(atPath: defaultClaude.appendingPathComponent("projects/demo/s1.jsonl").path))
    }

    func testSettingsShareAuthGateUsesImmutableSnapshotAndRevokesOnDrift() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-settings-gate-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude, withIntermediateDirectories: true)
        let settingsURL = defaultClaude.appendingPathComponent("settings.json")
        try Data("{\"theme\":\"dark\"}\n".utf8).write(to: settingsURL)

        let isolated = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let prefs = CLIRoute.SharePreferences(enabled: true, entries: [.settings])
        try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome, sharing: prefs)
        let isoSettings = isolated.appendingPathComponent("settings.json")
        // Snapshot is a regular 0600 file, NOT a symlink
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: isoSettings.path))
        var st = stat()
        XCTAssertEqual(Darwin.lstat(isoSettings.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Post-check edit adding an auth override to ~/.claude/settings.json does NOT affect isolated snapshot!
        try Data("{\"env\":{\"ANTHROPIC_BASE_URL\":\"https://proxy.invalid\"}}\n".utf8).write(to: settingsURL)
        XCTAssertEqual(try String(contentsOf: isoSettings, encoding: .utf8), "{\"theme\":\"dark\"}\n")

        // Next prepare detects the auth override, throws, AND revokes the managed snapshot
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome, sharing: prefs))
        XCTAssertNil(try? fm.attributesOfItem(atPath: isoSettings.path))
    }

    func testSyncAllIsolatedDirectoriesRevokesAcrossMultipleAccounts() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-syncall-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try Data("{\"theme\":\"dark\"}\n".utf8).write(to: defaultClaude.appendingPathComponent("settings.json"))

        let dirA = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let dirB = try CLIBinding.directory(for: .isolated, identity: b, home: tempHome)
        let enabled = CLIRoute.SharePreferences(enabled: true, entries: [.projects, .settings])
        try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: enabled)
        try CLIRoute.prepareIsolatedDirectory(dirB, home: tempHome, sharing: enabled)
        XCTAssertNotNil(try? fm.attributesOfItem(atPath: dirA.appendingPathComponent("projects").path))
        XCTAssertNotNil(try? fm.attributesOfItem(atPath: dirB.appendingPathComponent("projects").path))
        XCTAssertNotNil(try? fm.attributesOfItem(atPath: dirB.appendingPathComponent("settings.json").path))

        // Disabling globally revokes managed links & snapshots in BOTH A and B
        try CLIRoute.syncAllIsolatedDirectories(home: tempHome, sharing: .disabled)
        XCTAssertNil(try? fm.attributesOfItem(atPath: dirA.appendingPathComponent("projects").path))
        XCTAssertNil(try? fm.attributesOfItem(atPath: dirA.appendingPathComponent("settings.json").path))
        XCTAssertNil(try? fm.attributesOfItem(atPath: dirB.appendingPathComponent("projects").path))
        XCTAssertNil(try? fm.attributesOfItem(atPath: dirB.appendingPathComponent("settings.json").path))
    }

    func testPrepareIsolatedDirectoryReplacesEmptyDirAtomicallyAndPreservesNonEmptyAndCustomSymlink() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-preserve-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("skills"), withIntermediateDirectories: true)
        try Data("{\"global\":true}".utf8).write(to: defaultClaude.appendingPathComponent("settings.json"))

        let isolated = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let root = isolated.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: isolated, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(root.path, 0o700)
        _ = Darwin.chmod(isolated.path, 0o700)
        try fm.createDirectory(at: isolated.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try fm.createDirectory(at: isolated.appendingPathComponent("projects/local"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: isolated.appendingPathComponent("projects/local/keep.jsonl"))
        try Data("{\"local\":true}".utf8).write(to: isolated.appendingPathComponent("settings.json"))
        let customSkills = tempHome.appendingPathComponent("custom-skills", isDirectory: true)
        try fm.createDirectory(at: customSkills, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: isolated.appendingPathComponent("skills").path, withDestinationPath: customSkills.path)

        let prefs = CLIRoute.SharePreferences(enabled: true, entries: [.sessions, .projects, .settings, .skills])
        try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome, sharing: prefs)

        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("sessions").path),
                       defaultClaude.appendingPathComponent("sessions").path)
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("projects").path))
        XCTAssertTrue(fm.fileExists(atPath: isolated.appendingPathComponent("projects/local/keep.jsonl").path))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("settings.json").path))
        XCTAssertEqual(try String(contentsOf: isolated.appendingPathComponent("settings.json"), encoding: .utf8), "{\"local\":true}")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: isolated.appendingPathComponent("skills").path), customSkills.path)
    }

    func testPrepareIsolatedDirectoryRejectsSymlinksLoosePermissionsAndSourceEscapes() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-reject-\(UUID().uuidString)", isDirectory: true)
        let outside = fm.temporaryDirectory.appendingPathComponent("cliroute-outside-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome); try? fm.removeItem(at: outside) }
        try fm.createDirectory(at: tempHome.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(tempHome.appendingPathComponent(".claude"), home: tempHome))
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(tempHome.appendingPathComponent("other/dir"), home: tempHome))

        let root = tempHome.appendingPathComponent(".claude-switcher-cli", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(root.path, 0o700)

        // Loose permissions on root (0755) must fail
        _ = Darwin.chmod(root.path, 0o755)
        let isolated = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome))
        _ = Darwin.chmod(root.path, 0o700)

        // Loose permissions on existing isolated dir (0755) must fail
        try fm.createDirectory(at: isolated, withIntermediateDirectories: true)
        _ = Darwin.chmod(isolated.path, 0o755)
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome))
        _ = Darwin.chmod(isolated.path, 0o700)

        // Symlinked target directory must fail
        let symlinked = root.appendingPathComponent("evil", isDirectory: true)
        try fm.createSymbolicLink(atPath: symlinked.path, withDestinationPath: outside.path)
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(symlinked, home: tempHome))

        // Source symlink escaping outside HOME must fail
        let outsideFile = outside.appendingPathComponent("escape.md")
        try Data("escape".utf8).write(to: outsideFile)
        try fm.createSymbolicLink(atPath: tempHome.appendingPathComponent(".claude/CLAUDE.md").path, withDestinationPath: outsideFile.path)
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome,
                                                                   sharing: .init(enabled: true, entries: [.claudeMD])))
        try fm.removeItem(at: tempHome.appendingPathComponent(".claude/CLAUDE.md"))

        // Source symlink pointing into another isolated account dir (or self cycle) must fail
        let otherAccount = try CLIBinding.directory(for: .isolated, identity: b, home: tempHome)
        try fm.createDirectory(at: otherAccount, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(otherAccount.path, 0o700)
        try fm.createSymbolicLink(atPath: tempHome.appendingPathComponent(".claude/projects").path, withDestinationPath: otherAccount.path)
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(isolated, home: tempHome,
                                                                   sharing: .init(enabled: true, entries: [.projects])))
    }

    func testCLIRouteShimEndToEndAcrossLocalesAndFailClosedIsolation() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("clishim-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        try fm.createDirectory(at: tempHome.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        let support = tempHome.appendingPathComponent("Library/Application Support/ClaudeSwitcher", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)

        // Fake `claude` binary that reports CLAUDE_CONFIG_DIR and whether it can read A's projects/settings
        let fakeReal = tempHome.appendingPathComponent(".local/bin/claude")
        let fakeScript = """
        #!/bin/sh
        cfg="${CLAUDE_CONFIG_DIR-<unset>}"
        has_proj="no"; [ -e "${cfg}/projects/secret/a.jsonl" ] && has_proj="yes"
        has_settings="no"; [ -e "${cfg}/settings.json" ] && has_settings="yes"
        printf 'CFG=%s PROJ=%s SETTINGS=%s ARGS=%s\\n' "${cfg}" "${has_proj}" "${has_settings}" "$*"
        """
        try Data(fakeScript.utf8).write(to: fakeReal)
        _ = Darwin.chmod(fakeReal.path, 0o755)

        // Seed existing ~/.zshenv (0600) with v1 block and user line
        let zshenv = tempHome.appendingPathComponent(".zshenv")
        let v1Content = "export USER_CUSTOM=1\n# >>> Claude Switcher CLI routing (delete this block to undo) >>>\nexport CLAUDE_CONFIG_DIR=/old\n# <<< Claude Switcher CLI routing <<<\n"
        try Data(v1Content.utf8).write(to: zshenv)
        _ = Darwin.chmod(zshenv.path, 0o600)

        try CLIRouteShim.install(home: tempHome)
        XCTAssertTrue(CLIRouteShim.isInstalled(home: tempHome))
        let zshenvAfter = try String(contentsOf: zshenv, encoding: .utf8)
        XCTAssertTrue(zshenvAfter.contains("export USER_CUSTOM=1"))
        XCTAssertFalse(zshenvAfter.contains("export CLAUDE_CONFIG_DIR=/old"))
        XCTAssertTrue(zshenvAfter.contains("_cs_route_path"))
        var zInfo = stat()
        XCTAssertEqual(Darwin.lstat(zshenv.path, &zInfo), 0)
        XCTAssertEqual(zInfo.st_mode & 0o777, 0o600)

        // Account A's secret project & auth settings in ~/.claude
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects/secret"), withIntermediateDirectories: true)
        try Data("account-a-secret\n".utf8).write(to: defaultClaude.appendingPathComponent("projects/secret/a.jsonl"))
        try Data("{\"env\":{\"ANTHROPIC_AUTH_TOKEN\":\"secret-a\"}}\n".utf8).write(to: defaultClaude.appendingPathComponent("settings.json"))

        // Prepare Account B with default zero sharing
        let dirB = try CLIBinding.directory(for: .isolated, identity: b, home: tempHome)
        try CLIRoute.prepareIsolatedDirectory(dirB, home: tempHome)
        let routeFile = support.appendingPathComponent("current-cli-dir")
        let bindingsFile = support.appendingPathComponent("cli-bindings.json")
        try Data("{}".utf8).write(to: bindingsFile)

        func runShim(locale: String?, extraEnv: [String: String] = [:], args: [String] = []) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = CLIRouteShim.shimURL(home: tempHome)
            process.arguments = args
            var env: [String: String] = ["HOME": tempHome.path, "PATH": "/usr/bin:/bin"]
            if let locale { env["LC_ALL"] = locale }
            for (k, v) in extraEnv { env[k] = v }
            process.environment = env
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus, text)
        }

        // E2E Gate 1: Preparation failure sentinel (`INVALID`) blocks launch (rc=78), never falls back to default or old account
        try Data(CLIRoute.invalidRouteSentinel.utf8).write(to: routeFile)
        for loc in [Optional("C"), nil, "en_US.UTF-8", "zh_CN.UTF-8"] {
            let (rc, out) = try runShim(locale: loc)
            XCTAssertEqual(rc, 78, "locale=\(loc ?? "<empty>") out=\(out)")
            XCTAssertFalse(out.contains("CFG="))
        }

        // Missing route file while cli-bindings.json exists -> rc=78 with uninstall recovery hint
        try fm.removeItem(at: routeFile)
        let (rcMissing, outMissing) = try runShim(locale: "en_US.UTF-8")
        XCTAssertEqual(rcMissing, 78)
        XCTAssertTrue(outMissing.contains("claude-switcher-route"))

        // E2E Gate 2: Route to Account B -> B cannot read A's unauthorized projects or auth settings
        try Data(dirB.path.utf8).write(to: routeFile)
        let (rcB, outB) = try runShim(locale: "zh_CN.UTF-8", args: ["-p", "hi"])
        XCTAssertEqual(rcB, 0, outB)
        XCTAssertTrue(outB.contains("CFG=\(dirB.path)"), outB)
        XCTAssertTrue(outB.contains("PROJ=no"), outB)
        XCTAssertTrue(outB.contains("SETTINGS=no"), outB)

        // Inherited auth override env var in managed isolated route is rejected (rc=78),
        // including ANTHROPIC_* wildcard and CLAUDE_CODE_USE_ANTHROPIC_AWS,
        // while explicit CLAUDE_CONFIG_DIR bypasses and ~/.claude (API mode) is allowed!
        let (rcAuthEnv, outAuthEnv) = try runShim(locale: "en_US.UTF-8", extraEnv: ["ANTHROPIC_API_KEY": "sk-test"])
        XCTAssertEqual(rcAuthEnv, 78, outAuthEnv)
        XCTAssertTrue(outAuthEnv.contains("ANTHROPIC_API_KEY"), outAuthEnv)
        let (rcCustomHdr, outCustomHdr) = try runShim(locale: "en_US.UTF-8", extraEnv: ["ANTHROPIC_CUSTOM_HEADERS": "X-Test: 1"])
        XCTAssertEqual(rcCustomHdr, 78, outCustomHdr)
        XCTAssertTrue(outCustomHdr.contains("ANTHROPIC_CUSTOM_HEADERS"), outCustomHdr)
        let (rcAws, outAws) = try runShim(locale: "en_US.UTF-8", extraEnv: ["CLAUDE_CODE_USE_ANTHROPIC_AWS": "1"])
        XCTAssertEqual(rcAws, 78, outAws)
        XCTAssertTrue(outAws.contains("CLAUDE_CODE_USE_ANTHROPIC_AWS"), outAws)
        let (rcExplicit, outExplicit) = try runShim(locale: "en_US.UTF-8", extraEnv: ["CLAUDE_CONFIG_DIR": "/tmp/custom", "ANTHROPIC_API_KEY": "sk-test"])
        XCTAssertEqual(rcExplicit, 0, outExplicit)
        XCTAssertTrue(outExplicit.contains("CFG=/tmp/custom"), outExplicit)

        // API mode default route (~/.claude) MUST NOT be blocked by ANTHROPIC_API_KEY
        try Data(defaultClaude.path.utf8).write(to: routeFile)
        let (rcAPI, outAPI) = try runShim(locale: "en_US.UTF-8", extraEnv: ["ANTHROPIC_API_KEY": "sk-api"])
        XCTAssertEqual(rcAPI, 0, outAPI)
        XCTAssertTrue(outAPI.contains("CFG=<unset>"), outAPI)
        try Data(dirB.path.utf8).write(to: routeFile)

        // Loose permission (755) must exit 78 (NOT unbound variable rc=1) in UTF-8 locales too!
        _ = Darwin.chmod(dirB.path, 0o755)
        for loc in ["C", "en_US.UTF-8", "zh_CN.UTF-8"] {
            let (rcPerm, outPerm) = try runShim(locale: loc)
            XCTAssertEqual(rcPerm, 78, "locale=\(loc) out=\(outPerm)")
            XCTAssertTrue(outPerm.contains("要求 700"), outPerm)
        }
        _ = Darwin.chmod(dirB.path, 0o700)

        // Uninstall removes shim, shell blocks, and current-cli-dir while preserving user's .zshenv line
        try CLIRouteShim.uninstall(home: tempHome, supportDirectory: support)
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome))
        XCTAssertFalse(fm.fileExists(atPath: routeFile.path))
        let zshenvUninstalled = try String(contentsOf: zshenv, encoding: .utf8)
        XCTAssertTrue(zshenvUninstalled.contains("export USER_CUSTOM=1"))
        XCTAssertFalse(zshenvUninstalled.contains("_cs_route_path"))
    }

    func testCLIRouteShimPreflightProtectsNonUTF8AndUninstallNeverDeletesDirectories() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("clishim-safety-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        try fm.createDirectory(at: tempHome, withIntermediateDirectories: true)

        // Non-UTF-8 .zshenv must cause install() to fail BEFORE writing shim or overwriting .zshenv
        let zshenv = tempHome.appendingPathComponent(".zshenv")
        let nonUTF8 = Data([0xFF, 0xFE, 0x61, 0x62])
        try nonUTF8.write(to: zshenv)
        XCTAssertThrowsError(try CLIRouteShim.install(home: tempHome))
        XCTAssertEqual(try Data(contentsOf: zshenv), nonUTF8)
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome))
        XCTAssertFalse(fm.fileExists(atPath: CLIRouteShim.shimURL(home: tempHome).path))

        // Uninstall must refuse to delete an unexpected directory at shim or current-cli-dir
        try Data("export KEEP=1\n".utf8).write(to: zshenv)
        let shimDir = CLIRouteShim.shimURL(home: tempHome)
        try fm.createDirectory(at: shimDir.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: shimDir.appendingPathComponent("nested/data.txt"))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: tempHome))
        XCTAssertTrue(fm.fileExists(atPath: shimDir.appendingPathComponent("nested/data.txt").path))
        try fm.removeItem(at: shimDir)

        let support = tempHome.appendingPathComponent("Library/Application Support/ClaudeSwitcher", isDirectory: true)
        let routeAsDir = support.appendingPathComponent("current-cli-dir")
        try fm.createDirectory(at: routeAsDir, withIntermediateDirectories: true)
        try Data("precious2".utf8).write(to: routeAsDir.appendingPathComponent("keep.txt"))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: tempHome, supportDirectory: support))
        XCTAssertTrue(fm.fileExists(atPath: routeAsDir.appendingPathComponent("keep.txt").path))

        // Unclosed start marker followed by user config and a closed block must NEVER eat user lines
        let malformedZsh = "\(CLIRouteShim.v2StartMarker)\nexport USER_MUST_SURVIVE=1\n\(CLIRouteShim.v2StartMarker)\n_cs_route_path\n\(CLIRouteShim.v2EndMarker)\n"
        try Data(malformedZsh.utf8).write(to: zshenv)
        try CLIRouteShim.install(home: tempHome)
        let afterReinstall = try String(contentsOf: zshenv, encoding: .utf8)
        XCTAssertTrue(afterReinstall.contains("export USER_MUST_SURVIVE=1"), afterReinstall)
    }

    func testUpgradeMigrationPreservesExistingSymlinksAcrossAccountsAndAllowsLaterExplicitRevoke() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-upgrade-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        let support = tempHome.appendingPathComponent("Library/Application Support/ClaudeSwitcher", isDirectory: true)
        let sharingFile = support.appendingPathComponent("cli-sharing.json")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)

        // Seed realistic ~/.claude workspace (matching lqq's pre-upgrade setup)
        for dir in ["projects/matchat", "rules", "skills", "plugins", "sessions", "session-env", "file-history", "paste-cache"] {
            try fm.createDirectory(at: defaultClaude.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try Data("{\"msg\":\"existing-desktop-session\"}\n".utf8)
            .write(to: defaultClaude.appendingPathComponent("projects/matchat/8a9a5abb.jsonl"))
        try Data("# Global\n".utf8).write(to: defaultClaude.appendingPathComponent("CLAUDE.md"))
        try Data("line1\n".utf8).write(to: defaultClaude.appendingPathComponent("history.jsonl"))
        let safeSettings = "{\"env\":{\"HTTPS_PROXY\":\"http://127.0.0.1:1082\"},\"hooks\":{}}\n"
        try Data(safeSettings.utf8).write(to: defaultClaude.appendingPathComponent("settings.json"))

        // Pre-populate two isolated directories (A & B) with pre-upgrade symlinks and NO cli-sharing.json
        let dirA = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let dirB = try CLIBinding.directory(for: .isolated, identity: b, home: tempHome)
        let root = dirA.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(root.path, 0o700)
        let legacyNames = ["projects", "CLAUDE.md", "rules", "skills", "plugins", "sessions", "session-env", "file-history", "history.jsonl", "settings.json"]
        for iso in [dirA, dirB] {
            try fm.createDirectory(at: iso, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = Darwin.chmod(iso.path, 0o700)
            for name in legacyNames {
                try fm.createSymbolicLink(atPath: iso.appendingPathComponent(name).path,
                                          withDestinationPath: defaultClaude.appendingPathComponent(name).path)
            }
        }

        // 1. Even calling prepareIsolatedDirectory with .disabled BEFORE migration MUST NOT delete pre-existing symlinks!
        try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: .disabled)
        for name in legacyNames {
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dirA.appendingPathComponent(name).path),
                           defaultClaude.appendingPathComponent(name).path,
                           "Pre-existing unmanaged symlink \(name) must never be torn down on default .disabled")
        }

        // 2. Run one-time upgrade migration -> adopts all existing entries into cli-sharing.json with notice flag
        let migrated = try CLIRoute.migrateLegacySharedSymlinksIfNeeded(home: tempHome, preferencesFile: sharingFile)
        XCTAssertTrue(migrated.enabled)
        XCTAssertTrue(migrated.migratedFromLegacy)
        XCTAssertTrue(migrated.migrationNoticePending)
        XCTAssertTrue(migrated.entries.contains(.projects))
        XCTAssertTrue(migrated.entries.contains(.settings))
        XCTAssertTrue(migrated.entries.contains(.sessions))
        XCTAssertTrue(migrated.entries.contains(.plugins))
        XCTAssertTrue(migrated.entries.contains(.sessionEnv))
        XCTAssertTrue(fm.fileExists(atPath: sharingFile.path))

        // 3. Running prepareIsolatedDirectory with migrated prefs keeps every link intact & upgrades settings.json to verified 0600 snapshot
        try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: migrated)
        try CLIRoute.prepareIsolatedDirectory(dirB, home: tempHome, sharing: migrated)
        for iso in [dirA, dirB] {
            XCTAssertTrue(fm.fileExists(atPath: iso.appendingPathComponent("projects/matchat/8a9a5abb.jsonl").path))
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: iso.appendingPathComponent("projects").path),
                           defaultClaude.appendingPathComponent("projects").path)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: iso.appendingPathComponent("sessions").path),
                           defaultClaude.appendingPathComponent("sessions").path)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: iso.appendingPathComponent("plugins").path),
                           defaultClaude.appendingPathComponent("plugins").path)
            XCTAssertEqual(try String(contentsOf: iso.appendingPathComponent("settings.json"), encoding: .utf8), safeSettings)
            XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: iso.appendingPathComponent("settings.json").path))
        }

        // 4. Subsequent explicit user disable revokes ALL adopted links & snapshots across BOTH accounts
        try CLIRoute.syncAllIsolatedDirectories(home: tempHome, sharing: .disabled)
        for iso in [dirA, dirB] {
            for name in legacyNames {
                XCTAssertNil(try? fm.attributesOfItem(atPath: iso.appendingPathComponent(name).path),
                             "Adopted entry \(name) should be revoked after explicit user disable")
            }
        }
        // Originals in ~/.claude remain 100% untouched
        XCTAssertTrue(fm.fileExists(atPath: defaultClaude.appendingPathComponent("projects/matchat/8a9a5abb.jsonl").path))
        XCTAssertEqual(try String(contentsOf: defaultClaude.appendingPathComponent("settings.json"), encoding: .utf8), safeSettings)
    }

    func testUpgradeMigrationExcludesBlockedSettingsWithoutDeletingUserSymlink() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-upgrade-auth-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        let support = tempHome.appendingPathComponent("Library/Application Support/ClaudeSwitcher", isDirectory: true)
        let sharingFile = support.appendingPathComponent("cli-sharing.json")
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try Data("{\"env\":{\"ANTHROPIC_BASE_URL\":\"https://override.invalid\"}}\n".utf8)
            .write(to: defaultClaude.appendingPathComponent("settings.json"))

        let dirA = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let root = dirA.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(root.path, 0o700)
        _ = Darwin.chmod(dirA.path, 0o700)
        try fm.createSymbolicLink(atPath: dirA.appendingPathComponent("projects").path,
                                  withDestinationPath: defaultClaude.appendingPathComponent("projects").path)
        try fm.createSymbolicLink(atPath: dirA.appendingPathComponent("settings.json").path,
                                  withDestinationPath: defaultClaude.appendingPathComponent("settings.json").path)

        let migrated = try CLIRoute.migrateLegacySharedSymlinksIfNeeded(home: tempHome, preferencesFile: sharingFile)
        XCTAssertTrue(migrated.enabled)
        XCTAssertTrue(migrated.entries.contains(.projects))
        XCTAssertFalse(migrated.entries.contains(.settings))
        // Pre-existing unmanaged settings.json symlink is NOT silently deleted behind user's back
        try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: migrated)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dirA.appendingPathComponent("settings.json").path),
                       defaultClaude.appendingPathComponent("settings.json").path)
    }
}
