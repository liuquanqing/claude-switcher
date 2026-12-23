import Foundation
import CFNetwork
import Darwin
import OSLog

public enum LocalCommand {
    private final class CapturedBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Data, Error> = .success(Data())
        func set(_ value: Result<Data, Error>) { lock.lock(); result = value; lock.unlock() }
        func get() -> Result<Data, Error> { lock.lock(); defer { lock.unlock() }; return result }
    }

    public static func run(_ executable: String, _ arguments: [String]) throws -> (Int32, String) {
        try run(executable, arguments, timeout: 4.0)
    }

    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (Int32, String) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let readHandle = output.fileHandleForReading
        let writeHandle = output.fileHandleForWriting
        // Close parent's copy of write end so EOF arrives promptly when the child exits.
        try? writeHandle.close()
        let reader = DispatchQueue(label: "dev.claudeswitcher.local-command")
        let readDone = DispatchSemaphore(value: 0)
        let buffer = CapturedBuffer()
        reader.async {
            do {
                let data = try readHandle.readToEnd() ?? Data()
                buffer.set(.success(data))
            } catch {
                buffer.set(.failure(error))
            }
            try? readHandle.close()
            readDone.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 0.3) == .timedOut, process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1.0)
            }
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 0.5)
            }
            try? readHandle.close()
            if readDone.wait(timeout: .now() + 1.0) == .timedOut {
                throw SafetyError("本地命令超时且输出回收超时：\(executable)")
            }
            throw SafetyError("本地命令超时：\(executable)")
        }
        guard readDone.wait(timeout: .now() + 1.0) == .success else {
            try? readHandle.close()
            throw SafetyError("本地命令输出读取超时：\(executable)")
        }
        let data = try buffer.get().get()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

public struct GuardProbeOutcome: Equatable, Sendable {
    public let observation: NetworkObservation
    public let confirmedEndpoints: [String]
    public let timedOutEndpoints: [String]
    public let unavailableEndpoints: [String]

    public init(observation: NetworkObservation, confirmedEndpoints: [String] = [],
                timedOutEndpoints: [String] = [], unavailableEndpoints: [String] = []) {
        self.observation = observation
        self.confirmedEndpoints = confirmedEndpoints
        self.timedOutEndpoints = timedOutEndpoints
        self.unavailableEndpoints = unavailableEndpoints
    }
}

public struct NetworkProbe {
    public static let traceEndpoints = ["https://claude.ai/cdn-cgi/trace",
                                        "https://api.anthropic.com/cdn-cgi/trace",
                                        "https://claude.com/cdn-cgi/trace"]
    enum TraceResult: Equatable, Sendable {
        case country(String), timedOut, unavailable, cloudflareChallenge

        var country: String? {
            if case .country(let value) = self { return value }
            return nil
        }
    }

    typealias Link = (proxyConnected: Bool?, tunOnline: Bool?)
    typealias Trace = @Sendable (String, URLSession) async -> TraceResult
    private static let log = Logger(subsystem: "dev.claudeswitcher", category: "network-probe")
    private let endpoints: [String]
    private let readLink: (ProxyMode) -> Link
    private let trace: Trace
    private let proxyEndpoint: (ProxyMode) -> CLILoopbackProxy?

    public init() {
        self.init(readLink: Self.currentLink, trace: { await Self.fetchTrace($0, session: $1) },
                  proxyEndpoint: Self.currentProxy)
    }

    public init(endpoints: [String], fetchCountry: @escaping @Sendable (String) async -> String?) {
        self.init(endpoints: endpoints, readLink: Self.currentLink, trace: { endpoint, _ in
            guard let country = await fetchCountry(endpoint) else { return .unavailable }
            return .country(country)
        }, proxyEndpoint: Self.currentProxy)
    }

    init(endpoints: [String] = NetworkProbe.traceEndpoints, readLink: @escaping (ProxyMode) -> Link,
         trace: @escaping Trace, proxyEndpoint: @escaping (ProxyMode) -> CLILoopbackProxy? = { _ in nil }) {
        self.endpoints = endpoints
        self.readLink = readLink
        self.trace = trace
        self.proxyEndpoint = proxyEndpoint
    }

    /// Parses a loopback listener owned by Shadowrocket's MacPacket process.
    /// This is used only when macOS has lost its scutil proxy registration.
    static func parseMacPacketProxy(_ text: String) -> CLILoopbackProxy? {
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.contains("(LISTEN)") else { continue }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let listenIndex = fields.firstIndex(of: "(LISTEN)"), listenIndex > 0 else { continue }
            let address = String(fields[listenIndex - 1])
            let host: String
            let portText: Substring
            if address.hasPrefix("[") {
                guard let end = address.firstIndex(of: "]"), address[end...].first == ":" else { continue }
                host = String(address[address.index(after: address.startIndex)..<end])
                portText = address[address.index(end, offsetBy: 2)...]
            } else {
                let parts = address.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                host = String(parts[0]); portText = parts[1]
            }
            guard host == "127.0.0.1" || host == "localhost" || host == "::1",
                  let port = Int(portText), let proxy = try? CLILoopbackProxy(host: "127.0.0.1", port: port),
                  (try? proxy.checkListener()) != nil else { continue }
            return proxy
        }
        return nil
    }

    private static func currentProxy(_ mode: ProxyMode) -> CLILoopbackProxy? {
        guard mode == .shadowrocket else { return nil }
        if let proxy = try? CLILoopbackProxy.current(), (try? proxy.checkListener()) != nil {
            return proxy
        }
        guard let (status, text) = try? LocalCommand.run("/usr/sbin/lsof", ["-nP", "-a", "-c", "MacPacket", "-iTCP", "-sTCP:LISTEN"]),
              status == 0 else { return nil }
        return parseMacPacketProxy(text)
    }

    static func resolveProxyConnection(mode: ProxyMode, tun: Bool?, proxy: CLILoopbackProxy?,
                                       shadowrocketVPN: Bool?) -> Bool? {
        guard mode == .shadowrocket else { return tun }
        if proxy != nil { return true }
        // Only a confirmed VPN disconnect triggers proxyDisconnected (which closes a managed desktop).
        // If VPN is still connected or unreadable when the local listener check missed, report
        // unconfirmed so new launches still fail closed without force-closing an open desktop.
        return shadowrocketVPN == false ? false : nil
    }

    public static func inspectLocalLink(mode: ProxyMode) async -> (proxyConnected: Bool?, tunOnline: Bool?) {
        await Task.detached(priority: .utility) {
            Self.currentLink(mode)
        }.value
    }

    private static func currentLink(_ mode: ProxyMode) -> Link {
        func output(_ executable: String, _ arguments: [String]) -> String? {
            guard let (status, text) = try? LocalCommand.run(executable, arguments),
                  status == 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        let tun = output("/sbin/ifconfig", []).map(NetworkObservation.hasSupportedTUN)
        guard mode == .shadowrocket else { return (tun, tun) }
        let proxy = Self.currentProxy(mode)
        let shadowrocketVPN = proxy == nil
            ? output("/usr/sbin/scutil", ["--nc", "list"]).map(NetworkObservation.shadowrocketConnected)
            : nil
        return (resolveProxyConnection(mode: mode, tun: tun, proxy: proxy, shadowrocketVPN: shadowrocketVPN), tun)
    }

    private static func observation(link: Link, countries: [String?], cloudflareChallenge: Bool = false) -> NetworkObservation {
        let known = Set(countries.compactMap { $0 })
        let complete = NetworkObservation.sharedCountry(countries)
        return NetworkObservation(proxyConnected: link.proxyConnected == true, tunOnline: link.tunOnline == true,
                                  country: complete, routesDisagree: known.count > 1,
                                  partialCountry: complete == nil && known.count == 1 ? known.first : nil,
                                  proxyStatusUnconfirmed: link.proxyConnected == nil ? true : nil,
                                  tunStatusUnconfirmed: link.tunOnline == nil ? true : nil,
                                  cloudflareChallenge: cloudflareChallenge)
    }

    private static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval,
                                    proxy: CLILoopbackProxy?) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let proxy {
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": proxy.host, "HTTPPort": proxy.port,
                "HTTPSEnable": 1, "HTTPSProxy": proxy.host, "HTTPSPort": proxy.port,
            ]
        }
        return URLSession(configuration: configuration)
    }

    static func classifyTraceError(_ error: Error, depth: Int = 0) -> TraceResult {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           nsError.code == URLError.timedOut.rawValue || nsError.code == URLError.networkConnectionLost.rawValue {
            return .timedOut
        }
        // Shadowrocket's loopback HTTP proxy returns HTTP/1.1 503 after ~5s on transient upstream
        // timeouts, which CFNetwork surfaces as kCFErrorHTTPProxyConnectionFailure (310) or
        // kCFErrorHTTPSProxyConnectionFailure (311) rather than URLError.timedOut.
        if nsError.domain == (kCFErrorDomainCFNetwork as String),
           nsError.code == Int(CFNetworkErrors.cfErrorHTTPProxyConnectionFailure.rawValue)
            || nsError.code == Int(CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue)
            || nsError.code == URLError.timedOut.rawValue
            || nsError.code == URLError.networkConnectionLost.rawValue {
            return .timedOut
        }
        if depth < 4, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return classifyTraceError(underlying, depth: depth + 1)
        }
        return .unavailable
    }

    private static func fetchTrace(_ endpoint: String, session: URLSession) async -> TraceResult {
        guard let url = URL(string: endpoint) else { return .unavailable }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return .unavailable }
            return classifyTraceResponse(http, data: data)
        } catch {
            return classifyTraceError(error)
        }
    }

    static func classifyTraceResponse(_ response: HTTPURLResponse, data: Data) -> TraceResult {
        if response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge" {
            return .cloudflareChallenge
        }
        guard let country = NetworkObservation.countryFromTrace(String(decoding: data, as: UTF8.self),
                                                                 httpStatus: response.statusCode) else { return .unavailable }
        return .country(country)
    }

    public func observe(mode: ProxyMode, retrySingleTimeoutFor expectedCountry: String? = nil) async -> NetworkObservation {
        await observeDetailed(mode: mode, retrySingleTimeoutFor: expectedCountry).observation
    }

    public func observeDetailed(mode: ProxyMode, retrySingleTimeoutFor expectedCountry: String? = nil) async -> GuardProbeOutcome {
        var link = readLink(mode)
        guard link.proxyConnected == true, link.tunOnline == true else {
            return GuardProbeOutcome(observation: Self.observation(link: link, countries: []))
        }
        let proxy = proxyEndpoint(mode)
        let session = Self.makeSession(requestTimeout: 6, resourceTimeout: 8, proxy: proxy)
        defer { session.invalidateAndCancel() }
        var results = await withTaskGroup(of: (String, TraceResult).self, returning: [(String, TraceResult)].self) { group in
            for endpoint in endpoints {
                group.addTask { [trace] in (endpoint, await trace(endpoint, session)) }
            }
            var values: [(String, TraceResult)] = []
            for await value in group { values.append(value) }
            return values
        }
        link = readLink(mode)
        let timeouts = results.indices.filter { results[$0].1 == .timedOut }
        if let expectedCountry, link.proxyConnected == true, link.tunOnline == true, timeouts.count == 1,
           let index = timeouts.first,
           results.indices.allSatisfy({ $0 == index || results[$0].1 == .country(expectedCountry) }) {
            let endpoint = results[index].0
            let retrySession = Self.makeSession(requestTimeout: 3, resourceTimeout: 3, proxy: proxy)
            defer { retrySession.invalidateAndCancel() }
            let retry = await trace(endpoint, retrySession)
            results[index].1 = retry
            link = readLink(mode)
            let host = URL(string: endpoint)?.host ?? "unknown"
            let outcome = retry.country ?? (retry == .timedOut ? "timeout" : "unconfirmed")
            Self.log.notice("Retested timed-out Claude route: \(host, privacy: .public); result: \(outcome, privacy: .public)")
        }
        let obs = Self.observation(link: link, countries: results.map { $0.1.country },
                                   cloudflareChallenge: results.contains { $0.1 == .cloudflareChallenge })
        let confirmed = results.compactMap { $0.1.country != nil ? $0.0 : nil }
        let timedOut = results.compactMap { $0.1 == .timedOut ? $0.0 : nil }
        let unavailable = results.compactMap { $0.1 == .unavailable ? $0.0 : nil }
        return GuardProbeOutcome(observation: obs, confirmedEndpoints: confirmed,
                                 timedOutEndpoints: timedOut, unavailableEndpoints: unavailable)
    }
}
