import XCTest
@testable import SwitcherCore

final class ConfigurationScopeTests: FixtureTest {
    func testCanonicalProfileIdentityAndAliases() {
        let nested = CLIIdentity.profile(["account": ["uuid": "a", "email": "a@example.test"], "organization": ["uuid": "org"]])
        let alternate = CLIIdentity.profile(["account_uuid": "a", "organization_uuid": "org", "email_address": "a@example.test"])
        XCTAssertTrue(nested.isComplete); XCTAssertTrue(nested.samePrincipal(as: alternate))
    }
    func testConflictingProfileIDsRemainUnknown() {
        let identity = CLIIdentity.profile(["account": ["uuid": "a"], "accountUuid": "other", "organization": ["uuid": "org"]])
        XCTAssertFalse(identity.isComplete)
        XCTAssertFalse(CLIIdentity(accountID: "  ", organizationID: "org", email: nil).isComplete)
    }
    func testUUIDCaseDoesNotChangeIdentityButOrganizationDoes() {
        let a = CLIIdentity(accountID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", organizationID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", email: "same@example.test")
        let b = CLIIdentity(accountID: a.accountID!.uppercased(), organizationID: a.organizationID!.uppercased(), email: "other@example.test")
        XCTAssertTrue(a.samePrincipal(as: b))
        XCTAssertFalse(a.samePrincipal(as: CLIIdentity(accountID: a.accountID, organizationID: "other", email: a.email)))
    }
    func testDefaultSubscriptionHasNoOverride() throws {
        let result = AuthenticationConfiguration.inspect(environment: [:], documents: [try CLIJSON.encode([:])])
        XCTAssertTrue(result.allowsSubscriptionMutation)
    }
    func testAPIEnvironmentIsClassifiedWithoutReturningItsContents() {
        let result = AuthenticationConfiguration.inspect(environment: ["ANTHROPIC_AUTH_TOKEN": "fixture-secret"], documents: [])
        XCTAssertTrue(result.otherAuthentication); XCTAssertFalse(result.allowsSubscriptionMutation)
        XCTAssertFalse(result.explanation?.contains("fixture-secret") == true)
    }
    func testFalseCloudFlagsDoNotOverrideSubscription() throws {
        let result = AuthenticationConfiguration.inspect(environment: ["CLAUDE_CODE_USE_BEDROCK": "0"],
            documents: [try CLIJSON.encode(["env": ["CLAUDE_CODE_USE_VERTEX": "false"]])])
        XCTAssertTrue(result.allowsSubscriptionMutation)
        XCTAssertTrue(AuthenticationConfiguration.inspect(environment: ["CLAUDE_CODE_USE_FOUNDRY": "1"], documents: []).otherAuthentication)
    }
    func testSettingsHelperAndEnvironmentOverridesAreDetected() throws {
        for object: [String: Any] in [["apiKeyHelper": "fixture-command"], ["primaryApiKey": "fixture-key"],
                                      ["forceLoginOrgUUID": "org-123"], ["awsAuthRefresh": "cmd"],
                                      ["awsCredentialExport": "cmd"], ["gcpAuthRefresh": "cmd"],
                                      ["otelHeadersHelper": "cmd"],
                                      ["env": ["ANTHROPIC_BASE_URL": "https://fixture.invalid"]],
                                      ["env": ["ANTHROPIC_CUSTOM_HEADERS": "X-Test: 1"]],
                                      ["env": ["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR": "3"]],
                                      ["env": ["CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR": "4"]],
                                      ["env": ["AWS_BEARER_TOKEN_BEDROCK": "tok"]],
                                      ["env": ["CLAUDE_CODE_CLIENT_CERT": "/tmp/cert.pem"]],
                                      ["env": ["CLAUDE_CODE_USE_MANTLE": "1"]],
                                      ["env": ["CLAUDE_CODE_SKIP_BEDROCK_AUTH": "true"]],
                                      ["forceLoginMethod": "gateway"]] {
            let data = try CLIJSON.encode(object)
            XCTAssertTrue(AuthenticationConfiguration.inspect(environment: [:], documents: [data]).otherAuthentication)
            XCTAssertNotNil(AuthenticationConfiguration.settingsShareBlockReason(document: data))
        }
        // Safe proxy + hooks settings remain shareable
        let safe = try CLIJSON.encode(["env": ["HTTPS_PROXY": "http://127.0.0.1:1082", "CLAUDE_CODE_USE_BEDROCK": "0"]])
        XCTAssertTrue(AuthenticationConfiguration.inspect(environment: [:], documents: [safe]).allowsSubscriptionMutation)
        XCTAssertNil(AuthenticationConfiguration.settingsShareBlockReason(document: safe))
        // Malformed JSON fails closed
        XCTAssertNotNil(AuthenticationConfiguration.settingsShareBlockReason(document: Data("bad".utf8)))
    }
    func testCustomStorageRemainsUnsupportedButDefaultFileIsEligibleForValidation() {
        XCTAssertTrue(AuthenticationConfiguration.inspect(environment: ["CLAUDE_CONFIG_DIR": "/fixture"], documents: []).unsupportedStorage)
        XCTAssertTrue(AuthenticationConfiguration.inspect(environment: [:], documents: [], fallbackPresent: true).allowsSubscriptionMutation)
    }
    func testFilePresenceDoesNotProveOrPreventSubscriptionLogin() {
        let result = AuthenticationConfiguration.inspect(environment: [:], documents: [], fallbackPresent: true)
        XCTAssertTrue(result.fileCredentialsPresent); XCTAssertFalse(result.customDirectory)
        XCTAssertNil(result.explanation)
        XCTAssertTrue(result.allowsSubscriptionMutation)
        let custom = AuthenticationConfiguration.inspect(environment: ["CLAUDE_CONFIG_DIR": "/fixture/custom"], documents: [])
        XCTAssertTrue(custom.customDirectory); XCTAssertTrue(custom.explanation?.contains("自定义 CLI 配置目录") == true)
    }
    func testMalformedOrUnreadableSettingsStopMutations() throws {
        for data in [Data("bad".utf8), try CLIJSON.encode(["env": "invalid"]), try CLIJSON.encode(["apiKeyHelper": ["invalid": true]])] {
            let result = AuthenticationConfiguration.inspect(environment: [:], documents: [data])
            XCTAssertTrue(result.malformed); XCTAssertFalse(result.allowsSubscriptionMutation)
        }
        XCTAssertFalse(AuthenticationConfiguration.inspect(environment: [:], documents: [], unreadable: true).allowsSubscriptionMutation)
    }
    func testReadingTemporaryHomeDoesNotUseRealUserOrManagedSettings() throws {
        let home = try directory("home"), cwd = try directory("home/project/nested")
        XCTAssertTrue(AuthenticationConfiguration.read(home: home, cwd: cwd, environment: [:], managedSettings: nil).allowsSubscriptionMutation)
        try writeJSON(["env": ["ANTHROPIC_AUTH_TOKEN": "fake"]], home.appendingPathComponent("project/.claude/settings.local.json"))
        XCTAssertTrue(AuthenticationConfiguration.read(home: home, cwd: cwd, environment: [:], managedSettings: nil).otherAuthentication)
        try writeJSON([:], home.appendingPathComponent(".claude/.credentials.json"))
        let result = AuthenticationConfiguration.read(home: home, cwd: cwd, environment: [:], managedSettings: nil)
        XCTAssertTrue(result.fileCredentialsPresent)
        XCTAssertTrue(result.otherAuthentication)
    }
    func testDesktopDefaultsAndConflicts() throws {
        XCTAssertEqual(DesktopModeInspector.classify([]), .subscription)
        XCTAssertEqual(DesktopModeInspector.classify([try CLIJSON.encode([:])]), .subscription)
        XCTAssertEqual(DesktopModeInspector.classify([try CLIJSON.encode(["deploymentMode": "3p"])]), .api)
        XCTAssertEqual(DesktopModeInspector.classify([try CLIJSON.encode(["deploymentMode": "1p"]), try CLIJSON.encode(["deploymentMode": "3p"])]), .unknown)
        XCTAssertEqual(DesktopModeInspector.classify([Data("bad".utf8)]), .unknown)
        XCTAssertEqual(DesktopModeInspector.classify([try CLIJSON.encode(["deploymentMode": "unexpected"])]), .unknown)
    }
    func testUnknownAndAPIUnmanagedDesktopAreNeverStopped() async {
        for scope in [DesktopProtectionScope.unknown, .api, .subscription] {
            var stopped = false
            _ = await GuardEngine.tick(config: SafetyConfig(enabled: true),
                network: NetworkObservation(proxyConnected: false, tunOnline: false, country: nil),
                stop: { stopped = true; return "closed" }, desktopScope: scope, desktopManaged: false)
            XCTAssertFalse(stopped)
        }
    }
    func testOwnedSubscriptionStopsOnBadNetworkButAPIConfigurationIsExcluded() async {
        var stops = 0
        _ = await GuardEngine.tick(config: SafetyConfig(enabled: true),
            network: NetworkObservation(proxyConnected: false, tunOnline: false, country: nil),
            stop: { stops += 1; return "closed" }, desktopScope: .subscription, desktopManaged: true)
        _ = await GuardEngine.tick(config: SafetyConfig(enabled: true),
            network: NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG"),
            stop: { stops += 1; return "closed" }, desktopScope: .api, desktopManaged: true)
        XCTAssertEqual(stops, 1)
    }
    func testDesktopScopeDoesNotBecomeCLITaskGuard() {
        let config = SafetyConfig(enabled: true), network = NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
        let receipt = GuardReceipt(config: config, decision: SafetyDecision(.allowed), desktopScope: .api)
        XCTAssertEqual(LaunchGate.evaluate(config: config, registered: true, receipt: receipt, network: network).reason, .unsupportedMode)
        XCTAssertTrue(LaunchGate.evaluate(config: config, registered: true, receipt: receipt, network: network, target: .cli).allowed)
    }
    func testSubscriptionUsageCanReadInAPIModeWithoutAdoptingDesktop() {
        let config = SafetyConfig(enabled: true)
        let network = NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
        let receipt = GuardReceipt(config: config, decision: SafetyDecision(.allowed), desktopScope: .api)
        XCTAssertTrue(LaunchGate.evaluate(config: config, registered: true, receipt: receipt,
            network: network, target: .subscriptionUsage, desktopScope: .api).allowed)
        XCTAssertEqual(LaunchGate.evaluate(config: config, registered: true, receipt: receipt,
            network: network, target: .desktop, desktopScope: .api).reason, .unsupportedMode)
        XCTAssertEqual(LaunchGate.evaluate(config: config, registered: true, receipt: receipt,
            network: network, target: .subscriptionUsage, desktopScope: .unknown).reason, .unsupportedMode)
    }
    func testSubscriptionUsageRetainsEveryNetworkAndGuardGateInAPIMode() {
        let config = SafetyConfig(enabled: true)
        let receipt = GuardReceipt(config: config, decision: SafetyDecision(.allowed), desktopScope: .api)
        for (network, reason) in [
            (NetworkObservation(proxyConnected: false, tunOnline: true, country: "SG"), SafetyReason.proxyDisconnected),
            (NetworkObservation(proxyConnected: true, tunOnline: false, country: "SG"), .tunMissing),
            (NetworkObservation(proxyConnected: true, tunOnline: true, country: nil), .countryUnknown),
            (NetworkObservation(proxyConnected: true, tunOnline: true, country: "JP"), .countryMismatch)
        ] {
            XCTAssertEqual(LaunchGate.evaluate(config: config, registered: true, receipt: receipt,
                network: network, target: .subscriptionUsage, desktopScope: .api).reason, reason)
        }
        let good = NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
        XCTAssertEqual(LaunchGate.evaluate(config: config, registered: false, receipt: receipt,
            network: good, target: .subscriptionUsage, desktopScope: .api).reason, .guardUnavailable)
        XCTAssertEqual(LaunchGate.evaluate(config: config, registered: true, receipt: nil,
            network: good, target: .subscriptionUsage, desktopScope: .api).reason, .staleReceipt)
    }
    func testFailedTerminationCannotBeShownAsReadyToOpen() {
        let config = SafetyConfig(enabled: true)
        let receipt = GuardReceipt(config: config, decision: SafetyDecision(.countryUnknown), termination: "failed")
        let result = LaunchGate.evaluate(config: config, registered: true, receipt: receipt,
                                        network: NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG"))
        XCTAssertEqual(result.reason, .terminationFailed)
    }
    func testModeFileGenerationDoesNotReauthorizeAnOldProcessAfterAPIRoundTrip() throws {
        let config = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        try writeJSON(["deploymentMode": "1p"], config)
        let original = DesktopModeInspector.evidence(support: folder)
        XCTAssertEqual(original.scope, .subscription); XCTAssertNotNil(original.revision)
        let session = ManagedDesktopSession(pid: 123, launchedAt: Date(), modeRevision: original.revision)
        XCTAssertTrue(session.authorizes(original))
        try Data("{\"deploymentMode\":\"3p\"}".utf8).write(to: config, options: .atomic)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        try Data("{\"deploymentMode\":\"1p\"}".utf8).write(to: config, options: .atomic)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
    }
    func testProcessRecordRequiresSameLifetimeNotJustPID() {
        let date = Date(), record = ManagedDesktopSession(pid: 123, launchedAt: Date())
        let fixed = ManagedDesktopSession(pid: 123, launchedAt: date)
        XCTAssertTrue(fixed.matches(pid: 123, launchedAt: date))
        XCTAssertFalse(record.matches(pid: 123, launchedAt: date.addingTimeInterval(1)))
        XCTAssertFalse(fixed.matches(pid: 124, launchedAt: date))
        XCTAssertFalse(fixed.matches(pid: 123, launchedAt: nil))
    }
    func testEvenIdenticalConfigurationRewriteRequiresExplicitReadoption() throws {
        let config = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        try writeJSON(["deploymentMode": "1p"], config)
        let original = DesktopModeInspector.evidence(support: folder)
        let session = ManagedDesktopSession(pid: 123, launchedAt: Date(), modeRevision: original.revision)
        let bytes = try Data(contentsOf: config)
        try bytes.write(to: config, options: .atomic)
        let rewritten = DesktopModeInspector.evidence(support: folder)
        XCTAssertEqual(rewritten.scope, .subscription)
        XCTAssertFalse(session.authorizes(rewritten))
    }

    func testOrdinaryPreferencesRewriteKeepsSameDesktopWithUnchangedExplicitMarker() async throws {
        let preferences = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        let marker = folder.appendingPathComponent("Claude-3p/claude_desktop_config.json")
        try writeJSON(["locale": "en"], preferences)
        try writeJSON(["deploymentMode": "1p"], marker)
        let before = DesktopModeInspector.evidence(support: folder), launchedAt = Date()
        XCTAssertNotNil(before.subscriptionModeMarker)
        let session = ManagedDesktopSession(pid: 123, launchedAt: launchedAt, modeRevision: before.revision,
                                            subscriptionModeMarker: before.subscriptionModeMarker)
        // Both an identical atomic replacement and an edit of ordinary preferences
        // are real causes of the old false revocation.
        try Data(contentsOf: preferences).write(to: preferences, options: .atomic)
        XCTAssertTrue(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        try CLIJSON.encode(["locale": "zh"]).write(to: preferences, options: .atomic)
        let after = DesktopModeInspector.evidence(support: folder)
        XCTAssertNotEqual(before.revision, after.revision)
        XCTAssertTrue(session.authorizes(after))
        XCTAssertFalse(session.authorizes(after, allowUnchangedModeMarker: false), "old guard still uses the strict revision")
        XCTAssertFalse(session.matches(pid: 123, launchedAt: launchedAt.addingTimeInterval(1)))

        let config = SafetyConfig(enabled: true, expectedCountry: "SG")
        let wrongCountry = NetworkObservation(proxyConnected: true, tunOnline: true, country: "JP")
        let receipt = await GuardEngine.tick(config: config, network: wrongCountry, stop: { "fixture_closed" },
            desktopScope: after.scope, desktopManaged: session.authorizes(after) && session.matches(pid: 123, launchedAt: launchedAt))
        XCTAssertEqual(receipt.termination, "fixture_closed", "the isolated guard still requests a stop after a harmless save")
    }

    /// Desktop 20 writes its mode into the preferences file it keeps rewriting.
    func testPreferencesRewriteBesideExplicitPrimaryModeKeepsTheSameDesktop() throws {
        let preferences = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        let marker = folder.appendingPathComponent("Claude-3p/claude_desktop_config.json")
        try writeJSON(["deploymentMode": "1p", "preferences": ["width": 1]], preferences)
        try writeJSON(["deploymentMode": "1p"], marker)
        let before = DesktopModeInspector.evidence(support: folder), original = try Data(contentsOf: marker)
        let session = ManagedDesktopSession(pid: 123, launchedAt: Date(), modeRevision: before.revision,
                                            subscriptionModeMarker: before.subscriptionModeMarker)
        try CLIJSON.encode(["deploymentMode": "1p", "preferences": ["width": 2]]).write(to: preferences, options: .atomic)
        XCTAssertTrue(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        // API mode needs both files, so a round trip always replaces the marker.
        for file in [preferences, marker] { try CLIJSON.encode(["deploymentMode": "3p"]).write(to: file, options: .atomic) }
        XCTAssertEqual(DesktopModeInspector.evidence(support: folder).scope, .api)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        try original.write(to: marker, options: .atomic)
        try CLIJSON.encode(["deploymentMode": "1p"]).write(to: preferences, options: .atomic)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)), "a round trip needs a fresh confirmation")
        // A link can be pointed elsewhere and back without changing its target.
        let target = folder.appendingPathComponent("linked-marker.json")
        try FileManager.default.moveItem(at: marker, to: target)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: target)
        let linked = DesktopModeInspector.evidence(support: folder)
        XCTAssertTrue(linked.scope == .subscription && linked.subscriptionModeMarker == nil)
        try CLIJSON.encode(["locale": "en"]).write(to: preferences, options: .atomic)
        XCTAssertNotNil(DesktopModeInspector.evidence(support: folder).subscriptionModeMarker, "earlier guards keep this record, so the app must too")
    }

    func testMarkerChangeAndAPIRoundTripNeverReuseTheStableMarker() throws {
        let preferences = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        let marker = folder.appendingPathComponent("Claude-3p/claude_desktop_config.json")
        try writeJSON(["locale": "en"], preferences)
        try writeJSON(["deploymentMode": "1p"], marker)
        let before = DesktopModeInspector.evidence(support: folder), original = try Data(contentsOf: marker)
        let session = ManagedDesktopSession(pid: 123, launchedAt: Date(), modeRevision: before.revision,
                                            subscriptionModeMarker: before.subscriptionModeMarker)
        try CLIJSON.encode(["deploymentMode": "3p"]).write(to: marker, options: .atomic)
        let conflict = DesktopModeInspector.evidence(support: folder)
        XCTAssertEqual(conflict.scope, .unknown)
        XCTAssertFalse(session.authorizes(conflict))
        try CLIJSON.encode(["deploymentMode": "3p"]).write(to: preferences, options: .atomic)
        XCTAssertEqual(DesktopModeInspector.evidence(support: folder).scope, .api)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        try original.write(to: marker, options: .atomic)
        try CLIJSON.encode(["locale": "en"]).write(to: preferences, options: .atomic)
        let restored = DesktopModeInspector.evidence(support: folder)
        XCTAssertEqual(restored.scope, .subscription)
        XCTAssertFalse(session.authorizes(restored), "restoring identical marker bytes does not restore consent")
    }

    func testMissingMarkerOrUnreadablePreferencesDoNotUseStableMarker() throws {
        let preferences = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        let marker = folder.appendingPathComponent("Claude-3p/claude_desktop_config.json")
        try writeJSON(["locale": "en"], preferences)
        try writeJSON(["deploymentMode": "1p"], marker)
        let before = DesktopModeInspector.evidence(support: folder)
        let session = ManagedDesktopSession(pid: 123, launchedAt: Date(), modeRevision: before.revision,
                                            subscriptionModeMarker: before.subscriptionModeMarker)
        try Data("invalid json".utf8).write(to: preferences, options: .atomic)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        try CLIJSON.encode(["deploymentMode": "1p"]).write(to: preferences, options: .atomic)
        XCTAssertTrue(session.authorizes(DesktopModeInspector.evidence(support: folder)), "no mode and an explicit 1p select the same mode")
        try CLIJSON.encode(["deploymentMode": "3p"]).write(to: preferences, options: .atomic)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
        try CLIJSON.encode(["locale": "en"]).write(to: preferences, options: .atomic)
        try FileManager.default.removeItem(at: marker)
        XCTAssertFalse(session.authorizes(DesktopModeInspector.evidence(support: folder)))
    }

    /// Enrolling a running app without asking needs proof of how it was started, not just today's files.
    func testAutomaticEnrollmentNeedsAMarkerOlderThanTheLaunch() throws {
        let preferences = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        let marker = folder.appendingPathComponent("Claude-3p/claude_desktop_config.json")
        try writeJSON(["deploymentMode": "1p"], preferences)
        try writeJSON(["deploymentMode": "1p"], marker)
        func session(_ evidence: DesktopModeEvidence, launchedAt: Date) -> ManagedDesktopSession {
            .init(pid: 123, launchedAt: launchedAt, modeRevision: evidence.revision, subscriptionModeMarker: evidence.subscriptionModeMarker)
        }
        let settled = DesktopModeInspector.evidence(support: folder), launchedAt = Date().addingTimeInterval(1)
        XCTAssertTrue(session(settled, launchedAt: launchedAt).startedInSubscriptionMode(settled))
        XCTAssertFalse(session(settled, launchedAt: Date().addingTimeInterval(-60)).startedInSubscriptionMode(settled),
                       "the desktop may have started in API mode before the marker was written")
        // Backdating the contents does not hide that the file was replaced after the launch.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: marker.path)
        let backdated = DesktopModeInspector.evidence(support: folder)
        XCTAssertFalse(session(backdated, launchedAt: Date().addingTimeInterval(-60)).startedInSubscriptionMode(backdated))
        // A later preferences save leaves the proof intact.
        try CLIJSON.encode(["deploymentMode": "1p", "preferences": ["width": 2]]).write(to: preferences, options: .atomic)
        let saved = DesktopModeInspector.evidence(support: folder)
        XCTAssertTrue(session(backdated, launchedAt: launchedAt).startedInSubscriptionMode(saved))
        XCTAssertFalse(session(settled, launchedAt: launchedAt).startedInSubscriptionMode(saved), "another marker is another generation")
        // Without the marker, or through a link, nothing is proven; the button still works.
        let target = folder.appendingPathComponent("linked-marker.json")
        try FileManager.default.moveItem(at: marker, to: target)
        let absent = DesktopModeInspector.evidence(support: folder)
        XCTAssertTrue(absent.scope == .subscription && !session(absent, launchedAt: launchedAt).startedInSubscriptionMode(absent))
        try CLIJSON.encode(["locale": "en"]).write(to: preferences, options: .atomic)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: target)
        let linked = DesktopModeInspector.evidence(support: folder)
        XCTAssertTrue(linked.subscriptionModeMarker != nil && !session(linked, launchedAt: launchedAt).startedInSubscriptionMode(linked))
        let directory = marker.deletingLastPathComponent(), elsewhere = folder.appendingPathComponent("linked-directory")
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.moveItem(at: target, to: marker)
        try FileManager.default.moveItem(at: directory, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: elsewhere)
        let redirected = DesktopModeInspector.evidence(support: folder), later = Date().addingTimeInterval(1)
        XCTAssertTrue(redirected.subscriptionModeMarker != nil && !session(redirected, launchedAt: later).startedInSubscriptionMode(redirected))
    }

    /// The app must agree with the guard that is running, which may come from an earlier version.
    func testAppIsOnlyAsLenientAsTheRunningGuard() throws {
        let files = SafetyFiles(directory: folder)
        let config = SafetyConfig(enabled: true, expectedCountry: "SG")
        try files.save(config, to: files.configURL)
        let preferences = folder.appendingPathComponent("Claude/claude_desktop_config.json")
        try writeJSON(["deploymentMode": "1p"], folder.appendingPathComponent("Claude-3p/claude_desktop_config.json"))
        try writeJSON(["locale": "en"], preferences)
        let unnamed = DesktopModeInspector.evidence(support: folder)
        try CLIJSON.encode(["deploymentMode": "1p"]).write(to: preferences, options: .atomic)
        let named = DesktopModeInspector.evidence(support: folder)
        XCTAssertTrue(named.primaryNamesMode && !unnamed.primaryNamesMode)
        // Marker known to the guard, capability for 1p in the primary file, expected for each evidence.
        let guards: [(Bool?, Bool?, Bool, Bool)] = [(nil, nil, false, false), (true, nil, true, false), (true, true, true, true)]
        for (marker, explicit, keepsUnnamed, keepsNamed) in guards {
            var receipt = GuardReceipt(config: config, decision: SafetyDecision(.allowed))
            receipt.supportsUnchangedModeMarker = marker; receipt.supportsExplicitPrimaryMode = explicit
            try files.save(receipt, to: files.receiptURL)
            XCTAssertEqual(files.guardKeepsRecord(for: unnamed), keepsUnnamed)
            XCTAssertEqual(files.guardKeepsRecord(for: named), keepsNamed)
            receipt.checkedAt = Date().addingTimeInterval(-SafetyConfig.maximumReceiptAge - 1)
            try files.save(receipt, to: files.receiptURL)
            XCTAssertFalse(files.guardKeepsRecord(for: unnamed) || files.guardKeepsRecord(for: named), "a stale receipt proves nothing")
        }
        let beat = GuardTickPolicy.heartbeatReceipt(from: GuardReceipt(config: config, decision: SafetyDecision(.allowed)), now: Date(),
                                                    desktopScope: .subscription, desktopManaged: true, sequence: 1)
        XCTAssertTrue(beat.supportsUnchangedModeMarker == true && beat.supportsExplicitPrimaryMode == true)
    }
}

final class ProfileUndoTests: FixtureTest {
    func testMutationMarkerMustBePresentReadableAndAValidName() throws {
        let marker = folder.appendingPathComponent(".current")
        XCTAssertThrowsError(try ProfileTransaction.currentName(at: marker))
        try Data("A\n".utf8).write(to: marker)
        XCTAssertEqual(try ProfileTransaction.currentName(at: marker), "A")
        try Data("../other".utf8).write(to: marker)
        XCTAssertThrowsError(try ProfileTransaction.currentName(at: marker))
        try Data("A".utf8).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: marker.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path) }
        XCTAssertThrowsError(try ProfileTransaction.currentName(at: marker))
    }
    func testSymbolicLinkProfileParentIsNotMovedThrough() throws {
        let live = try directory("live"), realParked = try directory("realParked"), linked = folder.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: realParked)
        XCTAssertThrowsError(try ProfileTransaction(live: live, parked: linked, marker: folder.appendingPathComponent(".current")).validate(from: "A", to: "B"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    }
    func testCompletedDesktopMoveCanBeUndoneAfterCLIFailure() throws {
        let live = try directory("live"), parked = try directory("parked"), marker = folder.appendingPathComponent("marker")
        try Data("source".utf8).write(to: live.appendingPathComponent("keep"))
        let target = try directory("parked/B"); try Data("target".utf8).write(to: target.appendingPathComponent("keep"))
        try Data("A".utf8).write(to: marker)
        let undo = try ProfileTransaction(live: live, parked: parked, marker: marker).activate(from: "A", to: "B")
        try undo()
        XCTAssertEqual(try String(contentsOf: live.appendingPathComponent("keep")), "source")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("keep")), "target")
        XCTAssertEqual(try String(contentsOf: marker), "A")
    }
    func testUndoNewEmptyTargetRestoresMissingMarker() throws {
        let live = try directory("live"), parked = try directory("parked"), marker = folder.appendingPathComponent("marker")
        try Data("source".utf8).write(to: live.appendingPathComponent("keep"))
        let undo = try ProfileTransaction(live: live, parked: parked, marker: marker).activate(from: "A", to: "B")
        try undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: parked.appendingPathComponent("B").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testUndoRefusesExternallyChangedDesktopMarker() throws {
        let live = try directory("live"), parked = try directory("parked"), marker = folder.appendingPathComponent("marker")
        let undo = try ProfileTransaction(live: live, parked: parked, marker: marker).activate(from: "A", to: "B")
        try Data("external".utf8).write(to: marker)
        XCTAssertThrowsError(try undo())
        XCTAssertEqual(try String(contentsOf: marker), "external")
    }
}
