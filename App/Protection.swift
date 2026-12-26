import Foundation
import SwiftUI
import SwitcherCore

enum NetworkCheckOrigin { case manualInput, operation, guardReceipt, automatic }
enum GuardOperationPhase { case idle, starting, stopping, retrying }

struct ManualNetworkCheck {
    let checkedAt: Date
    let targetCountry: String?
    let observation: NetworkObservation?
    let decision: SafetyDecision
    let validationMessage: String?
    var origin: NetworkCheckOrigin = .manualInput
    var proxyMode: ProxyMode? = nil
    var passed: Bool { decision.allowed }
}

@MainActor
final class ProtectionController: ObservableObject {
    @Published var country = "SG"
    @Published private(set) var activeCountry: String?
    @Published private(set) var activeProxyMode: ProxyMode?
    @Published var mode: ProxyMode = .shadowrocket
    @Published var status = "保护未启用"
    @Published var enabled = false
    @Published var guardOnline = false
    @Published var working = false
    @Published private(set) var operationPhase: GuardOperationPhase = .idle
    private var failedOperation: GuardOperationPhase?
    private var requestedConfig: SafetyConfig?
    @Published private(set) var checking = false
    @Published private(set) var lastCheckSummary: String?
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var lastCheckReport: ManualNetworkCheck?
    @Published private(set) var lastOperationRefused = false
    @Published private(set) var exitConfirmation: Date?
    private var reportRevision: UInt64 = 0
    private var lastFailedGuardReceiptAt: Date?

    // Only a user-requested check can trigger this acknowledgement. Background
    // guard receipts, preflights and panel reopens never start a new timer,
    // while a subsequent passing guard receipt for the same config does not cancel it early.
    func showsExitConfirmation(now: Date) -> Bool {
        guard let date = exitConfirmation, let report = lastCheckReport,
              report.passed,
              (report.origin == .manualInput || report.origin == .guardReceipt),
              report.checkedAt >= date,
              !hasUnsavedChanges, !checking, !working else { return false }
        return now >= date && now.timeIntervalSince(date) < 3
    }
    @Published var lastDecision = SafetyDecision(.disabled)
    @Published private(set) var guardInRuntimeGrace = false
    @Published private(set) var guardCheckedAt: Date?
    @Published private(set) var operationError: String?
    @Published private(set) var desktopScope: DesktopProtectionScope = .unknown
    @Published private(set) var desktopScopeDetail: String?
    @Published private(set) var desktopManaged = false
    @Published private(set) var protectsDesktopAutomatically: Bool
    /// Only the guard's first network check after the desktop started is still missing.
    @Published private(set) var automaticProtectionPending = false
    /// The desktop may be about to quit or start, for example during an account switch.
    var automaticProtectionBlocked: () -> Bool = { false }
    private static let automaticProtectionKey = "protectsDesktopAutomatically"
    private let startedAt = Date()
    /// When a check made here last failed to confirm the saved country.
    private var networkUnconfirmedAt: Date?
    var longestGuardPass: TimeInterval = 15
    private let preferences: UserDefaults
    private let runningDesktop: @MainActor () throws -> ManagedDesktopSession
    private let managesDesktop: @MainActor (SafetyFiles, DesktopModeEvidence) -> Bool
    @Published private(set) var apiConfiguration: APIConfigurationStatus = .unconfirmed
    private let demo: Bool
    private var demoNetwork = NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
    private var timer: Timer?
    private var directoryWatcher: DispatchSourceFileSystemObject?
    private var watcherDebounceTask: Task<Void, Never>?
    private var watcherReattachTask: Task<Void, Never>?
    private var watchedFilesStamp: String?
    private var refreshing = false
    private let worker: any GuardWorking
    private let observeNetwork: (ProxyMode, String?) async -> NetworkObservation
    let files: SafetyFiles
    let service: GuardService
    var hasUnsavedChanges: Bool {
        country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != activeCountry || mode != activeProxyMode
    }
    var hasEditedSettings: Bool {
        if activeCountry != nil || activeProxyMode != nil { return hasUnsavedChanges }
        let defaults = SafetyConfig()
        return country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != defaults.expectedCountry
            || mode != defaults.proxyMode
    }
    var exitStatusText: String {
        if !enabled { return "保护未启用" }
        return guardOnline ? "后台保护继续运行" : "保护状态待确认"
    }

    var guardStatusIssue: SafetyDecision? {
        guard enabled, !working, desktopScope != .api else { return nil }
        if guardOnline && guardInRuntimeGrace { return nil }
        guard !guardOnline || !lastDecision.allowed else { return nil }
        if guardOnline, desktopScope != .subscription, lastDecision.reason == .unsupportedMode { return nil }
        if !guardOnline, lastDecision.allowed { return SafetyDecision(.guardUnavailable) }
        return lastDecision
    }

    init(demo: Bool = false, testFiles: SafetyFiles? = nil, worker: (any GuardWorking)? = nil,
         demoScope: DesktopProtectionScope? = nil, preferences: UserDefaults = .standard,
         runningDesktop: (@MainActor () throws -> ManagedDesktopSession)? = nil,
         managesDesktop: @escaping @MainActor (SafetyFiles, DesktopModeEvidence) -> Bool = {
             managedDesktopApplication($0, evidence: $1) != nil
         },
         observeNetwork: ((ProxyMode) async -> NetworkObservation)? = nil) {
        self.demo = demo
        self.preferences = preferences
        self.managesDesktop = managesDesktop
        protectsDesktopAutomatically = demo || preferences.object(forKey: Self.automaticProtectionKey) as? Bool ?? true
        // Test files never look at the desktop that is really running.
        self.runningDesktop = runningDesktop ?? (testFiles == nil ? { try currentSubscriptionDesktopRecord() }
                                                                 : { throw SafetyError("测试未提供桌面进程。") })
        files = testFiles ?? SafetyFiles(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeSwitcher"))
        service = GuardService(files: files, helper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ClaudeGuard"))
        self.worker = worker ?? GuardWorker(directory: files.directory, helper: service.helper)
        self.observeNetwork = observeNetwork.map { custom in { mode, _ in await custom(mode) } }
            ?? { mode, expected in await NetworkProbe().observe(mode: mode, retrySingleTimeoutFor: expected) }
        if demo {
            desktopScope = .subscription; desktopManaged = true; apiConfiguration = .subscription
            enabled = true; guardOnline = true; activeCountry = "SG"; activeProxyMode = .shadowrocket; status = "守卫在线 · 目标 SG · 退出界面后继续保护"
            guardCheckedAt = Date()
            lastDecision = SafetyDecision(.allowed, expected: "SG", observed: "SG")
            if CommandLine.arguments.contains("--demo-blocked") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewBlocked") as? Bool == true {
                demoNetwork.country = "JP"
                lastDecision = SafetyDecision(.countryMismatch, expected: "SG", observed: "JP")
                status = "演示：出口 JP 与目标 SG 不一致，已阻止打开。"
            }
            if Bundle.main.object(forInfoDictionaryKey: "CSPreviewProxyDisconnected") as? Bool == true {
                demoNetwork = NetworkObservation(proxyConnected: false, tunOnline: false, country: nil)
                lastDecision = SafetyDecision(.proxyDisconnected)
                status = "演示：模拟代理未连接。"
            }
            if CommandLine.arguments.contains("--demo-guard-unknown") {
                guardOnline = false; lastDecision = SafetyDecision(.staleReceipt)
                status = "演示：守卫回执过期，保护状态待确认。"
            }
            if demoScope == .api || CommandLine.arguments.contains("--demo-api") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewAPI") as? Bool == true {
                desktopScope = .api; desktopManaged = false
                switch Bundle.main.object(forInfoDictionaryKey: "CSPreviewAPIManager") as? String {
                case "ccswitch": apiConfiguration = .ccSwitch
                case "unknown": apiConfiguration = .unknownAPI
                default: apiConfiguration = .magpie
                }
                desktopScopeDetail = "演示：API 桌面不纳入订阅守护；CLI 同步与核验单独检查默认订阅配置。"
            }
            if CommandLine.arguments.contains("--demo-unmanaged") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewUnmanaged") as? Bool == true {
                desktopManaged = false; desktopScopeDetail = "演示：当前桌面未保护。点“保护此桌面”后生效。"
            }
            if CommandLine.arguments.contains("--demo-unprotected") {
                enabled = false; guardOnline = false; lastDecision = SafetyDecision(.disabled)
                status = "演示：保护未启用。"
            }
        } else {
            if let config = try? files.loadConfig() { country = config.expectedCountry; mode = config.proxyMode }
            watchedFilesStamp = protectionFilesStamp()
            refreshStatus()
            startDirectoryWatcher()
            timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshStatus() }
            }
        }
    }
    deinit {
        timer?.invalidate()
        watcherDebounceTask?.cancel()
        watcherReattachTask?.cancel()
        directoryWatcher?.cancel()
    }

    private func protectionFilesStamp() -> String {
        let urls = [files.receiptURL, files.configURL, files.managedDesktopURL]
        return urls.map { url in
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "-" }
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            return "\(inode):\(size):\(mtime)"
        }.joined(separator: "|")
    }

    /// Watches the support directory with O_EVTONLY|O_CLOEXEC so fresh guard receipts written
    /// every ~10s surface in the UI within ~150ms instead of waiting up to 5s for the fallback timer.
    /// Re-attaches automatically if the directory is renamed, deleted, or revoked.
    private func startDirectoryWatcher() {
        guard directoryWatcher == nil else { return }
        let fd = open(files.directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        watcherReattachTask?.cancel()
        watcherReattachTask = nil
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                               eventMask: [.write, .rename, .delete, .revoke],
                                                               queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            let invalidated = flags.contains(.rename) || flags.contains(.delete) || flags.contains(.revoke)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if invalidated {
                    self.directoryWatcher?.cancel()
                    self.directoryWatcher = nil
                    self.startDirectoryWatcher()
                    if self.directoryWatcher == nil {
                        self.scheduleWatcherReattach()
                    }
                }
                self.scheduleWatcherRefresh()
            }
        }
        source.setCancelHandler { close(fd) }
        directoryWatcher = source
        source.resume()
    }

    private func scheduleWatcherReattach() {
        watcherReattachTask?.cancel()
        watcherReattachTask = Task { @MainActor [weak self] in
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled, let self, self.directoryWatcher == nil else { return }
                self.startDirectoryWatcher()
                if self.directoryWatcher != nil {
                    self.scheduleWatcherRefresh()
                    return
                }
            }
        }
    }

    private func scheduleWatcherRefresh() {
        watcherDebounceTask?.cancel()
        watcherDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            let stamp = self.protectionFilesStamp()
            guard stamp != self.watchedFilesStamp else { return }
            self.watchedFilesStamp = stamp
            self.refreshStatus()
        }
    }

    func clearOperationError() { operationError = nil }

    private func applySaved(_ config: SafetyConfig?) {
        if activeCountry != config?.expectedCountry || activeProxyMode != config?.proxyMode {
            exitConfirmation = nil
        }
        activeCountry = config?.expectedCountry
        activeProxyMode = config?.proxyMode
    }

    static func canProtectDesktop(receipt: GuardReceipt?, config: SafetyConfig, now: Date = Date()) -> Bool {
        guard config.enabled, let receipt, receipt.isFresh(for: config, now: now) else { return false }
        return receipt.desktopScope == .subscription
            && receipt.runtimeGrace != true
            && receipt.decision.reason == .allowed
            && receipt.decision.expectedCountry == config.expectedCountry
            && receipt.decision.observedCountry == config.expectedCountry
            && receipt.termination != "failed"
    }

    func setProtectsDesktopAutomatically(_ value: Bool) {
        guard value != protectsDesktopAutomatically else { return }
        protectsDesktopAutomatically = value
        if !demo { preferences.set(value, forKey: Self.automaticProtectionKey) }
        automaticProtectionPending = false
        refreshStatus()
    }

    /// Another running copy of Switcher may have changed the preference since this one started.
    private func readAutomaticPreference() {
        let saved = preferences.object(forKey: Self.automaticProtectionKey) as? Bool ?? true
        if saved != protectsDesktopAutomatically { protectsDesktopAutomatically = saved }
    }

    enum AutomaticProof { case confirmed, awaitingCheck, refused }

    /// A receipt stays valid for longer than one guard tick, but enrolling on an old pass could put a
    /// desktop under a guard that is about to find the wrong country and quit it.
    static func automaticProof(receipt: GuardReceipt, launchedAt: Date, controllerStartedAt: Date = .distantPast,
                               unconfirmedAt: Date?, longestPass: TimeInterval = 15, now: Date = Date()) -> AutomaticProof {
        let verifiedAt = receipt.fullVerifiedAt ?? receipt.checkedAt
        // A guard pass is stamped when it ends, and one that started before the failure may combine samples
        // from both sides of it. A pass takes at most about 11 seconds, single retry included.
        if let unconfirmedAt, verifiedAt.timeIntervalSince(unconfirmedAt) <= longestPass { return .refused }
        let age = now.timeIntervalSince(verifiedAt)
        // Checks made before Switcher last quit are forgotten, so a pass from that time does not count either.
        return verifiedAt > max(launchedAt, controllerStartedAt) && age >= 0 && age <= 10 ? .confirmed : .awaitingCheck
    }

    /// Kept apart from the report on screen, which another check, an input error or a guard receipt can
    /// replace. Whatever the form was asking, only seeing the saved country leaves a guard pass usable.
    private func noteObservation(_ seen: NetworkObservation) {
        guard let saved = try? files.loadConfig(), saved.enabled, SafetyPolicy.evaluate(saved, seen).reason != .allowed else { return }
        networkUnconfirmedAt = Date()
    }

    /// Enrolls a desktop opened outside Switcher. Anything uncertain is left to the Protect This
    /// Desktop button: enrolling is what lets the guard quit the app on a later network mismatch.
    /// Returns true while only the guard's next network check is missing.
    private func protectDesktopAutomatically(config: SafetyConfig, receipt: GuardReceipt, afterOperation: Bool) -> Bool {
        // The service lookup above took a moment, and enrolling cannot be undone by the preference.
        readAutomaticPreference()
        guard !demo, protectsDesktopAutomatically, !desktopManaged, !working || afterOperation, !checking, enabled, guardOnline,
              desktopScope == .subscription, lastDecision.allowed, !automaticProtectionBlocked(),
              Self.canProtectDesktop(receipt: receipt, config: config),
              let record = try? runningDesktop() else { return false }
        let evidence = DesktopModeInspector.evidence(support: files.directory.deletingLastPathComponent())
        guard record.startedInSubscriptionMode(evidence), files.guardKeepsRecord(for: evidence) else { return false }
        switch Self.automaticProof(receipt: receipt, launchedAt: record.launchedAt, controllerStartedAt: startedAt,
                                    unconfirmedAt: networkUnconfirmedAt, longestPass: longestGuardPass) {
        case .refused: return false
        case .awaitingCheck: return true
        case .confirmed: break
        }
        // The guard commits its receipt under the same lock, so a newer failure cannot slip in between.
        try? files.withCommitLock {
            guard (try? files.loadConfig()) == config, files.loadReceipt() == receipt else { return }
            try files.save(record, to: files.managedDesktopURL)
        }
        refreshScope()
        return false
    }

    /// The explicit action also covers a running app whose starting mode cannot be proven.
    func protectCurrentDesktop() async {
        guard !working, !checking, !desktopManaged, enabled, guardOnline,
              desktopScope == .subscription, lastDecision.allowed else { return }
        operationError = nil
        if demo {
            desktopManaged = true; desktopScopeDetail = "演示：当前订阅桌面已由用户确认纳入保护。"; return
        }
        working = true; defer { working = false }
        do {
            automaticProtectionPending = false
            let record = try currentSubscriptionDesktopRecord()
            guard let config = try? files.loadConfig(), config.enabled,
                  await worker.registered(), enabled, guardOnline, !desktopManaged, !checking,
                  desktopScope == .subscription, lastDecision.allowed, (try? files.loadConfig()) == config,
                  Self.canProtectDesktop(receipt: files.loadReceipt(), config: config) else {
                operationError = "保护服务或配置尚未就绪，未改变当前桌面的保护范围。"; return
            }
            guard try currentSubscriptionDesktopRecord() == record else {
                throw SafetyError("桌面进程或配置已变化，尚未确认保护范围，请重试。")
            }
            try files.save(record, to: files.managedDesktopURL)
            guard files.loadManagedDesktop() == record, managedDesktopApplication(files) != nil else {
                throw SafetyError("桌面进程或配置已变化，尚未确认保护范围，请重试。")
            }
            await refreshStatusAsync(afterOperation: true)
        } catch { operationError = error.localizedDescription }
    }

    func refreshScope() {
        guard !demo else { return }
        let evidence = DesktopModeInspector.evidence(support: files.directory.deletingLastPathComponent())
        desktopScope = evidence.scope
        apiConfiguration = APIConfigurationInspector.read(support: files.directory.deletingLastPathComponent(), scope: desktopScope)
        desktopManaged = managesDesktop(files, evidence)
        switch desktopScope {
        case .api: desktopScopeDetail = "API 配置不纳入订阅桌面守护；从原工具启动的进程不会被接管。"
        case .unknown: desktopScopeDetail = "无法确认订阅配置，桌面入口暂停；不会按进程名关闭现有客户端。"
        case .subscription:
            desktopScopeDetail = desktopManaged ? "只管理本候选入口记录的订阅桌面进程。" : "订阅配置已识别；当前桌面未保护。点“保护此桌面”后生效。"
        }
    }

    func refreshStatus() {
        guard !demo else { return }
        // Expiry remains visible even if a service query is still waiting off the UI actor.
        if let config = try? files.loadConfig(), config.enabled,
           files.loadReceipt()?.isFresh(for: config) != true {
            guardOnline = false; guardInRuntimeGrace = false; lastDecision = SafetyDecision(.staleReceipt); status = lastDecision.message
        }
        guard !refreshing, !working else { return }
        refreshing = true
        Task { await refreshStatusAsync(); refreshing = false }
    }
    private func refreshStatusAsync(afterOperation: Bool = false) async {
        guard !demo, !working || afterOperation else { return }
        readAutomaticPreference()
        startDirectoryWatcher()
        watchedFilesStamp = protectionFilesStamp()
        let saved = try? files.loadConfig()
        if let saved {
            if files.loadReceipt()?.isFresh(for: saved) != true { guardOnline = false }
        } else { guardOnline = false }
        let registered = await worker.registered()
        guard !working || afterOperation else { return }
        let latest = try? files.loadConfig()
        guard latest == saved else { applySaved(latest); guardOnline = false; return }
        var pending = false
        defer { if automaticProtectionPending != pending { automaticProtectionPending = pending } }
        refreshScope(); applySaved(saved)
        guard let config = saved else {
            enabled = registered; guardOnline = false; guardInRuntimeGrace = false
            lastDecision = SafetyDecision(registered || FileManager.default.fileExists(atPath: files.configURL.path) ? .invalidConfig : .disabled)
            status = lastDecision.message; return
        }
        enabled = config.enabled
        guard config.enabled else {
            guardOnline = false; guardInRuntimeGrace = false; lastDecision = SafetyDecision(.disabled); lastOperationRefused = false; status = lastDecision.message; return
        }
        guard registered else {
            guardOnline = false; guardInRuntimeGrace = false; lastDecision = SafetyDecision(.guardUnavailable); status = lastDecision.message; return
        }
        guard let receipt = files.loadReceipt(), receipt.isFresh(for: config) else {
            guardOnline = false; guardInRuntimeGrace = false; lastDecision = SafetyDecision(.staleReceipt); status = lastDecision.message; return
        }
        guardOnline = true
        guardCheckedAt = receipt.checkedAt
        let effective = Self.effectiveDecision(for: receipt, config: config)
        lastDecision = effective
        guardInRuntimeGrace = receipt.runtimeGrace == true && effective.reason == .countryUnknown
        if effective.allowed || effective.reason == .disabled { lastOperationRefused = false }
        status = (lastDecision.allowed || guardInRuntimeGrace) ? "网络门禁已就绪 · 目标 \(config.expectedCountry)" : lastDecision.message
        syncDiagnosticFromFreshReceipt(receipt, decision: effective, config: config)
        pending = protectDesktopAutomatically(config: config, receipt: receipt, afterOperation: afterOperation)
        if pending { desktopScopeDetail = "正在等待网络检查，通过后自动保护；也可以现在点“保护此桌面”。" }
    }

    private static func effectiveDecision(for receipt: GuardReceipt, config: SafetyConfig) -> SafetyDecision {
        if receipt.termination == "failed" { return SafetyDecision(.terminationFailed) }
        if receipt.decision.reason == .cloudflareChallenge { return receipt.decision }
        guard receipt.decision.allowed else { return receipt.decision }
        guard receipt.decision.expectedCountry == config.expectedCountry,
              let observed = receipt.decision.observedCountry, !observed.isEmpty else {
            return SafetyDecision(.countryUnknown, expected: config.expectedCountry)
        }
        guard observed == config.expectedCountry else {
            return SafetyDecision(.countryMismatch, expected: config.expectedCountry, observed: observed)
        }
        return receipt.decision
    }

    private func publishReport(_ report: ManualNetworkCheck) {
        reportRevision &+= 1
        lastCheckReport = report
    }

    /// Syncs a fresh guard receipt into `lastCheckReport`:
    /// - Newer failing/inconsistent receipts always advance `reportRevision` (discarding any stale
    ///   in-flight automatic check) and immediately invalidate any older passing report for the
    ///   saved config even while the user is editing a draft, without fabricating observations.
    /// - Passing receipts sync only when there are no unsaved edits and no newer report exists.
    private func syncDiagnosticFromFreshReceipt(_ receipt: GuardReceipt, decision: SafetyDecision, config: SafetyConfig) {
        if decision.allowed {
            guard !hasUnsavedChanges else { return }
            if let existing = lastCheckReport, existing.checkedAt >= receipt.checkedAt { return }
            let observation = NetworkObservation(proxyConnected: true, tunOnline: true,
                                                 country: decision.observedCountry,
                                                 cloudflareChallenge: decision.reason == .cloudflareChallenge)
            publishReport(ManualNetworkCheck(checkedAt: receipt.checkedAt, targetCountry: config.expectedCountry,
                                             observation: observation, decision: decision,
                                             validationMessage: nil, origin: .guardReceipt,
                                             proxyMode: config.proxyMode))
            lastCheckedAt = receipt.checkedAt
            return
        }
        if receipt.runtimeGrace == true && decision.reason == .countryUnknown {
            // One-tick transient grace preserves the recent passing diagnostic on screen without
            // synthesizing a new passing report; a second consecutive miss drops grace and invalidates.
            return
        }
        let isNewFailure = lastFailedGuardReceiptAt.map { receipt.checkedAt > $0 } ?? true
        if isNewFailure {
            lastFailedGuardReceiptAt = receipt.checkedAt
            reportRevision &+= 1
        }
        guard let existing = lastCheckReport, existing.passed, existing.checkedAt < receipt.checkedAt,
              existing.targetCountry == config.expectedCountry, existing.proxyMode == config.proxyMode else { return }
        exitConfirmation = nil
        publishReport(ManualNetworkCheck(checkedAt: receipt.checkedAt, targetCountry: config.expectedCountry,
                                         observation: nil, decision: decision,
                                         validationMessage: nil, origin: .guardReceipt,
                                         proxyMode: config.proxyMode))
        lastCheckedAt = receipt.checkedAt
    }

    func enable() async {
        guard !working else { return }
        operationError = nil
        if demo {
            do {
                let config = try SafetyConfig(enabled: true, expectedCountry: country, proxyMode: mode).validated()
                if CommandLine.arguments.contains("--demo-operation-error") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewOperationError") as? Bool == true {
                    throw SafetyError("演示：配置无法写入；保护设置没有改变。")
                }
                country = config.expectedCountry; activeCountry = config.expectedCountry; activeProxyMode = config.proxyMode
                enabled = true; guardOnline = true; lastDecision = SafetyPolicy.evaluate(config, demoNetwork)
                status = "演示：" + lastDecision.message
            } catch { operationError = error.localizedDescription }
            return
        }
        working = true; operationPhase = .starting
        defer { working = false; operationPhase = .idle }
        do {
            let config = try SafetyConfig(enabled: true, expectedCountry: country, proxyMode: mode).validated()
            requestedConfig = config
            try await worker.enable(config)
            failedOperation = nil
            country = config.expectedCountry
            await refreshStatusAsync(afterOperation: true)
        } catch {
            failedOperation = .starting
            await refreshStatusAsync(afterOperation: true)
            operationError = error.localizedDescription
        }
    }
    func disable() {
        guard !working else { return }
        operationError = nil
        if demo { enabled = false; guardOnline = false; lastDecision = SafetyDecision(.disabled); lastOperationRefused = false; status = "演示：保护已停止"; return }
        working = true; operationPhase = .stopping
        Task {
            defer { working = false; operationPhase = .idle }
            do { try await worker.disable(); failedOperation = nil; await refreshStatusAsync(afterOperation: true) }
            catch { failedOperation = .stopping; await refreshStatusAsync(afterOperation: true); operationError = error.localizedDescription }
        }
    }
    func retryProtection() async {
        guard !working else { return }
        if failedOperation == .stopping { disable(); return }
        if demo { await enable(); return }
        guard let saved = (try? files.loadConfig()).flatMap({ $0.enabled ? $0 : nil }) ?? requestedConfig else {
            await enable(); return
        }
        working = true; operationPhase = .retrying; operationError = nil
        defer { working = false; operationPhase = .idle }
        do {
            try await worker.retry(saved)
            failedOperation = nil
            await refreshStatusAsync(afterOperation: true)
        } catch {
            failedOperation = .starting
            await refreshStatusAsync(afterOperation: true)
            operationError = error.localizedDescription
        }
    }

    /// Read-only auto-refresh when the protection drawer opens with a missing, observation-less,
    /// or stale check. Skips while edits are unsaved or a fresh check with a live observation for
    /// the current inputs is already on screen without a newer guard failure.
    func refreshDiagnosticIfStale(now: Date = Date()) async {
        guard !demo, !checking, !working, !hasEditedSettings else { return }
        let target = country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let report = lastCheckReport, report.validationMessage == nil,
           report.observation != nil,
           report.targetCountry == target, report.proxyMode == mode {
            let age = now.timeIntervalSince(report.checkedAt)
            let supersededByGuardFailure = enabled && guardOnline && !lastDecision.allowed
                && (guardCheckedAt.map { $0 > report.checkedAt } ?? true)
            if !supersededByGuardFailure, age >= 0 && age <= SafetyConfig.maximumReceiptAge { return }
        }
        await checkNow(origin: .automatic)
    }

    /// Read-only diagnosis of the form's inputs; never starts the guard or changes its decision.
    func checkNow(origin: NetworkCheckOrigin = .manualInput) async {
        guard !checking, !working else { return }
        let startingRevision = reportRevision
        checking = true
        if origin == .manualInput { exitConfirmation = nil }
        // Enrollment waits while a check runs, so settle its state as soon as the result is in.
        defer { checking = false; refreshStatus() }
        let config: SafetyConfig
        do { config = try SafetyConfig(enabled: true, expectedCountry: country, proxyMode: mode).validated() }
        catch {
            guard origin != .automatic || (reportRevision == startingRevision && !hasEditedSettings) else { return }
            lastCheckSummary = error.localizedDescription
            let checkedAt = Date()
            lastCheckedAt = checkedAt
            publishReport(ManualNetworkCheck(checkedAt: checkedAt, targetCountry: nil, observation: nil,
                                             decision: SafetyDecision(.invalidConfig), validationMessage: error.localizedDescription,
                                             origin: origin))
            return
        }
        // Fictional preview only: expose the loading state without interrupting
        // the real proxy or using a real account as a failure fixture.
        if demo && Bundle.main.object(forInfoDictionaryKey: "CSPreviewSlowNetworkCheck") as? Bool == true {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
        let observation = demo ? demoNetwork : await observeNetwork(config.proxyMode, config.expectedCountry)
        if !demo { noteObservation(observation) }
        if origin == .automatic, reportRevision != startingRevision || hasEditedSettings { return }
        let decision = SafetyPolicy.evaluate(config, observation)
        let route = observation.routesDisagree ? "各域名国家不一致" : (observation.country ?? "未知")
        lastCheckSummary = "\(decision.allowed ? "网络检测通过" : "网络检测未通过") · 本次目标 \(config.expectedCountry)\n"
            + "代理：\(observation.proxyConnected ? "已连接" : "未连接")；TUN：\(observation.tunOnline ? "在线" : "未检测到")；出口国家：\(route)。\n"
            + "仅按当前输入检测；未保存设置或改变保护开关。"
        let checkedAt = Date()
        lastCheckedAt = checkedAt
        publishReport(ManualNetworkCheck(checkedAt: checkedAt, targetCountry: config.expectedCountry,
                                         observation: observation, decision: decision, validationMessage: nil,
                                         origin: origin, proxyMode: config.proxyMode))
        if origin == .manualInput, decision.allowed, !hasUnsavedChanges {
            exitConfirmation = checkedAt
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if self?.exitConfirmation == checkedAt { self?.exitConfirmation = nil }
            }
        } else if !decision.allowed {
            exitConfirmation = nil
        }
    }
    func preflight(target: ProtectedTarget = .desktop,
                   observe: ((ProxyMode) async -> NetworkObservation)? = nil) async -> SafetyDecision {
        var checkedConfig: SafetyConfig?
        var checkedNetwork: NetworkObservation?
        func finish(_ decision: SafetyDecision) -> SafetyDecision {
            guard observe == nil else { return decision }
            lastDecision = decision; status = decision.message
            if !decision.allowed { guardInRuntimeGrace = false }
            lastOperationRefused = !decision.allowed && decision.reason != .disabled
            let date = Date()
            lastCheckedAt = date; lastCheckSummary = decision.message
            if !decision.allowed { exitConfirmation = nil }
            publishReport(ManualNetworkCheck(checkedAt: date, targetCountry: checkedConfig?.expectedCountry,
                observation: checkedNetwork, decision: decision, validationMessage: nil,
                origin: .operation, proxyMode: checkedConfig?.proxyMode))
            return decision
        }
        if demo {
            checkedConfig = SafetyConfig(enabled: enabled, expectedCountry: activeCountry ?? country, proxyMode: activeProxyMode ?? mode)
            if target == .desktop && desktopScope != .subscription { return finish(SafetyDecision(.unsupportedMode)) }
            if target == .subscriptionUsage && desktopScope == .unknown { return finish(SafetyDecision(.unsupportedMode)) }
            checkedNetwork = demoNetwork
            return finish(lastDecision)
        }
        guard !working else { return SafetyDecision(.guardUnavailable) }
        guard let config = try? files.loadConfig() else {
            let exists = FileManager.default.fileExists(atPath: files.configURL.path)
            let registered = await worker.registered()
            applySaved(nil)
            return finish(SafetyDecision(exists || registered ? .invalidConfig : .disabled))
        }
        checkedConfig = config
        applySaved(config); enabled = config.enabled; refreshScope()
        guard config.enabled else { return finish(SafetyDecision(.disabled)) }
        if target == .desktop && desktopScope != .subscription { return finish(SafetyDecision(.unsupportedMode)) }
        if target == .subscriptionUsage && desktopScope == .unknown { return finish(SafetyDecision(.unsupportedMode)) }
        guard await worker.registered() else { guardOnline = false; return finish(SafetyDecision(.guardUnavailable)) }
        guardOnline = files.loadReceipt()?.isFresh(for: config) == true
        // Allow one bounded 3s retest when two routes already confirm the target country and a single
        // route hits a transient timeout/proxy 503; all three routes must still confirm target to pass.
        let network = await (observe.map { custom in { mode, _ in await custom(mode) } } ?? observeNetwork)(config.proxyMode, config.expectedCountry)
        checkedNetwork = network
        if observe == nil { noteObservation(network) }
        guard (try? files.loadConfig()) == config else { applySaved(nil); return finish(SafetyDecision(.invalidConfig)) }
        refreshScope()
        let registered = await worker.registered(), receipt = files.loadReceipt()
        guard (try? files.loadConfig()) == config else { applySaved(nil); return finish(SafetyDecision(.invalidConfig)) }
        guardOnline = registered && receipt?.isFresh(for: config) == true
        return finish(LaunchGate.evaluate(config: config, registered: registered, receipt: receipt,
                                         network: network, target: target, desktopScope: desktopScope))
    }
}
