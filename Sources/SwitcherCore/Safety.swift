import Foundation
import Darwin

public enum ProxyMode: String, Codable, CaseIterable, Sendable {
    case shadowrocket, auto
}

public struct SafetyConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var expectedCountry: String
    public var proxyMode: ProxyMode
    public var generation: String?
    public static let interval: TimeInterval = 10
    public static let fullProbeInterval: TimeInterval = 20
    public static let maximumReceiptAge: TimeInterval = 30
    public static let graceProofAge: TimeInterval = 60

    public init(enabled: Bool = false, expectedCountry: String = "SG", proxyMode: ProxyMode = .shadowrocket,
                generation: String? = nil) {
        self.enabled = enabled
        self.expectedCountry = expectedCountry
        self.proxyMode = proxyMode
        self.generation = generation
    }

    public func samePolicy(as other: SafetyConfig) -> Bool {
        enabled == other.enabled && expectedCountry == other.expectedCountry && proxyMode == other.proxyMode
    }

    public func validated() throws -> SafetyConfig {
        let country = expectedCountry.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard country.utf8.count == 2, country.utf8.allSatisfy({ (65...90).contains($0) }),
              Locale.Region.isoRegions.contains(where: { $0.identifier == country }) else {
            throw SafetyError("请输入有效的两位国家代码，例如 SG。")
        }
        return SafetyConfig(enabled: enabled, expectedCountry: country, proxyMode: proxyMode, generation: generation)
    }
}

public struct SafetyError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct NetworkObservation: Codable, Equatable, Sendable {
    public var proxyConnected: Bool
    public var tunOnline: Bool
    public var country: String?
    public var routesDisagree: Bool
    public var partialCountry: String?
    public var proxyStatusUnconfirmed: Bool?
    public var tunStatusUnconfirmed: Bool?
    public var cloudflareChallenge: Bool
    public init(proxyConnected: Bool, tunOnline: Bool, country: String?, routesDisagree: Bool = false,
                partialCountry: String? = nil, proxyStatusUnconfirmed: Bool? = nil, tunStatusUnconfirmed: Bool? = nil,
                cloudflareChallenge: Bool = false) {
        self.proxyConnected = proxyConnected; self.tunOnline = tunOnline; self.country = country
        self.routesDisagree = routesDisagree
        self.partialCountry = partialCountry
        self.proxyStatusUnconfirmed = proxyStatusUnconfirmed
        self.tunStatusUnconfirmed = tunStatusUnconfirmed
        self.cloudflareChallenge = cloudflareChallenge
    }

    private enum CodingKeys: String, CodingKey {
        case proxyConnected, tunOnline, country, routesDisagree, partialCountry
        case proxyStatusUnconfirmed, tunStatusUnconfirmed, cloudflareChallenge
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        proxyConnected = try c.decode(Bool.self, forKey: .proxyConnected)
        tunOnline = try c.decode(Bool.self, forKey: .tunOnline)
        country = try c.decodeIfPresent(String.self, forKey: .country)
        routesDisagree = try c.decodeIfPresent(Bool.self, forKey: .routesDisagree) ?? false
        partialCountry = try c.decodeIfPresent(String.self, forKey: .partialCountry)
        proxyStatusUnconfirmed = try c.decodeIfPresent(Bool.self, forKey: .proxyStatusUnconfirmed)
        tunStatusUnconfirmed = try c.decodeIfPresent(Bool.self, forKey: .tunStatusUnconfirmed)
        cloudflareChallenge = try c.decodeIfPresent(Bool.self, forKey: .cloudflareChallenge) ?? false
    }

    public static func sharedCountry(_ countries: [String?]) -> String? {
        guard !countries.isEmpty, countries.allSatisfy({ $0 != nil }),
              Set(countries.compactMap { $0 }).count == 1 else { return nil }
        return countries[0]
    }

    public static func countryFromTrace(_ text: String, httpStatus: Int) -> String? {
        guard httpStatus == 200 else { return nil }
        let values = text.split(separator: "\n").filter { $0.hasPrefix("loc=") }.map { String($0.dropFirst(4)) }
        guard values.count == 1, let value = values.first, value.utf8.count == 2,
              (try? SafetyConfig(expectedCountry: value).validated().expectedCountry) == value else { return nil }
        return value
    }

    public static func shadowrocketConnected(_ text: String) -> Bool {
        text.split(separator: "\n").contains {
            $0.contains("com.liguangming.Shadowrocket") && $0.contains("(Connected)")
        }
    }
    public static func hasSupportedTUN(_ text: String) -> Bool {
        text.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("inet 198.18.") }
    }
}

public enum SafetyReason: String, Codable, Sendable {
    case allowed, disabled, invalidConfig, proxyDisconnected, tunMissing, countryUnknown, countryMismatch
    case guardUnavailable, staleReceipt, terminationFailed, linkUnknown
    case routesDisagree, cloudflareChallenge
    case unsupportedMode
}

public struct SafetyDecision: Codable, Equatable, Sendable {
    public var reason: SafetyReason
    public var expectedCountry: String?
    public var observedCountry: String?
    public var allowed: Bool { reason == .allowed || reason == .cloudflareChallenge }
    public init(_ reason: SafetyReason, expected: String? = nil, observed: String? = nil) {
        self.reason = reason; self.expectedCountry = expected; self.observedCountry = observed
    }
    public var message: String {
        switch reason {
        case .allowed: return "网络检查通过 · \(observedCountry ?? "")"
        case .disabled: return "保护未启用；启用后才能从切换器打开 Claude。"
        case .invalidConfig: return "保护配置无效，请重新保存目标国家。"
        case .proxyDisconnected: return "代理未连接，已阻止打开 Claude。"
        case .tunMissing: return "未检测到支持的 TUN，已阻止打开 Claude。"
        case .linkUnknown: return "无法确认代理或 TUN 状态，已阻止打开 Claude。"
        case .countryUnknown: return "无法确认出口国家，已阻止打开 Claude。"
        case .countryMismatch: return "出口国家 \(observedCountry ?? "未知") 与目标 \(expectedCountry ?? "未知") 不一致。"
        case .guardUnavailable: return "独立守卫未注册，请重新启用保护。"
        case .staleReceipt: return "守卫回执缺失或已过期，不能确认后台保护在线。"
        case .terminationFailed: return "网络检查失败，但未能关闭 Claude，请立即手动退出。"
        case .routesDisagree: return "Claude 各域名的出口国家不一致，已阻止打开。"
        case .cloudflareChallenge: return "Claude.ai 人机校验未完成，已保留当前网络判断。"
        case .unsupportedMode: return "桌面配置为 API 或模式未确认；订阅保护入口不会接管该模式。"
        }
    }
}

public enum SafetyPolicy {
    public static func evaluate(_ config: SafetyConfig, _ network: NetworkObservation) -> SafetyDecision {
        guard let config = try? config.validated() else { return SafetyDecision(.invalidConfig) }
        guard config.enabled else { return SafetyDecision(.disabled) }
        if !network.proxyConnected, network.proxyStatusUnconfirmed != true { return SafetyDecision(.proxyDisconnected) }
        if !network.tunOnline, network.tunStatusUnconfirmed != true { return SafetyDecision(.tunMissing) }
        guard !network.routesDisagree else { return SafetyDecision(.routesDisagree) }
        let country = (network.country ?? network.partialCountry).flatMap { value in
            (try? SafetyConfig(expectedCountry: value).validated().expectedCountry) == value ? value : nil
        }
        if let country, country != config.expectedCountry {
            return SafetyDecision(.countryMismatch, expected: config.expectedCountry, observed: country)
        }
        if network.proxyStatusUnconfirmed == true || network.tunStatusUnconfirmed == true {
            return SafetyDecision(.linkUnknown)
        }
        if network.cloudflareChallenge {
            return SafetyDecision(.cloudflareChallenge, expected: config.expectedCountry, observed: country)
        }
        guard network.country != nil, let country else { return SafetyDecision(.countryUnknown) }
        return SafetyDecision(.allowed, expected: config.expectedCountry, observed: country)
    }
}

public struct GuardReceipt: Codable, Equatable {
    public var checkedAt: Date
    public var config: SafetyConfig
    public var decision: SafetyDecision
    public var termination: String
    public var desktopScope: DesktopProtectionScope?
    public var desktopManaged: Bool?
    /// The guard keeps a record across preference saves while the primary file names no mode.
    public var supportsUnchangedModeMarker: Bool?
    /// It also does so when that file names 1p, as Desktop 20 does. Earlier guards revoke the record there.
    public var supportsExplicitPrimaryMode: Bool?
    public var heartbeatAt: Date?
    public var probeSequence: UInt64?
    public var fullVerifiedAt: Date?
    /// When the network check behind `fullVerifiedAt` began. It can span a retry, so nothing seen in it
    /// is known to be newer than this. Earlier guards do not say.
    public var fullProbeStartedAt: Date?
    public var runtimeGrace: Bool?
    public var graceFailedEndpoints: [String]?
    public init(checkedAt: Date = Date(), config: SafetyConfig, decision: SafetyDecision, termination: String = "not_needed",
                desktopScope: DesktopProtectionScope = .subscription, desktopManaged: Bool = false,
                heartbeatAt: Date? = nil, probeSequence: UInt64? = nil, fullVerifiedAt: Date? = nil,
                runtimeGrace: Bool? = nil, graceFailedEndpoints: [String]? = nil) {
        self.checkedAt = checkedAt; self.config = config; self.decision = decision; self.termination = termination
        self.desktopScope = desktopScope; self.desktopManaged = desktopManaged
        self.heartbeatAt = heartbeatAt; self.probeSequence = probeSequence; self.fullVerifiedAt = fullVerifiedAt
        self.runtimeGrace = runtimeGrace; self.graceFailedEndpoints = graceFailedEndpoints
    }
    public func isFresh(for expected: SafetyConfig, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(checkedAt)
        guard config == expected, age >= 0, age <= SafetyConfig.maximumReceiptAge else { return false }
        if let heartbeatAt {
            let beatAge = now.timeIntervalSince(heartbeatAt)
            guard beatAge >= 0, beatAge <= SafetyConfig.maximumReceiptAge else { return false }
        }
        return true
    }
    public func hasConfirmedAllowedProof(for expected: SafetyConfig, now: Date = Date()) -> Bool {
        guard isFresh(for: expected, now: now),
              termination != "failed",
              runtimeGrace != true,
              decision.reason == .allowed,
              decision.expectedCountry == expected.expectedCountry,
              decision.observedCountry == expected.expectedCountry else { return false }
        if let fullVerifiedAt {
            let fullAge = now.timeIntervalSince(fullVerifiedAt)
            guard fullAge >= 0, fullAge <= SafetyConfig.maximumReceiptAge else { return false }
        }
        return true
    }
}

public enum GuardTickPolicy {
    public static func shouldSkipExternalProbe(previous: GuardReceipt?, config: SafetyConfig,
                                               proxyConnected: Bool?, tunOnline: Bool?,
                                               now: Date = Date()) -> Bool {
        guard config.enabled, proxyConnected == true, tunOnline == true,
              let previous, previous.hasConfirmedAllowedProof(for: config, now: now) else { return false }
        let verifiedAt = previous.fullVerifiedAt ?? previous.checkedAt
        let age = now.timeIntervalSince(verifiedAt)
        return age >= 0 && age < SafetyConfig.fullProbeInterval
    }

    public static func heartbeatReceipt(from previous: GuardReceipt, now: Date,
                                        desktopScope: DesktopProtectionScope, desktopManaged: Bool,
                                        sequence: UInt64) -> GuardReceipt {
        var next = GuardReceipt(checkedAt: previous.checkedAt, config: previous.config,
                                decision: previous.decision, termination: "not_needed",
                                desktopScope: desktopScope, desktopManaged: desktopManaged,
                                heartbeatAt: now, probeSequence: sequence,
                                fullVerifiedAt: previous.fullVerifiedAt ?? previous.checkedAt,
                                runtimeGrace: nil, graceFailedEndpoints: nil)
        next.supportsUnchangedModeMarker = true
        next.supportsExplicitPrimaryMode = true
        next.fullProbeStartedAt = previous.fullProbeStartedAt
        return next
    }

    /// Runtime grace holds UI status steady for a single 10s tick when 2/3 Claude routes confirmed
    /// the target country and exactly 1 route hit a transient timeout/proxy 503. The receipt's
    /// decision stays `.countryUnknown` (never `.allowed`), so launches and takeover still block.
    public static func qualifiesForRuntimeGrace(previous: GuardReceipt?, config: SafetyConfig,
                                                decision: SafetyDecision, outcome: GuardProbeOutcome,
                                                expectedEndpointCount: Int = NetworkProbe.traceEndpoints.count,
                                                now: Date = Date()) -> Bool {
        guard config.enabled,
              decision.reason == .countryUnknown,
              outcome.observation.proxyConnected, outcome.observation.tunOnline,
              outcome.observation.proxyStatusUnconfirmed != true, outcome.observation.tunStatusUnconfirmed != true,
              !outcome.observation.routesDisagree,
              outcome.observation.partialCountry == config.expectedCountry,
              outcome.unavailableEndpoints.isEmpty,
              outcome.timedOutEndpoints.count == 1,
              outcome.confirmedEndpoints.count == max(1, expectedEndpointCount - 1),
              let previous,
              previous.config == config,
              previous.termination != "failed",
              previous.runtimeGrace != true else { return false }
        let lastFull: Date? = previous.fullVerifiedAt
            ?? (previous.decision.reason == .allowed
                && previous.decision.expectedCountry == config.expectedCountry
                && previous.decision.observedCountry == config.expectedCountry
                ? previous.checkedAt : nil)
        guard let lastFull else { return false }
        let fullAge = now.timeIntervalSince(lastFull)
        return fullAge >= 0 && fullAge <= SafetyConfig.graceProofAge
    }

    public static func annotateReceipt(_ receipt: GuardReceipt, previous: GuardReceipt?,
                                       outcome: GuardProbeOutcome, sequence: UInt64,
                                       expectedEndpointCount: Int = NetworkProbe.traceEndpoints.count,
                                       probeStartedAt: Date? = nil, now: Date = Date()) -> GuardReceipt {
        var next = receipt
        next.fullProbeStartedAt = nil
        next.heartbeatAt = now
        next.probeSequence = sequence
        next.supportsUnchangedModeMarker = true
        next.supportsExplicitPrimaryMode = true
        if next.decision.reason == .allowed,
           next.decision.expectedCountry == next.config.expectedCountry,
           next.decision.observedCountry == next.config.expectedCountry,
           next.termination != "failed" {
            next.fullVerifiedAt = now
            next.fullProbeStartedAt = probeStartedAt
            next.runtimeGrace = nil
            next.graceFailedEndpoints = nil
            return next
        }
        if qualifiesForRuntimeGrace(previous: previous, config: next.config, decision: next.decision,
                                    outcome: outcome, expectedEndpointCount: expectedEndpointCount, now: now) {
            next.fullVerifiedAt = previous?.fullVerifiedAt ?? previous?.checkedAt
            next.runtimeGrace = true
            next.graceFailedEndpoints = outcome.timedOutEndpoints.sorted()
        } else {
            next.fullVerifiedAt = nil
            next.runtimeGrace = nil
            next.graceFailedEndpoints = nil
        }
        return next
    }
}

public enum LaunchGate {
    public static func evaluate(config: SafetyConfig, registered: Bool, receipt: GuardReceipt?,
                                network: NetworkObservation, now: Date = Date(), target: ProtectedTarget = .desktop,
                                desktopScope: DesktopProtectionScope? = nil) -> SafetyDecision {
        guard config.enabled else { return SafetyDecision(.disabled) }
        guard registered else { return SafetyDecision(.guardUnavailable) }
        guard receipt?.isFresh(for: config, now: now) == true else { return SafetyDecision(.staleReceipt) }
        guard receipt?.termination != "failed" else { return SafetyDecision(.terminationFailed) }
        guard receipt?.runtimeGrace != true else { return SafetyDecision(.countryUnknown) }
        let scope = desktopScope ?? receipt?.desktopScope ?? .unknown
        if target == .subscriptionUsage && scope == .unknown { return SafetyDecision(.unsupportedMode) }
        if target == .desktop {
            guard scope == .subscription, receipt?.desktopScope == scope else { return SafetyDecision(.unsupportedMode) }
        }
        return SafetyPolicy.evaluate(config, network)
    }

    // Checks before touching accounts and again after preparation, just before opening.
    public static func run(check: () async -> SafetyDecision, prepare: () async throws -> Void,
                           launch: () async throws -> Void) async throws {
        var decision = await check()
        guard decision.allowed else { throw SafetyError(decision.message) }
        try await prepare()
        decision = await check()
        guard decision.allowed else { throw SafetyError("操作已准备完成，但打开前复检未通过：" + decision.message) }
        try await launch()
    }
}

public enum GuardEngine {
    public static func tick(config: SafetyConfig, network: NetworkObservation,
                            stop: () async -> String, now: Date = Date(),
                            desktopScope: DesktopProtectionScope = .subscription,
                            desktopManaged: Bool = true) async -> GuardReceipt {
        let decision = SafetyPolicy.evaluate(config, network)
        let stopReasons: Set<SafetyReason> = [.invalidConfig, .proxyDisconnected, .tunMissing, .countryMismatch, .routesDisagree]
        let shouldStop = config.enabled && desktopManaged && desktopScope == .subscription && stopReasons.contains(decision.reason)
        let action = shouldStop ? await stop() : "not_needed"
        return GuardReceipt(checkedAt: now, config: config, decision: decision, termination: action,
                            desktopScope: desktopScope, desktopManaged: desktopManaged)
    }
}

public enum AccountIdentity {
    public static func requireMatch(expected: String?, observed: String?) throws {
        guard let expected, !expected.isEmpty, let observed, !observed.isEmpty else {
            throw SafetyError("无法确认终端登录归属，未备份或覆盖凭据；请先刷新账号信息。")
        }
        guard expected == observed else {
            throw SafetyError("终端登录与离开账号不一致，未备份或覆盖凭据；请先结束旧终端会话并核对登录。")
        }
    }
}

public struct SafetyFiles: Sendable {
    public let directory: URL
    public var configURL: URL { directory.appendingPathComponent("protection.json") }
    public var receiptURL: URL { directory.appendingPathComponent("guard-status.json") }
    public var managedDesktopURL: URL { directory.appendingPathComponent("managed-desktop.json") }
    public var guardLockURL: URL { directory.appendingPathComponent("guard.lock") }
    public var commitLockURL: URL { directory.appendingPathComponent("guard-commit.lock") }
    public init(directory: URL) { self.directory = directory }
    public func loadConfig() throws -> SafetyConfig {
        try JSONDecoder().decode(SafetyConfig.self, from: Data(contentsOf: configURL)).validated()
    }
    public func loadReceipt() -> GuardReceipt? {
        (try? Data(contentsOf: receiptURL)).flatMap { try? JSONDecoder().decode(GuardReceipt.self, from: $0) }
    }
    public func loadManagedDesktop() -> ManagedDesktopSession? {
        (try? Data(contentsOf: managedDesktopURL)).flatMap { try? JSONDecoder().decode(ManagedDesktopSession.self, from: $0) }
    }
    /// The app may only be as lenient as the guard that is actually running.
    public func guardKeepsRecord(for evidence: DesktopModeEvidence) -> Bool {
        guard let config = try? loadConfig(), config.enabled,
              let receipt = loadReceipt(), receipt.isFresh(for: config) else { return false }
        return receipt.supportsExplicitPrimaryMode == true
            || (!evidence.primaryNamesMode && receipt.supportsUnchangedModeMarker == true)
    }
    public func save<T: Encodable>(_ value: T, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Short synchronous critical-section lock shared between GuardService config writes
    /// and GuardMain's final config-generation recheck + terminate/receipt commit.
    public func withCommitLock<T>(_ body: () throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let fd = open(commitLockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SafetyError("无法打开守卫提交锁。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw SafetyError("无法获取守卫提交锁。") }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// Acquires an exclusive advisory lock across overlapping guard invocations without blocking
    /// the Swift cooperative thread pool. Uses monotonic time and propagates task cancellation.
    public func withGuardLock<T>(timeout: TimeInterval = 12, _ body: () async throws -> T) async throws -> T? {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let fd = open(guardLockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let timeoutNs = UInt64(max(0, timeout) * 1_000_000_000)
        let startNs = DispatchTime.now().uptimeNanoseconds
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                defer { _ = flock(fd, LOCK_UN) }
                return try await body()
            }
            if errno != EWOULDBLOCK && errno != EAGAIN { return nil }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- startNs
            if elapsed >= timeoutNs { return nil }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
