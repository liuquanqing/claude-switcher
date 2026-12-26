import Foundation
import AppKit
import OSLog
import SwitcherCore

@main
struct ClaudeGuard {
    private static let lifecycleLog = Logger(subsystem: "dev.claudeswitcher", category: "desktop-lifecycle")

    static func main() async {
        guard CommandLine.arguments.count == 3,
              ["--config", "--check"].contains(CommandLine.arguments[1]) else { exit(2) }
        let readOnly = CommandLine.arguments[1] == "--check"
        let configURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let files = SafetyFiles(directory: configURL.deletingLastPathComponent())
        guard configURL == files.configURL else { exit(2) }
        let support = files.directory.deletingLastPathComponent()
        if readOnly {
            let config: SafetyConfig
            do { config = try files.loadConfig() }
            catch { printDecision(SafetyDecision(.invalidConfig)); exit(1) }
            let network = config.enabled ? await NetworkProbe().observe(mode: config.proxyMode)
                : NetworkObservation(proxyConnected: false, tunOnline: false, country: nil)
            let decision = SafetyPolicy.evaluate(config, network)
            printDecision(decision)
            exit(decision.allowed ? 0 : 1)
        }
        let executed: Bool
        do {
            executed = (try await files.withGuardLock {
                await runLockedTick(files: files, support: support)
            }) != nil
        } catch {
            exit(1)
        }
        if !executed { exit(0) }
    }

    private static func runLockedTick(files: SafetyFiles, support: URL) async {
        let initialEvidence = DesktopModeInspector.evidence(support: support)
        let scope = initialEvidence.scope
        let session = files.loadManagedDesktop()
        let previous = files.loadReceipt()
        let config: SafetyConfig
        do { config = try files.loadConfig() }
        catch {
            // Invalid configuration cannot silently disable an installed guard.
            let fallback = SafetyConfig(enabled: true)
            let action = await stopClaude(session: session, support: support, files: files, expectedConfig: nil)
            recordStopResult(action, reason: .invalidConfig)
            let seq = (previous?.probeSequence ?? 0) + 1
            let managed = await isManaged(session, support: support)
            var receipt = GuardReceipt(config: fallback, decision: SafetyDecision(.invalidConfig), termination: action,
                                       desktopScope: scope, desktopManaged: managed,
                                       heartbeatAt: Date(), probeSequence: seq)
            receipt.supportsUnchangedModeMarker = true
            receipt.supportsExplicitPrimaryMode = true
            try? files.withCommitLock {
                // Only commit invalidConfig receipt if config is still invalid.
                if (try? files.loadConfig()) == nil {
                    try files.save(receipt, to: files.receiptURL)
                }
            }
            exit(1)
        }
        let now = Date()
        if config.enabled {
            let link = await NetworkProbe.inspectLocalLink(mode: config.proxyMode)
            if GuardTickPolicy.shouldSkipExternalProbe(previous: previous, config: config,
                                                       proxyConnected: link.proxyConnected,
                                                       tunOnline: link.tunOnline, now: now),
               let previous {
                let currentEvidence = DesktopModeInspector.evidence(support: support)
                let currentScope = currentEvidence.scope
                let authorized = session.flatMap { record in
                    record.authorizes(initialEvidence) && record.authorizes(currentEvidence) ? record : nil
                }
                let managed = await isManaged(authorized, support: support)
                do {
                    try files.withCommitLock {
                        guard (try? files.loadConfig()) == config, files.loadManagedDesktop() == session else { return }
                        if authorized == nil, session != nil {
                            try? FileManager.default.removeItem(at: files.managedDesktopURL)
                        }
                        let latest = files.loadReceipt()
                        let nextSeq = max(previous.probeSequence ?? 0, latest?.probeSequence ?? 0) + 1
                        let receipt = GuardTickPolicy.heartbeatReceipt(from: previous, now: now,
                                                                       desktopScope: currentScope,
                                                                       desktopManaged: managed,
                                                                       sequence: nextSeq)
                        try files.save(receipt, to: files.receiptURL)
                    }
                } catch { exit(1) }
                return
            }
        }
        let retryCountry = config.enabled ? config.expectedCountry : nil
        let outcome = config.enabled
            ? await NetworkProbe().observeDetailed(mode: config.proxyMode, retrySingleTimeoutFor: retryCountry)
            : GuardProbeOutcome(observation: NetworkObservation(proxyConnected: false, tunOnline: false, country: nil))
        // A user may stop protection or change its target while the request is pending.
        guard (try? files.loadConfig()) == config, files.loadManagedDesktop() == session else { return }
        let currentEvidence = DesktopModeInspector.evidence(support: support)
        let currentScope = currentEvidence.scope
        let authorized = session.flatMap { record in
            record.authorizes(initialEvidence) && record.authorizes(currentEvidence) ? record : nil
        }
        var expectedSession = session
        if authorized == nil, session != nil, files.loadManagedDesktop() == session {
            // An observed loss of mode evidence requires a fresh confirmation.
            // Do not give the revoked record to this tick's stop operation.
            do {
                try files.withCommitLock {
                    if files.loadManagedDesktop() == session {
                        try FileManager.default.removeItem(at: files.managedDesktopURL)
                        expectedSession = nil
                    }
                }
            } catch {
                lifecycleLog.error("Failed to revoke stale managed-desktop record: \(error.localizedDescription, privacy: .public)")
            }
        }
        let completedAt = Date()
        let managed = await isManaged(authorized, support: support)
        let rawReceipt = await GuardEngine.tick(config: config, network: outcome.observation,
            stop: { await stopClaude(session: authorized, support: support, files: files, expectedConfig: config) },
            now: completedAt, desktopScope: currentScope, desktopManaged: managed)
        recordStopResult(rawReceipt.termination, reason: rawReceipt.decision.reason)
        do {
            try files.withCommitLock {
                guard (try? files.loadConfig()) == config, files.loadManagedDesktop() == expectedSession else { return }
                let latest = files.loadReceipt()
                let nextSeq = max(previous?.probeSequence ?? 0, latest?.probeSequence ?? 0) + 1
                let receipt = GuardTickPolicy.annotateReceipt(rawReceipt, previous: previous, outcome: outcome,
                                                              sequence: nextSeq, probeStartedAt: now, now: completedAt)
                if receipt.runtimeGrace == true {
                    lifecycleLog.notice("Single transient route timeout held for one grace tick")
                }
                try files.save(receipt, to: files.receiptURL)
            }
        } catch { exit(1) }
    }

    static func printDecision(_ decision: SafetyDecision) {
        struct CheckReport: Encodable {
            let scope = "network_policy_only"
            let launchGate = "not_evaluated"
            let authenticatedAccount = "not_evaluated"
            let processAction = "none"
            let runtimeStateWritten = false
            let decision: SafetyDecision
        }
        if let data = try? JSONEncoder().encode(CheckReport(decision: decision)) {
            print(String(decoding: data, as: UTF8.self))
        }
    }

    @MainActor static func application(_ session: ManagedDesktopSession?, support: URL) -> NSRunningApplication? {
        guard let session, let application = NSRunningApplication(processIdentifier: session.pid),
              application.bundleIdentifier == "com.anthropic.claudefordesktop",
              session.authorizes(DesktopModeInspector.evidence(support: support)),
              session.matches(pid: application.processIdentifier, launchedAt: application.launchDate) else { return nil }
        return application
    }
    @MainActor static func isManaged(_ session: ManagedDesktopSession?, support: URL) -> Bool { application(session, support: support) != nil }

    private static func recordStopResult(_ action: String, reason: SafetyReason) {
        guard action == "closed" || action == "failed" else { return }
        lifecycleLog.notice("Network guard close result: \(action, privacy: .public); reason: \(reason.rawValue, privacy: .public)")
    }

    @MainActor static func stopClaude(session: ManagedDesktopSession?, support: URL,
                                      files: SafetyFiles, expectedConfig: SafetyConfig?) async -> String {
        func stillAuthorized() -> Bool {
            guard files.loadManagedDesktop() == session else { return false }
            if let expectedConfig {
                return (try? files.loadConfig()) == expectedConfig
            }
            return (try? files.loadConfig()) == nil
        }
        let initialResult: String
        do {
            initialResult = try files.withCommitLock {
                guard stillAuthorized(), let owned = application(session, support: support) else { return "not_managed" }
                lifecycleLog.notice("Network guard requested managed Claude Desktop to quit")
                owned.terminate()
                return "terminating"
            }
        } catch {
            return "failed"
        }
        guard initialResult == "terminating" else { return initialResult }
        for _ in 0..<8 {
            if application(session, support: support) == nil { return "closed" }
            if !stillAuthorized() { return "not_needed" }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let forceResult: String
        do {
            forceResult = try files.withCommitLock {
                guard stillAuthorized() else { return "not_needed" }
                if let remaining = application(session, support: support) {
                    lifecycleLog.notice("Network guard requested forced termination of managed Claude Desktop")
                    remaining.forceTerminate()
                }
                return "forcing"
            }
        } catch {
            return "failed"
        }
        guard forceResult == "forcing" else { return forceResult }
        for _ in 0..<4 {
            if application(session, support: support) == nil { return "closed" }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return application(session, support: support) == nil ? "closed" : "failed"
    }
}
