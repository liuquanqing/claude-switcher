import Foundation
import CryptoKit
import SwitcherCore

struct LocalAccountObservation: Equatable {
    let desktopAccountID: String?
    let fingerprint: String
    var cliIdentityFingerprint: String? = nil
    var desktopFingerprint: String? = nil
    /// nil when the desktop configuration exists but could not be read.
    var desktopSignedIn: Bool? = nil

    static func read(desktop: URL, cli: URL, profile: String, scope: DesktopProtectionScope) -> Self {
        // Select auth metadata only: quota-cache or unrelated preference writes are not a login change.
        let config = (try? Data(contentsOf: desktop)).flatMap { try? CLIJSON.object($0) }
        let unreadable = config == nil && FileManager.default.fileExists(atPath: desktop.path)
        let document = (try? Data(contentsOf: cli)).flatMap { try? CLIJSON.object($0) }
        let account = config?["lastKnownAccountUuid"] as? String
        let desktopFields: [String: Any] = ["profile": profile, "scope": scope.rawValue,
            "desktopAccount": account ?? "", "desktopToken": config?["oauth:tokenCacheV2"] as? String ?? ""]
        var fields = desktopFields
        fields["cliIdentity"] = document?["oauthAccount"] ?? NSNull()
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)) ?? Data()
        let desktopData = (try? JSONSerialization.data(withJSONObject: desktopFields, options: .sortedKeys)) ?? Data()
        let cliData = (try? JSONSerialization.data(withJSONObject: ["identity": document?["oauthAccount"] ?? NSNull()], options: .sortedKeys)) ?? Data()
        return Self(desktopAccountID: account, fingerprint: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                    cliIdentityFingerprint: SHA256.hash(data: cliData).map { String(format: "%02x", $0) }.joined(),
                    desktopFingerprint: SHA256.hash(data: desktopData).map { String(format: "%02x", $0) }.joined(),
                    desktopSignedIn: unreadable ? nil : account?.isEmpty == false
                        && (config?["oauth:tokenCacheV2"] as? String)?.isEmpty == false)
    }
}

@MainActor extension Store {
    func applyLocalAccountObservation(_ observation: LocalAccountObservation) -> Bool {
        let previous = localAccountObservation
        let desktopChanged: Bool
        if let previous {
            if let oldDesktop = previous.desktopFingerprint, let newDesktop = observation.desktopFingerprint {
                desktopChanged = oldDesktop != newDesktop
            } else {
                desktopChanged = previous != observation
            }
        } else {
            desktopChanged = false
        }
        let cliChanged = previous != nil && previous?.cliIdentityFingerprint != observation.cliIdentityFingerprint
        localAccountObservation = observation
        if protection.desktopScope == .subscription {
            updateTerminalSignIn {
                $0.observeDesktop(account: observation.desktopAccountID, signedIn: observation.desktopSignedIn)
            }
        }
        if desktopChanged { usageRefreshPolicy.credentialsChanged(profile: current); usageCatchUpPending = true }
        if cliChanged {
            resetCurrentCLIRecoveryObservation()
            invalidateCLIStatus()
            cliConnection.defaultLoginDidChange()
        }
        if protection.desktopScope == .subscription,
           let actual = observation.desktopAccountID, let saved = active?.snapshot?.identity.accountID,
           CLIReportedStatus.sameAccountRecord(CLIIdentity(accountID: actual, organizationID: nil, email: nil),
                                               CLIIdentity(accountID: saved, organizationID: nil, email: nil)) == false,
           let index = profiles.firstIndex(where: { $0.name == current }) {
            // An external login can change in place, without the .current marker moving.
            // Keep the disk's historical sample; stop presenting it as the new active identity.
            profiles[index].snapshot = nil; profiles[index].usageState = .notRequested
            resetCurrentCLIRecoveryObservation()
            invalidateCLIStatus()
            updateCLIRoute()
            cliConnection.contextDidChange()
        }
        return desktopChanged
    }

    func observeAccountMetadata(importUsage: Bool = true, forceCLICheck: Bool = false) async -> Bool {
        reloadList(); protection.refreshScope()
        let observation = LocalAccountObservation.read(desktop: liveDir.appendingPathComponent("config.json"),
                                                       cli: claudeJSON, profile: current, scope: protection.desktopScope)
        let changed = applyLocalAccountObservation(observation)
        let now = Date()
        let interval: TimeInterval = (panelIsVisible() || cliConnection.phase == .waitingForLogin) ? 15 : 60
        let cliDue = forceCLICheck || changed || cliStatusCheckedAt == nil
            || cliConnection.phase == .waitingForLogin
            || now.timeIntervalSince(cliStatusCheckedAt ?? .distantPast) >= interval
        if cliDue {
            await refreshCLI(verify: false)
        }
        cliConnection.contextDidChange()
        cliConnection.refreshLocalRecord()
        // A running official CLI may have written a new sample between network polls.
        if importUsage, let sample = try? await readSelectedCLIUsageCache(),
           sample.fetchedAt <= Date(),
           profiles.contains(where: { $0.snapshot?.identity.samePrincipal(as: sample.identity) == true
               && ($0.snapshot?.fetchedAt ?? .distantPast) < sample.fetchedAt }) {
            applyOfficialUsage(sample)
        }
        onChange?()
        return changed
    }

    func automaticRefresh(forceCLICheck: Bool = false, trigger: UsageRefreshPolicy.Trigger = .periodic) async {
        await refreshAccountState(forceCLICheck: forceCLICheck, trigger: trigger)
        await continueWithTerminalSignIn()
    }

    private func refreshAccountState(forceCLICheck: Bool, trigger: UsageRefreshPolicy.Trigger) async {
        guard !isDemo, !updating, busy == nil, !refreshing, !cliStatusRefreshing, !automaticRefreshInProgress, !statusRefreshInProgress else { return }
        automaticRefreshInProgress = true
        defer { automaticRefreshInProgress = false }
        // Skill discovery is independent of the desktop quota, CLI login and network.
        if Date().timeIntervalSince(lastSkillRefresh ?? .distantPast) >= 60 {
            lastSkillRefresh = Date()
            let home = FileManager.default.homeDirectoryForCurrentUser
            let repo = CLIRoute.SharePreferencesRepository(file: cliSharingFile)
            Task.detached(priority: .utility) {
                _ = try? CLIRoute.refreshPersonalSkills(home: home, preferences: repo)
            }
        }
        // Metadata observation is cheap. Only the active subscription desktop
        // gets a bounded, silent usage request when the sample is due.
        // Never read the foreign file-based "Claude Code-credentials" keychain item
        // from background polling: macOS login.keychain-db ignores interactionNotAllowed
        // on ACL prompts after Claude Code recreates the item on token refresh.
        let accountChanged = await observeAccountMetadata(forceCLICheck: forceCLICheck)
        guard protection.desktopScope == .subscription, claudeRunning || panelIsVisible(),
              protection.enabled, let profile = active, profile.signedIn || localAccountObservation?.desktopAccountID != nil else { return }
        let name = current, now = Date()
        // An older application's fresh quota sample may carry no identity.
        let sampled = profile.snapshot?.identity.isComplete == true ? profile.snapshot?.fetchedAt : nil
        let resetsAt = [profile.snapshot?.session?.resetsAt, profile.snapshot?.weekly?.resetsAt,
                        profile.snapshot?.weeklyFable?.resetsAt, profile.snapshot?.weeklySonnet?.resetsAt,
                        profile.snapshot?.weeklyOpus?.resetsAt].compactMap { $0 }
        let effectiveTrigger: UsageRefreshPolicy.Trigger = accountChanged || terminalSignIn.awaitsDesktopIdentity
            ? .identityChanged : trigger
        guard usageRefreshPolicy.shouldRequest(profile: name, sampledAt: sampled, resetsAt: resetsAt,
                                               active: true, trigger: effectiveTrigger, now: now),
              usageRefreshPolicy.permitsExplicitRequest(profile: name, now: now) else { return }
        usageRefreshPolicy.began(profile: name, now: now)
        do {
            _ = try await refreshCurrentDesktopUsage(allowInteraction: false)
            usageNotice = nil
            linkedUsageDetails = nil
        } catch {
            guard current == name else { return }
            usageRefreshPolicy.failed(profile: name, now: Date(), retryAfter: (error as? DesktopUsageHTTPFailure)?.retryAfter)
        }
    }
}
