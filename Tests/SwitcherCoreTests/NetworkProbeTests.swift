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
