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
        if [ "$*" = "auth status" ]; then
          printf '{"loggedIn":true,"authMethod":"claude.ai","configDirectory":"%s","accountId":"22222222-2222-2222-2222-222222222222","orgId":"org-b"}' "$cfg"
          exit 0
        fi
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

        try CLIRouteShim.install(home: tempHome, environment: [:], source: launchFixtureScript)
        XCTAssertTrue(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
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

        let desktop = support.deletingLastPathComponent().appendingPathComponent("Claude")
        let profiles = support.deletingLastPathComponent().appendingPathComponent("Claude-Profiles")
        try fm.createDirectory(at: desktop, withIntermediateDirectories: true)
        try fm.createDirectory(at: profiles, withIntermediateDirectories: true)
        try Data("B".utf8).write(to: profiles.appendingPathComponent(".current"))
        let config = try CLIJSON.encode(["lastKnownAccountUuid": b.accountID!, "oauth:tokenCacheV2": "fiction"])
        try config.write(to: desktop.appendingPathComponent("config.json"))
        let mode = desktop.appendingPathComponent("claude_desktop_config.json")
        let binding = CLIBinding(identity: b, choice: .isolated, directory: dirB)
        func publish() throws {
            let text = try CLILaunchRoute.contents(binding: binding, profile: "B", home: tempHome, version: { "19.9903.1" })
            try CLIPrivateFile.write(Data(text.utf8), to: routeFile)
        }

        func runShim(locale: String?, extraEnv: [String: String] = [:], args: [String] = []) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = CLIRouteShim.shimURL(home: tempHome)
            process.arguments = args
            process.currentDirectoryURL = tempHome
            var env: [String: String] = ["HOME": tempHome.path, "PATH": "/usr/bin:/bin", "FIXTURE_HOME": tempHome.path]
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
        try CLIPrivateFile.write(Data(CLIRoute.invalidRouteSentinel.utf8), to: routeFile)
        for loc in [Optional("C"), nil, "en_US.UTF-8", "zh_CN.UTF-8"] {
            let (rc, out) = try runShim(locale: loc)
            XCTAssertEqual(rc, 78, "locale=\(loc ?? "<empty>") out=\(out)")
            XCTAssertFalse(out.contains("CFG="))
        }

        // Legacy rc.14 shell carrying CLAUDE_CONFIG_DIR == CLAUDE_SWITCHER_ROUTE MUST hit INVALID -> rc=78
        try CLIPrivateFile.write(Data(CLIRoute.invalidRouteSentinel.utf8), to: routeFile)
        let (rcLegacyInv, _) = try runShim(locale: "en_US.UTF-8",
                                           extraEnv: ["CLAUDE_CONFIG_DIR": dirB.path, "CLAUDE_SWITCHER_ROUTE": dirB.path])
        XCTAssertEqual(rcLegacyInv, 78)

        // Missing route file while cli-bindings.json exists -> rc=78 with uninstall recovery hint
        try fm.removeItem(at: routeFile)
        let (rcMissing, outMissing) = try runShim(locale: "en_US.UTF-8")
        XCTAssertEqual(rcMissing, 78)
        XCTAssertTrue(outMissing.contains("claude-switcher-route"))

        // E2E Gate 2: Route to Account B -> B cannot read A's unauthorized projects or auth settings
        try publish()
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
        try CLIJSON.encode(["deploymentMode": "3p"]).write(to: mode)
        try CLIPrivateFile.write(Data(CLILaunchRoute.apiContents(home: tempHome).utf8), to: routeFile)
        let (rcAPI, outAPI) = try runShim(locale: "en_US.UTF-8", extraEnv: ["ANTHROPIC_API_KEY": "sk-api"])
        XCTAssertEqual(rcAPI, 0, outAPI)
        XCTAssertTrue(outAPI.contains("CFG=<unset>"), outAPI)
        try fm.removeItem(at: mode)
        try publish()

        // Loose permission (755) must exit 78 (NOT unbound variable rc=1) in UTF-8 locales too!
        _ = Darwin.chmod(dirB.path, 0o755)
        for loc in ["C", "en_US.UTF-8", "zh_CN.UTF-8"] {
            let (rcPerm, outPerm) = try runShim(locale: loc)
            XCTAssertEqual(rcPerm, 78, "locale=\(loc) out=\(outPerm)")
            XCTAssertTrue(outPerm.contains("要求 700"), outPerm)
        }
        _ = Darwin.chmod(dirB.path, 0o700)

        // Uninstall removes shim, shell blocks, and current-cli-dir while preserving user's .zshenv line
        try CLIRouteShim.uninstall(home: tempHome, supportDirectory: support, environment: [:])
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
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
        XCTAssertThrowsError(try CLIRouteShim.install(home: tempHome, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: zshenv), nonUTF8)
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
        XCTAssertFalse(fm.fileExists(atPath: CLIRouteShim.shimURL(home: tempHome).path))

        // Uninstall must refuse to delete an unexpected directory at shim or current-cli-dir
        try Data("export KEEP=1\n".utf8).write(to: zshenv)
        let shimDir = CLIRouteShim.shimURL(home: tempHome)
        try fm.createDirectory(at: shimDir.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try Data("precious".utf8).write(to: shimDir.appendingPathComponent("nested/data.txt"))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: tempHome, environment: [:]))
        XCTAssertTrue(fm.fileExists(atPath: shimDir.appendingPathComponent("nested/data.txt").path))
        try fm.removeItem(at: shimDir)

        let support = tempHome.appendingPathComponent("Library/Application Support/ClaudeSwitcher", isDirectory: true)
        let routeAsDir = support.appendingPathComponent("current-cli-dir")
        try fm.createDirectory(at: routeAsDir, withIntermediateDirectories: true)
        try Data("precious2".utf8).write(to: routeAsDir.appendingPathComponent("keep.txt"))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: tempHome, supportDirectory: support, environment: [:]))
        XCTAssertTrue(fm.fileExists(atPath: routeAsDir.appendingPathComponent("keep.txt").path))

        // Unclosed start marker followed by user config and a closed block must NEVER eat user lines
        let malformedZsh = "\(CLIRouteShim.v2StartMarker)\nexport USER_MUST_SURVIVE=1\n\(CLIRouteShim.v2StartMarker)\n_cs_route_path\n\(CLIRouteShim.v2EndMarker)\n"
        try Data(malformedZsh.utf8).write(to: zshenv)
        try CLIRouteShim.install(home: tempHome, environment: [:])
        let afterReinstall = try String(contentsOf: zshenv, encoding: .utf8)
        XCTAssertTrue(afterReinstall.contains("export USER_MUST_SURVIVE=1"), afterReinstall)
    }

    func testUpgradePreservesPreexistingSymlinksWithoutWideningToOtherAccounts() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-upgrade-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)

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

        // Account A has pre-upgrade symlinks; Account B has NONE (must NOT receive A's symlinks!)
        let dirA = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let dirB = try CLIBinding.directory(for: .isolated, identity: b, home: tempHome)
        let root = dirA.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(root.path, 0o700)
        _ = Darwin.chmod(dirA.path, 0o700)
        _ = Darwin.chmod(dirB.path, 0o700)
        let legacyNames = ["projects", "CLAUDE.md", "rules", "skills", "plugins", "sessions", "session-env", "file-history", "history.jsonl", "settings.json"]
        for name in legacyNames {
            try fm.createSymbolicLink(atPath: dirA.appendingPathComponent(name).path,
                                      withDestinationPath: defaultClaude.appendingPathComponent(name).path)
        }

        // 1. Read-only detector reports preexisting symlinks without mutating disk
        XCTAssertTrue(CLIRoute.hasPreexistingSharedSymlinks(home: tempHome))

        let baseline = CLIRoute.sharedLinks(home: tempHome)
        XCTAssertEqual(baseline.existing, Dictionary(uniqueKeysWithValues: legacyNames.map { ($0, 1) }))
        XCTAssertTrue(baseline.managed.isEmpty)
        XCTAssertFalse(baseline.incomplete)
        XCTAssertNil(baseline.existing["paste-cache"], "a history link alone must not imply shared paste data")

        // 2. Automatic prepareIsolatedDirectory under default .disabled MUST preserve ALL of A's symlinks
        //    (including safe settings.json) AND create ZERO symlinks in B (no widening!)
        try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: .disabled)
        try CLIRoute.prepareIsolatedDirectory(dirB, home: tempHome, sharing: .disabled)
        for name in legacyNames {
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dirA.appendingPathComponent(name).path),
                           defaultClaude.appendingPathComponent(name).path,
                           "Pre-existing symlink \(name) in A must remain intact on upgrade")
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: dirB.path).isEmpty,
                      "Upgrade must never widen A's pre-existing symlinks into B")
        XCTAssertNil(try? fm.attributesOfItem(atPath: dirA.appendingPathComponent("paste-cache").path),
                     "Upgrade must not create paste-cache in A when not previously linked")
        XCTAssertEqual(CLIRoute.sharedLinks(home: tempHome), baseline)
        try CLIRoute.syncAllIsolatedDirectories(home: tempHome, sharing: .init(enabled: true, entries: [.projects]))
        let mixed = CLIRoute.sharedLinks(home: tempHome)
        XCTAssertEqual(mixed.existing, baseline.existing)
        XCTAssertEqual(mixed.managed, ["projects": 1], "only B's new link belongs to Switcher")
        try CLIRoute.syncAllIsolatedDirectories(home: tempHome, sharing: .disabled)
        XCTAssertEqual(CLIRoute.sharedLinks(home: tempHome), baseline)
    }

    func testSharedLinksInspectOnlyKnownLinksWithoutFollowingForeignDirectories() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        XCTAssertEqual(CLIRoute.sharedLinks(home: temp), .init())
        XCTAssertFalse(fm.fileExists(atPath: temp.path))
        let source = temp.appendingPathComponent(".claude/skills")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let dir = try CLIBinding.directory(for: .isolated, identity: a, home: temp)
        try CLIRoute.prepareIsolatedDirectory(dir, home: temp)
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("skills").path, withDestinationPath: "../../.claude/skills")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("plugins"), withDestinationURL: source)
        try fm.createSymbolicLink(at: dir.appendingPathComponent(".claude.json"), withDestinationURL: source)
        try fm.createSymbolicLink(at: dir.deletingLastPathComponent().appendingPathComponent("foreign"), withDestinationURL: dir)
        XCTAssertEqual(CLIRoute.sharedLinks(home: temp).existing, ["skills": 1])
        try fm.removeItem(at: source)
        let missing = CLIRoute.sharedLinks(home: temp)
        XCTAssertTrue(missing.incomplete)
        XCTAssertTrue(missing.existing.isEmpty)
    }

    func testPreexistingPoisonedSettingsSymlinkBlocksRouteWithoutDeletingUserLink() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-upgrade-auth-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let defaultClaude = tempHome.appendingPathComponent(".claude", isDirectory: true)
        try fm.createDirectory(at: defaultClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try Data("{\"env\":{\"ANTHROPIC_BASE_URL\":\"https://override.invalid\"}}\n".utf8)
            .write(to: defaultClaude.appendingPathComponent("settings.json"))

        let dirA = try CLIBinding.directory(for: .isolated, identity: a, home: tempHome)
        let root = dirA.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(root.path, 0o700)
        _ = Darwin.chmod(dirA.path, 0o700)
        try fm.createSymbolicLink(atPath: dirA.appendingPathComponent("settings.json").path,
                                  withDestinationPath: defaultClaude.appendingPathComponent("settings.json").path)

        // Even under .disabled, a pre-existing settings.json symlink (absolute OR relative) to
        // auth-overridden settings MUST fail closed while leaving the user's symlink intact.
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: .disabled))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dirA.appendingPathComponent("settings.json").path),
                       defaultClaude.appendingPathComponent("settings.json").path)

        try fm.removeItem(at: dirA.appendingPathComponent("settings.json"))
        try fm.createSymbolicLink(atPath: dirA.appendingPathComponent("settings.json").path,
                                  withDestinationPath: "../../.claude/settings.json")
        XCTAssertThrowsError(try CLIRoute.prepareIsolatedDirectory(dirA, home: tempHome, sharing: .disabled))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dirA.appendingPathComponent("settings.json").path),
                       "../../.claude/settings.json")
    }

    func testResolveDetailedReportsIdentityConflictAndUnreadableMetadata() throws {
        let home = URL(fileURLWithPath: "/Users/example")
        let keyedA = try CLIBinding.directory(for: .isolated, identity: a, home: home)
        let bindingA = CLIBinding(identity: a, choice: .isolated, directory: keyedA)

        // Bound directory polluted with Account B's oauthAccount -> structured identity conflict
        let conflict = CLIRoute.resolveDetailed(identity: a, binding: bindingA, home: home,
                                                keyedIsolated: keyedA, keyedExists: true,
                                                legacyIsolated: nil, legacyExists: false,
                                                isolatedMetadata: .identity(b), defaultMetadata: .missing)
        switch conflict {
        case .failure(.identityConflict(let dir, let expected, let observed)):
            XCTAssertEqual(dir, keyedA)
            XCTAssertEqual(expected, a)
            XCTAssertEqual(observed, b)
            let desc = CLIRoute.ResolutionFailure.identityConflict(directory: dir, expected: expected, observed: observed).localizedDescription
            XCTAssertTrue(desc.contains("a@example.test"), desc)
            XCTAssertTrue(desc.contains("b@example.test"), desc)
            XCTAssertTrue(desc.contains(keyedA.lastPathComponent), desc)
        default:
            XCTFail("Expected identityConflict failure, got \(conflict)")
        }

        // Same account ID but different organization ID -> reports organization mismatch clearly
        let sameAccountOtherOrg = CLIIdentity(accountID: a.accountID, organizationID: "org-other", email: a.email)
        let orgConflict = CLIRoute.resolveDetailed(identity: a, binding: bindingA, home: home,
                                                   keyedIsolated: keyedA, keyedExists: true,
                                                   legacyIsolated: nil, legacyExists: false,
                                                   isolatedMetadata: .identity(sameAccountOtherOrg), defaultMetadata: .missing)
        if case .failure(let failure) = orgConflict {
            XCTAssertTrue(failure.localizedDescription.contains("org-other"), failure.localizedDescription)
            XCTAssertTrue(failure.localizedDescription.contains("org-a"), failure.localizedDescription)
        } else {
            XCTFail("Expected org conflict failure, got \(orgConflict)")
        }

        // Unreadable .claude.json -> structured unreadableMetadata failure
        let unreadable = CLIRoute.resolveDetailed(identity: a, binding: bindingA, home: home,
                                                  keyedIsolated: keyedA, keyedExists: true,
                                                  legacyIsolated: nil, legacyExists: false,
                                                  isolatedMetadata: .unreadable, defaultMetadata: .missing)
        XCTAssertEqual(unreadable, .failure(.unreadableMetadata(directory: keyedA)))

        // Missing metadata -> success with observedIdentity == nil (truthful diagnostic)
        let missingMeta = CLIRoute.resolveDetailed(identity: a, binding: bindingA, home: home,
                                                   keyedIsolated: keyedA, keyedExists: true,
                                                   legacyIsolated: nil, legacyExists: false,
                                                   isolatedMetadata: .missing, defaultMetadata: .missing)
        XCTAssertEqual(missingMeta, .success(CLIRoute.DetailedResolution(
            resolution: CLIRoute.Resolution(choice: .isolated, directory: keyedA),
            observedIdentity: nil
        )))

        // Matching identity -> success carrying observedIdentity == a
        let matched = CLIRoute.resolveDetailed(identity: a, binding: bindingA, home: home,
                                               keyedIsolated: keyedA, keyedExists: true,
                                               legacyIsolated: nil, legacyExists: false,
                                               isolatedMetadata: .identity(a), defaultMetadata: .missing)
        XCTAssertEqual(matched, .success(CLIRoute.DetailedResolution(
            resolution: CLIRoute.Resolution(choice: .isolated, directory: keyedA),
            observedIdentity: a
        )))
    }

    func testRouteStatusReceiptAndShimReasonReportingAndUninstallCleanup() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("cliroute-diag-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        let support = tempHome.appendingPathComponent("Library/Application Support/ClaudeSwitcher", isDirectory: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(support.path, 0o700)

        let fakeBin = tempHome.appendingPathComponent(".local/bin", isDirectory: true)
        try fm.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let fakeClaude = fakeBin.appendingPathComponent("claude")
        try Data("#!/bin/sh\necho OK\n".utf8).write(to: fakeClaude)
        _ = Darwin.chmod(fakeClaude.path, 0o755)

        try CLIRouteShim.install(home: tempHome, environment: [:], source: launchFixtureScript)
        let routeFile = support.appendingPathComponent("current-cli-dir")
        let statusFile = support.appendingPathComponent(CLIRoute.statusFilename)
        let reasonFile = support.appendingPathComponent(CLIRoute.reasonFilename)
        try CLIPrivateFile.write(Data(CLIRoute.invalidRouteSentinel.utf8), to: routeFile)

        // Write invalid diagnostic status with embedded newline, ESC C0, and U+009B C1 control chars (must sanitize all)
        let invalidStatus = CLIRoute.RouteStatus(
            state: .invalid,
            reason: "目录 4f03b275 登录冲突\n\u{001B}[31m\u{009B}请核对账号",
            directory: "/Users/example/.claude-switcher-cli/4f03b275",
            expected: a,
            observed: b,
            writerPID: 59031,
            writerApp: "dev.claudeswitcher.candidate"
        )
        try CLIRoute.writeStatus(invalidStatus, in: support)

        let statusAttr = try fm.attributesOfItem(atPath: statusFile.path)
        XCTAssertEqual((statusAttr[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let decodedInvalid = try JSONDecoder().decode(CLIRoute.RouteStatus.self, from: Data(contentsOf: statusFile))
        XCTAssertEqual(decodedInvalid.expectedOrganizationID, "org-a")
        XCTAssertEqual(decodedInvalid.observedOrganizationID, "org-b")
        let reasonText = try String(contentsOf: reasonFile, encoding: .utf8)
        XCTAssertFalse(reasonText.contains("\n"))
        XCTAssertFalse(reasonText.contains("\u{001B}"))
        XCTAssertFalse(reasonText.contains("\u{009B}"))
        XCTAssertTrue(reasonText.contains("pid=59031"), reasonText)
        XCTAssertTrue(reasonText.contains("4f03b275"), reasonText)

        // Idempotent semantic re-write must not replace verified 0600 status file inode
        var firstStat = stat()
        XCTAssertEqual(Darwin.lstat(statusFile.path, &firstStat), 0)
        try CLIRoute.writeStatus(invalidStatus, in: support)
        var secondStat = stat()
        XCTAssertEqual(Darwin.lstat(statusFile.path, &secondStat), 0)
        XCTAssertEqual(firstStat.st_ino, secondStat.st_ino)

        // Loose 0644 status file MUST NOT bypass writeStatus dedup (must be replaced with 0600)
        _ = Darwin.chmod(statusFile.path, 0o644)
        try CLIRoute.writeStatus(invalidStatus, in: support)
        let hardenedAttr = try fm.attributesOfItem(atPath: statusFile.path)
        XCTAssertEqual((hardenedAttr[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // FIFO at status file must never block writeStatus (replaced cleanly with 0600 regular file)
        try fm.removeItem(at: statusFile)
        XCTAssertEqual(Darwin.mkfifo(statusFile.path, 0o600), 0)
        try CLIRoute.writeStatus(invalidStatus, in: support)
        var fifoAfter = stat()
        XCTAssertEqual(Darwin.lstat(statusFile.path, &fifoAfter), 0)
        XCTAssertEqual(fifoAfter.st_mode & S_IFMT, S_IFREG)

        func runShim(locale: String) throws -> (Int32, String) {
            let p = Process()
            p.executableURL = CLIRouteShim.shimURL(home: tempHome)
            p.currentDirectoryURL = tempHome
            p.environment = [
                "FIXTURE_HOME": tempHome.path,
                "HOME": tempHome.path,
                "PATH": "/usr/bin:/bin",
                "LC_ALL": locale,
                "CLAUDE_SWITCHER_SUPPORT_DIR": support.path,
                "CLAUDE_SWITCHER_REAL_BIN": fakeClaude.path,
            ]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        // Shim must surface exact reason, writer PID, and status JSON path on rc=78, stripping C1 bytes too
        try Data("中文\u{001B}[31m\u{009B}pid=59031\n".utf8).write(to: reasonFile)
        _ = Darwin.chmod(reasonFile.path, 0o600)
        for loc in ["C", "en_US.UTF-8", "zh_CN.UTF-8"] {
            let (rc, out) = try runShim(locale: loc)
            XCTAssertEqual(rc, 78, "locale=\(loc) out=\(out)")
            XCTAssertTrue(out.contains("pid=59031"), "locale=\(loc) out=\(out)")
            XCTAssertFalse(out.contains("\u{001B}"), "locale=\(loc) out=\(out)")
            XCTAssertFalse(out.contains("\u{009B}"), "locale=\(loc) out=\(out)")
            XCTAssertTrue(out.contains(CLIRoute.statusFilename), "locale=\(loc) out=\(out)")
        }

        // Missing route file while status file exists (even without cli-bindings.json) MUST fail closed (rc=78)
        try fm.removeItem(at: routeFile)
        let (rcMissingWithStatus, outMissingWithStatus) = try runShim(locale: "en_US.UTF-8")
        XCTAssertEqual(rcMissingWithStatus, 78, outMissingWithStatus)
        try CLIPrivateFile.write(Data(CLIRoute.invalidRouteSentinel.utf8), to: routeFile)

        // Loose-permission (0644) reason file must be ignored by shim (falls back to generic message)
        _ = Darwin.chmod(reasonFile.path, 0o644)
        let (rcLoose, outLoose) = try runShim(locale: "en_US.UTF-8")
        XCTAssertEqual(rcLoose, 78)
        XCTAssertFalse(outLoose.contains("pid=59031"), outLoose)
        XCTAssertTrue(outLoose.contains("当前 CLI 路由准备未完成或已失效"), outLoose)

        // Symlinked reason file pointing to a unique first-line secret must be ignored safely
        let secretTarget = tempHome.appendingPathComponent("secret-first-line.txt")
        try Data("UNIQUE_SYMLINK_SECRET_LINE\n".utf8).write(to: secretTarget)
        _ = Darwin.chmod(secretTarget.path, 0o600)
        try fm.removeItem(at: reasonFile)
        try fm.createSymbolicLink(atPath: reasonFile.path, withDestinationPath: secretTarget.path)
        let (rcSym, outSym) = try runShim(locale: "en_US.UTF-8")
        XCTAssertEqual(rcSym, 78)
        XCTAssertFalse(outSym.contains("UNIQUE_SYMLINK_SECRET_LINE"), outSym)
        XCTAssertTrue(outSym.contains("当前 CLI 路由准备未完成或已失效"), outSym)
        try fm.removeItem(at: reasonFile)

        // Transitioning back to active removes reason file and records active status
        try CLIRoute.writeStatus(invalidStatus, in: support)
        XCTAssertTrue(fm.fileExists(atPath: reasonFile.path))
        let activeStatus = CLIRoute.RouteStatus(state: .active, directory: "/Users/example/.claude", writerPID: 59031)
        try CLIRoute.writeStatus(activeStatus, in: support)
        XCTAssertFalse(fm.fileExists(atPath: reasonFile.path))
        let decoded = try JSONDecoder().decode(CLIRoute.RouteStatus.self, from: Data(contentsOf: statusFile))
        XCTAssertEqual(decoded.state, .active)

        // Uninstall removes route file + both diagnostic files
        try CLIRoute.writeStatus(invalidStatus, in: support)
        try CLIRouteShim.uninstall(home: tempHome, supportDirectory: support, environment: [:])
        XCTAssertFalse(fm.fileExists(atPath: routeFile.path))
        XCTAssertFalse(fm.fileExists(atPath: reasonFile.path))
        XCTAssertFalse(fm.fileExists(atPath: statusFile.path))

        // Core uninstall must still succeed cleanly even if auxiliary reason path is an unexpected directory
        try CLIRouteShim.install(home: tempHome, environment: [:])
        try CLIPrivateFile.write(Data(CLIRoute.invalidRouteSentinel.utf8), to: routeFile)
        try fm.createDirectory(at: reasonFile, withIntermediateDirectories: true)
        try CLIRouteShim.uninstall(home: tempHome, supportDirectory: support, environment: [:])
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
        XCTAssertFalse(fm.fileExists(atPath: routeFile.path))
        XCTAssertTrue(fm.fileExists(atPath: reasonFile.path))
    }

    func testLegacyV1ZshenvAutoMigrationAndShimRefreshSafety() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("clishim-migrate-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }
        try fm.createDirectory(at: tempHome, withIntermediateDirectories: true)

        let zshenv = tempHome.appendingPathComponent(".zshenv")

        // Non-UTF-8 .zshenv must throw during migration instead of silently returning false
        try Data([0xFF, 0xFE, 0x61]).write(to: zshenv)
        XCTAssertThrowsError(try CLIRouteShim.migrateLegacyV1IfNeeded(home: tempHome, environment: [:]))

        let legacyV1 = """
        export MY_CUSTOM_VAR=keep_me
        # >>> Claude Switcher CLI routing (delete this block to undo) >>>
        if [[ -z "${CLAUDE_CONFIG_DIR-}" && -r "$HOME/Library/Application Support/ClaudeSwitcher/current-cli-dir" ]]; then
          export CLAUDE_CONFIG_DIR="/tmp/old"
        fi
        # <<< Claude Switcher CLI routing <<<
        """
        try Data(legacyV1.utf8).write(to: zshenv)

        // Detects v1 legacy block before migration
        XCTAssertTrue(CLIRouteShim.hasLegacyV1Block(home: tempHome, environment: [:]))
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))

        // Auto-migration replaces v1 with v2 PATH shim and preserves user lines
        XCTAssertTrue(try CLIRouteShim.migrateLegacyV1IfNeeded(home: tempHome, environment: [:]))
        XCTAssertFalse(CLIRouteShim.hasLegacyV1Block(home: tempHome, environment: [:]))
        XCTAssertTrue(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
        XCTAssertFalse(try CLIRouteShim.migrateLegacyV1IfNeeded(home: tempHome, environment: [:]))

        let migratedZsh = try String(contentsOf: zshenv, encoding: .utf8)
        XCTAssertTrue(migratedZsh.contains("export MY_CUSTOM_VAR=keep_me"), migratedZsh)
        XCTAssertFalse(migratedZsh.contains("export CLAUDE_CONFIG_DIR="), migratedZsh)
        XCTAssertTrue(migratedZsh.contains(CLIRouteShim.v2StartMarker), migratedZsh)

        // The v2 compatibility entry point never silently replaces an installed script.
        let shim = CLIRouteShim.shimURL(home: tempHome)
        XCTAssertFalse(try CLIRouteShim.refreshShimIfInstalled(home: tempHome, environment: [:]))
        let previous = Data(CLIRouteShim.scriptSource(executable: tempHome.appendingPathComponent("Old App's Path")).utf8)
        try previous.write(to: shim)
        _ = Darwin.chmod(shim.path, 0o755)
        XCTAssertTrue(CLIRouteShim.needsUpgrade(home: tempHome))
        try Data((legacyV1 + "\n" + migratedZsh).utf8).write(to: zshenv)
        let before = try fm.attributesOfItem(atPath: shim.path)[.systemFileNumber] as? NSNumber
        XCTAssertTrue(try CLIRouteShim.migrateLegacyV1IfNeeded(home: tempHome, environment: [:]))
        XCTAssertFalse(CLIRouteShim.hasLegacyV1Block(home: tempHome, environment: [:]))
        XCTAssertEqual(try fm.attributesOfItem(atPath: shim.path)[.systemFileNumber] as? NSNumber, before)
        XCTAssertEqual(try Data(contentsOf: shim), previous)
        XCTAssertFalse(try CLIRouteShim.refreshShimIfInstalled(home: tempHome, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.install(home: tempHome, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: shim), previous)
        try CLIRouteShim.install(home: tempHome, environment: [:], confirmUpgrade: true)
        XCTAssertEqual(try Data(contentsOf: shim), Data(CLIRouteShim.scriptSource.utf8))
        XCTAssertFalse(try CLIRouteShim.refreshShimIfInstalled(home: tempHome, environment: [:]))

        // A copied header is insufficient for refresh, confirmed upgrade or uninstall.
        let edited = Data("#!/bin/sh\n\(CLIRouteShim.shimSignatureHeader)\necho old-shim\n".utf8)
        try edited.write(to: shim)
        XCTAssertThrowsError(try CLIRouteShim.refreshShimIfInstalled(home: tempHome, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.install(home: tempHome, environment: [:], confirmUpgrade: true))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: tempHome, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: shim), edited)

        // Foreign (non-Switcher) binary must be rejected by isInstalled, refresh, install, and uninstall
        let foreignBinary = Data("#!/bin/sh\necho native-claude\n".utf8)
        try foreignBinary.write(to: shim)
        _ = Darwin.chmod(shim.path, 0o755)
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.refreshShimIfInstalled(home: tempHome, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.install(home: tempHome, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.uninstall(home: tempHome, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: shim), foreignBinary)

        // Refresh and isInstalled must REFUSE a symlinked bin directory pointing at a real bin dir
        let realNativeDir = tempHome.appendingPathComponent("real-bin", isDirectory: true)
        try fm.createDirectory(at: realNativeDir, withIntermediateDirectories: true)
        let nativeClaude = realNativeDir.appendingPathComponent("claude")
        try foreignBinary.write(to: nativeClaude)
        _ = Darwin.chmod(nativeClaude.path, 0o755)
        let binDir = CLIRouteShim.binDirectory(home: tempHome)
        try fm.removeItem(at: binDir)
        try fm.createSymbolicLink(atPath: binDir.path, withDestinationPath: realNativeDir.path)
        XCTAssertFalse(CLIRouteShim.isInstalled(home: tempHome, environment: [:]))
        XCTAssertThrowsError(try CLIRouteShim.refreshShimIfInstalled(home: tempHome, environment: [:]))
        XCTAssertEqual(try Data(contentsOf: nativeClaude), foreignBinary)
    }
}
