import Foundation
import CFNetwork
import XCTest
@testable import SwitcherCore

final class NetworkProbeTests: XCTestCase {
    func testMacPacketListenerFallbackFindsLoopbackHTTPProxy() throws {
        let text = """
        COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
        MacPacket 123 user 15u IPv4 0x0 0t0 TCP 127.0.0.1:1082 (LISTEN)
        """
        let proxy = NetworkProbe.parseMacPacketProxy(text)
        XCTAssertEqual(proxy?.host, "127.0.0.1")
        XCTAssertEqual(proxy?.port, 1082)
    }

    func testMacPacketListenerFallbackRejectsNonLoopbackOrNonListener() throws {
        XCTAssertNil(NetworkProbe.parseMacPacketProxy("MacPacket 123 user TCP 192.168.1.10:1082 (LISTEN)"))
        XCTAssertNil(NetworkProbe.parseMacPacketProxy("MacPacket 123 user TCP 127.0.0.1:1082"))
    }

    func testCloudflareChallengeIsSeparateFromUnknownExitAndDoesNotBlock() async {
        let (probe, _) = fixture([.cloudflareChallenge, .cloudflareChallenge, .cloudflareChallenge])
        let observation = await probe.observe(mode: .shadowrocket)
        let decision = SafetyPolicy.evaluate(config, observation)
        XCTAssertTrue(observation.cloudflareChallenge)
        XCTAssertEqual(decision.reason, .cloudflareChallenge)
        XCTAssertTrue(decision.allowed)
    }

    func testCloudflareChallengeWithKnownMatchingCountryKeepsTheCountry() async {
        let (probe, _) = fixture([.country("SG"), .cloudflareChallenge, .cloudflareChallenge])
        let observation = await probe.observe(mode: .shadowrocket)
        let decision = SafetyPolicy.evaluate(config, observation)
        XCTAssertTrue(observation.cloudflareChallenge)
        XCTAssertEqual(observation.partialCountry, "SG")
        XCTAssertEqual(decision.reason, .cloudflareChallenge)
        XCTAssertTrue(decision.allowed)
    }

    func testCloudflareChallengeCannotBypassUnconfirmedLink() async {
        let (probe, _) = fixture([.cloudflareChallenge, .cloudflareChallenge, .cloudflareChallenge],
                                 links: [online, (nil, true)])
        let observation = await probe.observe(mode: .shadowrocket)
        let decision = SafetyPolicy.evaluate(config, observation)
        XCTAssertEqual(decision.reason, .linkUnknown)
        XCTAssertFalse(decision.allowed)
    }

    func testCloudflareHeaderIsClassifiedSeparatelyFromExitUnknown() {
        let response = HTTPURLResponse(url: URL(string: "https://claude.ai/cdn-cgi/trace")!,
                                       statusCode: 403, httpVersion: nil,
                                       headerFields: ["cf-mitigated": "challenge"])!
        XCTAssertEqual(NetworkProbe.classifyTraceResponse(response, data: Data()), .cloudflareChallenge)
    }

    func testProxyConnect503AndTransientDropsAreRetryableWhilePermanentErrorsStayUnavailable() {
        let proxy503 = NSError(domain: kCFErrorDomainCFNetwork as String,
                               code: Int(CFNetworkErrors.cfErrorHTTPProxyConnectionFailure.rawValue))
        let httpsProxyFail = NSError(domain: kCFErrorDomainCFNetwork as String,
                                     code: Int(CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue))
        let wrappedProxy503 = NSError(domain: NSURLErrorDomain, code: URLError.unknown.rawValue,
                                      userInfo: [NSUnderlyingErrorKey: proxy503])
        XCTAssertEqual(NetworkProbe.classifyTraceError(URLError(.timedOut)), .timedOut)
        XCTAssertEqual(NetworkProbe.classifyTraceError(URLError(.networkConnectionLost)), .timedOut)
        XCTAssertEqual(NetworkProbe.classifyTraceError(proxy503), .timedOut)
        XCTAssertEqual(NetworkProbe.classifyTraceError(httpsProxyFail), .timedOut)
        XCTAssertEqual(NetworkProbe.classifyTraceError(wrappedProxy503), .timedOut)
        XCTAssertEqual(NetworkProbe.classifyTraceError(URLError(.cannotFindHost)), .unavailable)
        XCTAssertEqual(NetworkProbe.classifyTraceError(URLError(.serverCertificateUntrusted)), .unavailable)
        XCTAssertEqual(NetworkProbe.classifyTraceError(URLError(.notConnectedToInternet)), .unavailable)
    }

    func testResolveProxyConnectionPreventsFalseDisconnectWhenVPNIsStillConnectedOrUnreadable() async throws {
        let proxy = try CLILoopbackProxy(host: "127.0.0.1", port: 1082)
        XCTAssertEqual(NetworkProbe.resolveProxyConnection(mode: .shadowrocket, tun: true, proxy: proxy, shadowrocketVPN: false), true)
        XCTAssertEqual(NetworkProbe.resolveProxyConnection(mode: .shadowrocket, tun: true, proxy: nil, shadowrocketVPN: false), false)
        XCTAssertNil(NetworkProbe.resolveProxyConnection(mode: .shadowrocket, tun: true, proxy: nil, shadowrocketVPN: true))
        XCTAssertNil(NetworkProbe.resolveProxyConnection(mode: .shadowrocket, tun: true, proxy: nil, shadowrocketVPN: nil))
        XCTAssertEqual(NetworkProbe.resolveProxyConnection(mode: .auto, tun: true, proxy: nil, shadowrocketVPN: false), true)
        XCTAssertEqual(NetworkProbe.resolveProxyConnection(mode: .auto, tun: false, proxy: proxy, shadowrocketVPN: true), false)
        XCTAssertNil(NetworkProbe.resolveProxyConnection(mode: .auto, tun: nil, proxy: proxy, shadowrocketVPN: true))

        // End-to-end check: unconfirmed proxy link blocks launches but does not stop a running managed desktop.
        var stops = 0
        let (unconfirmedProbe, _) = fixture([.country("SG"), .country("SG"), .country("SG")], links: [(nil, true)])
        let unconfirmedObs = await unconfirmedProbe.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
        let unconfirmedReceipt = await GuardEngine.tick(config: config, network: unconfirmedObs, stop: { stops += 1; return "closed" })
        XCTAssertEqual(unconfirmedReceipt.decision.reason, .linkUnknown)
        XCTAssertEqual(unconfirmedReceipt.termination, "not_needed")
        XCTAssertEqual(stops, 0)
    }

    func testGuardTickPolicySkipsExternalProbeWithin20sWithoutForgingCheckedAt() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let cfg = SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .shadowrocket, generation: "gen-1")
        let full = GuardReceipt(checkedAt: t0, config: cfg,
                                decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                termination: "not_needed", desktopScope: .subscription, desktopManaged: true,
                                heartbeatAt: t0, probeSequence: 1, fullVerifiedAt: t0)
        // 10s later with same generation and online link -> skip external probe, preserve checkedAt.
        let t10 = t0.addingTimeInterval(10)
        XCTAssertTrue(GuardTickPolicy.shouldSkipExternalProbe(previous: full, config: cfg, proxyConnected: true, tunOnline: true, now: t10))
        let beat = GuardTickPolicy.heartbeatReceipt(from: full, now: t10, desktopScope: .subscription, desktopManaged: true, sequence: 2)
        XCTAssertEqual(beat.checkedAt, t0, "heartbeat must never forge checkedAt")
        XCTAssertEqual(beat.heartbeatAt, t10)
        XCTAssertEqual(beat.fullVerifiedAt, t0)
        let began = t0.addingTimeInterval(-3)
        let probed = GuardTickPolicy.annotateReceipt(full, previous: nil, outcome: GuardProbeOutcome(
            observation: NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")), sequence: 1, probeStartedAt: began, now: t0)
        XCTAssertEqual(probed.fullProbeStartedAt, began)
        XCTAssertEqual(GuardTickPolicy.heartbeatReceipt(from: probed, now: t10, desktopScope: .subscription, desktopManaged: true,
                                                        sequence: 2).fullProbeStartedAt, began, "a heartbeat is not a new check")
        var failed = probed; failed.decision = SafetyDecision(.countryMismatch, expected: "SG", observed: "JP")
        XCTAssertNil(GuardTickPolicy.annotateReceipt(failed, previous: probed, outcome: GuardProbeOutcome(
            observation: NetworkObservation(proxyConnected: true, tunOnline: true, country: "JP")), sequence: 2, probeStartedAt: t10, now: t10).fullProbeStartedAt)
        XCTAssertEqual(beat.probeSequence, 2)
        XCTAssertTrue(beat.isFresh(for: cfg, now: t10))

        // At 20s -> must run full external probe again.
        XCTAssertFalse(GuardTickPolicy.shouldSkipExternalProbe(previous: beat, config: cfg, proxyConnected: true, tunOnline: true, now: t0.addingTimeInterval(20)))
        // Different config generation -> never skip.
        let cfg2 = SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .shadowrocket, generation: "gen-2")
        XCTAssertFalse(GuardTickPolicy.shouldSkipExternalProbe(previous: full, config: cfg2, proxyConnected: true, tunOnline: true, now: t10))
        XCTAssertFalse(full.isFresh(for: cfg2, now: t10))
        // Link dropped or unconfirmed -> never skip.
        XCTAssertFalse(GuardTickPolicy.shouldSkipExternalProbe(previous: full, config: cfg, proxyConnected: false, tunOnline: true, now: t10))
        XCTAssertFalse(GuardTickPolicy.shouldSkipExternalProbe(previous: full, config: cfg, proxyConnected: nil, tunOnline: true, now: t10))
        // Future clock skew -> rejected.
        XCTAssertFalse(GuardTickPolicy.shouldSkipExternalProbe(previous: full, config: cfg, proxyConnected: true, tunOnline: true, now: t0.addingTimeInterval(-1)))
    }

    func testRuntimeGraceAppliesOnlyOnceForTwoOfThreeTransientMissAndNeverBecomesAllowed() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let cfg = SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .shadowrocket, generation: "gen-1")
        let full = GuardReceipt(checkedAt: t0, config: cfg,
                                decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                termination: "not_needed", desktopScope: .subscription, desktopManaged: true,
                                heartbeatAt: t0, probeSequence: 1, fullVerifiedAt: t0)
        let twoOfThree = GuardProbeOutcome(
            observation: NetworkObservation(proxyConnected: true, tunOnline: true, country: nil, partialCountry: "SG"),
            confirmedEndpoints: [NetworkProbe.traceEndpoints[0], NetworkProbe.traceEndpoints[2]],
            timedOutEndpoints: [NetworkProbe.traceEndpoints[1]],
            unavailableEndpoints: []
        )
        let rawMiss = GuardReceipt(checkedAt: t0.addingTimeInterval(20), config: cfg,
                                   decision: SafetyDecision(.countryUnknown), termination: "not_needed",
                                   desktopScope: .subscription, desktopManaged: true)
        let grace = GuardTickPolicy.annotateReceipt(rawMiss, previous: full, outcome: twoOfThree, sequence: 2, now: t0.addingTimeInterval(20))
        XCTAssertEqual(grace.runtimeGrace, true)
        XCTAssertEqual(grace.decision.reason, .countryUnknown, "grace receipt must never forge .allowed")
        XCTAssertFalse(grace.decision.allowed)
        XCTAssertFalse(grace.hasConfirmedAllowedProof(for: cfg, now: t0.addingTimeInterval(20)))
        XCTAssertEqual(grace.graceFailedEndpoints, [NetworkProbe.traceEndpoints[1]])
        // LaunchGate MUST reject a runtime-grace receipt even when a live observation passes.
        let goodObs = NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
        XCTAssertEqual(LaunchGate.evaluate(config: cfg, registered: true, receipt: grace, network: goodObs, now: t0.addingTimeInterval(20)).reason, .countryUnknown)

        // Second consecutive miss MUST drop grace immediately (no consecutive grace).
        let second = GuardTickPolicy.annotateReceipt(rawMiss, previous: grace, outcome: twoOfThree, sequence: 3, now: t0.addingTimeInterval(30))
        XCTAssertNil(second.runtimeGrace)
        XCTAssertEqual(second.decision.reason, .countryUnknown)

        // Permanent unavailable error (e.g., DNS/TLS) NEVER qualifies for grace.
        let permErr = GuardProbeOutcome(
            observation: NetworkObservation(proxyConnected: true, tunOnline: true, country: nil, partialCountry: "SG"),
            confirmedEndpoints: [NetworkProbe.traceEndpoints[0], NetworkProbe.traceEndpoints[2]],
            timedOutEndpoints: [],
            unavailableEndpoints: [NetworkProbe.traceEndpoints[1]]
        )
        let noGracePerm = GuardTickPolicy.annotateReceipt(rawMiss, previous: full, outcome: permErr, sequence: 2, now: t0.addingTimeInterval(20))
        XCTAssertNil(noGracePerm.runtimeGrace)

        // Two routes failing (only 1/3 confirmed) NEVER qualifies for grace.
        let oneOfThree = GuardProbeOutcome(
            observation: NetworkObservation(proxyConnected: true, tunOnline: true, country: nil, partialCountry: "SG"),
            confirmedEndpoints: [NetworkProbe.traceEndpoints[0]],
            timedOutEndpoints: [NetworkProbe.traceEndpoints[1], NetworkProbe.traceEndpoints[2]],
            unavailableEndpoints: []
        )
        let noGraceOne = GuardTickPolicy.annotateReceipt(rawMiss, previous: full, outcome: oneOfThree, sequence: 2, now: t0.addingTimeInterval(20))
        XCTAssertNil(noGraceOne.runtimeGrace)

        // Last full proof older than 60s NEVER qualifies for grace.
        let noGraceStale = GuardTickPolicy.annotateReceipt(rawMiss, previous: full, outcome: twoOfThree, sequence: 2, now: t0.addingTimeInterval(61))
        XCTAssertNil(noGraceStale.runtimeGrace)
    }

    func testGuardLockSerializesConcurrentWritersAndRejectsOverlappingExecution() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cs-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = SafetyFiles(directory: dir)
        let started = expectation(description: "holder acquired lock")
        let holder = Task { () -> String? in
            try await files.withGuardLock(timeout: 2) {
                started.fulfill()
                try? await Task.sleep(nanoseconds: 400_000_000)
                return "first"
            }
        }
        await fulfillment(of: [started], timeout: 2)
        // A contending lock with short timeout fails cleanly while held.
        let contended = try await files.withGuardLock(timeout: 0.1) { "second" }
        XCTAssertNil(contended)
        let first = try await holder.value
        XCTAssertEqual(first, "first")
        // Once released, lock can be acquired again immediately.
        let after = try await files.withGuardLock(timeout: 1) { "third" }
        XCTAssertEqual(after, "third")
    }

    func testLocalCommandTimeoutTerminatesChildAndThrows() {
        let start = Date()
        XCTAssertThrowsError(try LocalCommand.run("/bin/sleep", ["5"], timeout: 0.2))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "timed-out child must be terminated promptly")
    }

    func testGuardServiceEnableAndDisableMintDistinctGenerations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cs-gen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("ClaudeGuard")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let files = SafetyFiles(directory: dir.appendingPathComponent("state"))
        let service = GuardService(files: files, helper: helper, launchAgents: dir.appendingPathComponent("LaunchAgents"),
                                   legacyPlist: dir.appendingPathComponent("missing.plist"),
                                   command: { _, args in (args.first == "print" ? 1 : 0, "") })
        let first = try service.enable(SafetyConfig(enabled: true, expectedCountry: "SG"))
        XCTAssertNotNil(first.generation)
        let receipt = GuardReceipt(checkedAt: Date(), config: first,
                                   decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"))
        XCTAssertTrue(receipt.isFresh(for: first))
        try service.disable()
        let disabled = try files.loadConfig()
        XCTAssertNotEqual(disabled.generation, first.generation)
        let reenabled = try service.enable(SafetyConfig(enabled: true, expectedCountry: "SG"))
        XCTAssertNotEqual(reenabled.generation, first.generation)
        XCTAssertFalse(receipt.isFresh(for: reenabled), "old receipt must be rejected after disable/re-enable")
    }

    private actor Calls {
        struct Entry {
            let endpoint: String
            let resourceTimeout: TimeInterval
        }

        private(set) var entries: [Entry] = []

        func record(_ endpoint: String, resourceTimeout: TimeInterval) {
            entries.append(.init(endpoint: endpoint, resourceTimeout: resourceTimeout))
        }
    }

    private let config = SafetyConfig(enabled: true, expectedCountry: "SG")
    private let online: NetworkProbe.Link = (true, true)

    private func fixture(_ initial: [NetworkProbe.TraceResult], retry: NetworkProbe.TraceResult = .country("SG"),
                         links: [NetworkProbe.Link] = [(true, true)]) -> (NetworkProbe, Calls) {
        let responses = Dictionary(uniqueKeysWithValues: zip(NetworkProbe.traceEndpoints, initial))
        let calls = Calls()
        var check = 0
        let probe = NetworkProbe(readLink: { _ in
            defer { check += 1 }
            return links[min(check, links.count - 1)]
        }, trace: { endpoint, session in
            let timeout = session.configuration.timeoutIntervalForResource
            await calls.record(endpoint, resourceTimeout: timeout)
            return timeout == 3 ? retry : responses[endpoint] ?? .unavailable
        })
        return (probe, calls)
    }

    func testSingleTimedOutRouteIsRetestedOnceWithThreeSecondBudget() async {
        let (probe, calls) = fixture([.country("SG"), .timedOut, .country("SG")])
        let observation = await probe.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
        let entries = await calls.entries
        XCTAssertTrue(SafetyPolicy.evaluate(config, observation).allowed)
        XCTAssertEqual(entries.filter { $0.resourceTimeout == 8 }.count, 3)
        XCTAssertEqual(entries.filter { $0.resourceTimeout == 3 }.map(\.endpoint), [NetworkProbe.traceEndpoints[1]])
    }

    func testRegularLaunchProbeStillRequiresAllRoutesWithoutRetry() async {
        let (probe, calls) = fixture([.country("SG"), .timedOut, .country("SG")])
        let observation = await probe.observe(mode: .shadowrocket)
        let entries = await calls.entries
        XCTAssertEqual(SafetyPolicy.evaluate(config, observation).reason, .countryUnknown)
        XCTAssertEqual(entries.count, 3)
    }

    func testUnknownOrNonTargetResultsDoNotQualifyForRetry() async {
        let cases: [([NetworkProbe.TraceResult], SafetyReason)] = [
            ([.country("SG"), .timedOut, .timedOut], .countryUnknown),
            ([.country("SG"), .unavailable, .country("SG")], .countryUnknown),
            ([.country("SG"), .timedOut, .country("JP")], .routesDisagree),
            ([.country("JP"), .timedOut, .country("JP")], .countryMismatch),
            ([.timedOut, .country("JP"), .unavailable], .countryMismatch)
        ]
        for (results, reason) in cases {
            let (probe, calls) = fixture(results)
            let observation = await probe.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
            let entries = await calls.entries
            XCTAssertEqual(SafetyPolicy.evaluate(config, observation).reason, reason)
            XCTAssertEqual(entries.count, 3)
        }
    }

    func testRetryTimeoutOrDifferentCountryStillBlocks() async {
        let cases: [(NetworkProbe.TraceResult, SafetyReason)] = [
            (.timedOut, .countryUnknown), (.unavailable, .countryUnknown), (.country("JP"), .routesDisagree)
        ]
        for (retry, reason) in cases {
            let (probe, calls) = fixture([.timedOut, .country("SG"), .country("SG")], retry: retry)
            let observation = await probe.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
            let entries = await calls.entries
            XCTAssertEqual(SafetyPolicy.evaluate(config, observation).reason, reason)
            XCTAssertEqual(entries.filter { $0.resourceTimeout == 3 }.count, 1)
        }
    }

    func testLinkLossBeforeRetrySkipsItAndLinkLossDuringRetryCannotPass() async {
        let initial: [NetworkProbe.TraceResult] = [.country("SG"), .country("SG"), .timedOut]
        let (before, beforeCalls) = fixture(initial, links: [online, (false, true)])
        let disconnected = await before.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
        let beforeEntries = await beforeCalls.entries
        XCTAssertEqual(SafetyPolicy.evaluate(config, disconnected).reason, .proxyDisconnected)
        XCTAssertEqual(beforeEntries.count, 3)

        let (during, duringCalls) = fixture(initial, links: [online, online, (true, false)])
        let tunnelLost = await during.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
        let duringEntries = await duringCalls.entries
        XCTAssertEqual(SafetyPolicy.evaluate(config, tunnelLost).reason, .tunMissing)
        XCTAssertEqual(duringEntries.count, 4)
    }

    func testUnreadableLinkIsUnconfirmedAndNeverSendsProbes() async {
        let (probe, calls) = fixture([.country("SG"), .country("SG"), .country("SG")], links: [(nil, true)])
        let observation = await probe.observe(mode: .shadowrocket, retrySingleTimeoutFor: "SG")
        let entries = await calls.entries
        XCTAssertEqual(SafetyPolicy.evaluate(config, observation).reason, .linkUnknown)
        XCTAssertTrue(entries.isEmpty)
    }

    func testExplicitTerminalRoutesMustAllMatchAndLinkMustRemainOnline() async {
        let endpoints = NetworkProbe.traceEndpoints + ["https://fixture.invalid/trace"]
        for (extra, linkAfter, expected) in [
            (NetworkProbe.TraceResult.country("SG"), online, SafetyReason.allowed),
            (.country("US"), online, .routesDisagree),
            (.unavailable, online, .countryUnknown),
            (.country("SG"), (true, false), .tunMissing)
        ] {
            var checks = 0
            let probe = NetworkProbe(endpoints: endpoints, readLink: { _ in
                defer { checks += 1 }
                return checks == 0 ? self.online : linkAfter
            }, trace: { endpoint, _ in
                endpoint == endpoints.last ? extra : .country("SG")
            })
            let result = await probe.observe(mode: .shadowrocket)
            XCTAssertEqual(SafetyPolicy.evaluate(config, result).reason, expected)
        }
    }
}
