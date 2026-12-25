import Foundation
import Security
import SwitcherCore

struct DesktopOnlySwitchOffer: Equatable {
    let source: String
    let target: String
    let reason: String
}

@MainActor extension Store {
    func confirmDesktopOnlySwitch() async {
        guard busy == nil, !refreshing, !currentCLIRecoveryRunning, let offer = desktopOnlyOffer else { return }
        desktopOnlyOffer = nil
        await switchDesktopOnly(from: offer.source, to: offer.target, announce: true)
    }

    /// Desktop and CLI outcomes are independent. Never publish an unchecked login.
    func switchDesktopOnly(from source: String, to target: String, announce: Bool = false) async {
        banner = nil; busy = "检查网络与桌面档案…"
        // Before anything moves: a window for the account being left must not start its sign-in later.
        cliConnection.recallUnstartedSignIn()
        defer { busy = nil }
        if isDemo {
            let gate = await protection.preflight()
            guard gate.allowed else { banner = gate.message; return }
            guard current == source else { banner = "当前档案已变化，请重新选择。"; return }
            current = target
            cliStatus = .unverified
            cliStatusDetail = nil; cliStatusCheckedAt = nil; cliStandaloneVerified = false
            cliProfile = target; cliEmail = profiles.first { $0.name == target }?.snapshot?.email
            cliStatus = cliEmail == nil ? .needsLogin : .matched
            cliFollowPending = nil
            cliStatusCheckedAt = cliEmail == nil ? nil : Date()
            if announce { banner = "演示：桌面与默认终端登录已一起切换。" }
            return
        }
        let terminalsBefore = runningCLITerminals()
        if cliRoutingEnabled {
            guard suspendCLIRouteForSwitch() else {
                resumeCLIRouteAfterSwitch()
                banner = "无法挂起旧 CLI 路由，已中止切换以免新终端继续使用旧账号。"
                return
            }
        }
        defer { if cliRoutingEnabled { resumeCLIRouteAfterSwitch() } }
        do {
            let targetConfig = parkDir.appendingPathComponent(target).appendingPathComponent("claude_desktop_config.json")
            try await DesktopOnlyFlow.run(transaction: ProfileTransaction(live: liveDir, parked: parkDir, marker: currentFile),
                from: source, to: target, current: confirmedCurrentProfile, subscriptionMode: {
                    let documents: [Data]
                    do { documents = [try Data(contentsOf: targetConfig)] }
                    catch let e as CocoaError where e.code == .fileReadNoSuchFile { documents = [] }
                    return DesktopModeInspector.read(support: support) == .subscription && DesktopModeInspector.classify(documents) == .subscription
                }, quit: { await quitClaude() }, check: { await self.protection.preflight() }, launch: {
                try await launchProtectedDesktop(files: self.protection.files)
                self.protection.refreshStatus()
            })
            reloadList()
            if cliRoutingEnabled {
                // New `claude` processes follow the desktop through the route file; no credential moves.
                setCLIFollowPending(nil)
                resumeCLIRouteAfterSwitch()
                cliConnection.contextDidChange()
                await refreshCLI(verify: false)
                guard current == target else { return }
                if cliShimInstalled {
                    if followPrompt != nil {
                        // One persistent, actionable row. Do not stack a second notification.
                        banner = nil
                    } else if cliStatus == .otherAuthentication || cliStatus == .unsupportedStorage {
                        banner = "桌面已切换，终端由其他配置管理。"
                    } else if verifiedRoute == nil || cliRouteError != nil {
                        banner = "桌面已切换，终端跟随待确认。"
                    } else if announce { banner = "桌面和终端已对齐。" }
                } else if announce { banner = "桌面已切换。" }
                return
            }
            let follow = await followDefaultCLI(to: target, terminalsBefore: terminalsBefore)
            await refreshCLI(verify: false)
            if let follow { presentCLIRestoration(follow.restoration, target: target, identity: active?.snapshot?.identity) }
            if let message = follow?.notice ?? (announce ? "桌面已切换。" : nil) { banner = message }
        } catch {
            reloadList(); if cliRoutingEnabled { resumeCLIRouteAfterSwitch(); _ = updateCLIRoute() }; await refreshCLI(verify: false)
            let outcome = (error as? DesktopOnlyFailure)?.directoryChanged
            let phase: String
            switch outcome {
            case true?: phase = "桌面目录已切换，打开或保护未全部完成，请核对 Claude 状态。"
            case false?: phase = "桌面目录未移动。"
            case nil: phase = "桌面移动未完成，请核对还原结果。"
            }
            banner = "\(phase) \(error.localizedDescription) CLI 登录保持原样。"
        }
    }

    struct DefaultCLIFollow {
        let restoration: CLIRestoration
        let notice: String?
    }

    /// Read-only list of user CLI processes; this app's own status/renewal helpers are excluded.
    func runningCLITerminals() -> [Int32] {
        guard !isDemo, let output = try? LocalCommand.run("/bin/ps", ["-U", NSUserName(), "-o", "pid=,comm="]), output.0 == 0 else { return [] }
        let versions = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/claude/versions")
        return CLIDefaultMirror.terminalProcesses(psOutput: output.1, own: BoundedCLICommand.ownProcessIDs(), nativeVersions: versions)
    }

    static let cliFollowPendingKey = "CLIFollowPendingProfile"

    func setCLIFollowPending(_ profile: String?) {
        cliFollowPending = profile
        guard !isDemo else { return }
        if let profile, !profile.isEmpty {
            UserDefaults.standard.set(profile, forKey: Self.cliFollowPendingKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.cliFollowPendingKey)
        }
    }

    /// Reads only the non-secret `lastKnownAccountUuid` field from a Desktop profile directory (lowercased).
    static func desktopAccountUUID(in directory: URL) -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let object = try? CLIJSON.object(data),
              let raw = object["lastKnownAccountUuid"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Pure local pre-check for Desktop account continuity.
    /// Fails closed whenever the token disappears, `lastKnownAccountUuid` changes to another account,
    /// or the token differs from `initialDigest` without a matching on-disk `lastKnownAccountUuid`.
    /// When a live token rotates during async CLI renewal, `makeDesktopAccountGuard` additionally
    /// re-verifies the new unexpired token online (account + organization) before accepting it.
    static func isSameDesktopAccount(targetAccountID: String, initialDigest: String?,
                                     currentLocalAccount: String?, currentTokenDigest: String?) -> Bool {
        guard let currentTokenDigest else { return false }
        let normalizedTarget = targetAccountID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedLocal = currentLocalAccount?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let normalizedLocal, !normalizedLocal.isEmpty, normalizedLocal != normalizedTarget { return false }
        if let initialDigest, currentTokenDigest == initialDigest { return true }
        return normalizedLocal == normalizedTarget
    }

    /// Only pin `accessDigest` without an online `/profile` re-check when it already matches the
    /// verified `cachedDigest` OR when the on-disk token is genuinely expired (parked-profile
    /// fallback). If a new unexpired token appeared since `profileDescriptor`, return `cachedDigest`
    /// so `stillSameDesktop()` immediately verifies the rotated token online (account + org).
    func initialPinnedDesktopDigest(for target: String, accessDigest: String, cachedDigest: String?) async throws -> String? {
        if let cachedDigest, accessDigest == cachedDigest { return accessDigest }
        if try await token(for: profileDir(target), allowExpired: false, allowInteraction: false) == nil {
            return accessDigest
        }
        return cachedDigest
    }

    /// Builds a Desktop continuity guard that fast-paths on the verified token digest, and if a
    /// freshly launched Claude Desktop rotates its short-lived OAuth access token concurrently,
    /// re-verifies the new unexpired token online (both accountID and organizationID) before allowing
    /// default CLI mutation to proceed.
    func makeDesktopAccountGuard(target: String, identity: CLIIdentity,
                                 pinnedDigest initialDigest: String?) -> () async throws -> Bool {
        var pinnedDigest = initialDigest
        return { [weak self] () async throws -> Bool in
            guard let self, let targetAccountID = identity.accountID else { return false }
            guard try confirmedCurrentProfile() == target, self.current == target,
                  self.active?.snapshot?.identity.samePrincipal(as: identity) == true,
                  DesktopModeInspector.read(support: support) == .subscription,
                  self.cliConfiguration().allowsSubscriptionMutation else { return false }
            let directory = profileDir(target)
            let nowLocalAccount = Self.desktopAccountUUID(in: directory)
            if let nowLocalAccount, nowLocalAccount != targetAccountID.lowercased() { return false }
            guard let nowToken = try await token(for: directory, allowExpired: true, allowInteraction: false) else {
                return false
            }
            let nowDigest = desktopTokenDigest(nowToken)
            if let pinned = pinnedDigest, nowDigest == pinned {
                // Fast path: exact same verified token digest and no conflicting account UUID.
            } else {
                // Token rotated during async renewal: require matching lastKnownAccountUuid AND
                // online /profile verification of the new unexpired token (account + org).
                guard nowLocalAccount == targetAccountID.lowercased() else { return false }
                guard let freshToken = try await token(for: directory, allowExpired: false, allowInteraction: false),
                      desktopTokenDigest(freshToken) == nowDigest else { return false }
                let verified = try await self.checkedCLIIdentity(freshToken)
                guard verified.isComplete, verified.samePrincipal(as: identity) else { return false }
                pinnedDigest = nowDigest
            }
            // Re-check after the asynchronous read/verification: configuration may have changed while waiting.
            return try confirmedCurrentProfile() == target && self.current == target
                && DesktopModeInspector.read(support: support) == .subscription
                && self.cliConfiguration().allowsSubscriptionMutation
        }
    }

    /// Writes a secret-free diagnostic line for default CLI follow attempts (capped to recent 200 lines, 0600).
    private func recordCLIFollowDiagnostic(target: String, phase: String, status: String, detail: String? = nil) {
        guard !isDemo else { return }
        let dir = protection.files.directory.appendingPathComponent("Diagnostics", isDirectory: true)
        let file = dir.appendingPathComponent("cli-follow.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let cleanDetail = detail.map {
            $0.replacingOccurrences(of: "\r", with: " ")
              .replacingOccurrences(of: "\n", with: " ")
              .prefix(200)
        }
        let line = cleanDetail.map { "\(stamp) target=\(target) phase=\(phase) status=\(status) detail=\($0)" }
            ?? "\(stamp) target=\(target) phase=\(phase) status=\(status)"
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            var lines = (try? String(contentsOf: file, encoding: .utf8))?
                .split(separator: "\n", omittingEmptySubsequences: true).map(String.init) ?? []
            lines.append(line)
            if lines.count > 200 { lines = Array(lines.suffix(200)) }
            let payload = Data((lines.joined(separator: "\n") + "\n").utf8)
            try CLIPrivateFile.write(payload, to: file)
        } catch {}
    }

    private func followDefaultCLI(to target: String, terminalsBefore: [Int32]) async -> DefaultCLIFollow? {
        guard !defaultCLISyncNeedsReview else {
            recordCLIFollowDiagnostic(target: target, phase: "gate", status: "blocked", detail: "needsReview")
            return DefaultCLIFollow(restoration: .needsLogin, notice: "默认终端上次写入的还原结果待确认。")
        }
        guard cliConfiguration().allowsSubscriptionMutation else {
            setCLIFollowPending(nil)
            recordCLIFollowDiagnostic(target: target, phase: "gate", status: "skipped", detail: "otherAuthConfig")
            return DefaultCLIFollow(restoration: .needsLogin, notice: "桌面已切换；默认 CLI 使用其他认证配置，登录保持原样。")
        }
        busy = "正在同步默认终端登录…"
        let home = FileManager.default.homeDirectoryForCurrentUser
        let io = NativeCLIStorage(allowInteraction: true)
        let repository = CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"), home: home)
        var phase = "desktopIdentity"
        do {
            // Confirm the desktop's own on-disk login, not just a cached label.
            // `profileDescriptor` verifies the token online (or accepts an expired parked token ONLY
            // when fresh on-disk lastKnownAccountUuid strictly matches the verified cached identity).
            let confirmed = try await profileDescriptor(target, allowInteraction: true)
            guard let identity = confirmed.identity, identity.isComplete, let targetAccountID = identity.accountID,
                  let access = try await token(for: profileDir(target), allowExpired: true, allowInteraction: false) else {
                throw SafetyError("目标桌面的登录尚未确认或已变化，终端登录保持原样。")
            }
            let accessDigest = desktopTokenDigest(access)
            let cachedDigest = active?.snapshot?.identityTokenDigest
            let initialLocalAccount = Self.desktopAccountUUID(in: profileDir(target))
            guard Self.isSameDesktopAccount(targetAccountID: targetAccountID, initialDigest: cachedDigest,
                                            currentLocalAccount: initialLocalAccount,
                                            currentTokenDigest: accessDigest) else {
                throw SafetyError("目标桌面的登录尚未确认或已变化，终端登录保持原样。")
            }
            guard try confirmedCurrentProfile() == target, current == target,
                  active?.snapshot?.identity.samePrincipal(as: identity) == true,
                  DesktopModeInspector.read(support: support) == .subscription else {
                throw SafetyError("目标桌面的实际账号与档案记录不一致，终端登录保持原样。")
            }
            let initialPinned = try await initialPinnedDesktopDigest(for: target, accessDigest: accessDigest, cachedDigest: cachedDigest)
            let stillSameDesktop = makeDesktopAccountGuard(target: target, identity: identity, pinnedDigest: initialPinned)
            let targetProfile = CLIProfileIdentity(name: target, identity: identity)
            // Snapshot profiles and verify desktop/configuration gate right before AND after async CLI renewals
            // so renewals never run outside subscription-mutation mode or against a stale profile snapshot.
            guard try await stillSameDesktop() else {
                throw SafetyError("目标桌面的登录或配置已变化，终端登录保持原样。")
            }
            let profiles = self.profiles.map { CLIProfileIdentity(name: $0.name, identity: $0.snapshot?.identity) }
            // 1) Renew an overnight-expired outgoing (or same-account) default CLI login into its backup
            //    first so CLITransaction can safely preserve the rotated token instead of blocking.
            phase = "outgoingRecovery"
            try await prepareOutgoingCLIRecovery(profiles: profiles, target: targetProfile, io: io)
            guard try await stillSameDesktop() else {
                throw SafetyError("目标桌面的登录或配置已变化，终端登录保持原样。")
            }
            // 2) Renew an expired saved target CLI backup (or matching isolated directory login) via
            //    the official CLI before swapping default login, so switching back to a profile after
            //    >8h seamlessly follows without manual /login.
            //    `requireUsableLogin: true` is required because `CLIDefaultMirror.follow` requires a fresh
            //    usable access token rather than accepting a merely trusted expired backup.
            phase = "targetRecovery"
            let targetSource = try targetIsolatedStore(for: target, identity: identity, allowInteraction: true)
            try await prepareTargetCLIRecovery(target: targetProfile, io: io, source: targetSource, requireUsableLogin: true)
            guard try await stillSameDesktop() else {
                throw SafetyError("目标桌面的登录或配置已变化，终端登录保持原样。")
            }
            phase = "mirrorFollow"
            busy = "正在同步默认终端登录…"
            let outcome = try await CLIDefaultMirror.follow(transaction: CLITransaction(io: io),
                target: targetProfile, profiles: profiles, home: home, repository: repository,
                storeFor: { Self.isolatedStore($0, allowInteraction: true) },
                journalURL: protection.files.directory.appendingPathComponent("cli-transcript-links.json"),
                remote: { try await self.checkedCLIIdentity($0) },
                contextIsCurrent: { try await stillSameDesktop() },
                terminalsBefore: { terminalsBefore }, terminalsNow: { [weak self] in self?.runningCLITerminals() ?? [] })
            cliConnection.defaultLoginDidChange()
            resetCurrentCLIRecoveryObservation()
            usageRefreshPolicy.credentialsChanged(profile: target); usageCatchUpPending = true
            if outcome.restoration == .verifiedLogin {
                cliRecoveryExhaustedProfiles.remove(target)
                cliRecoverableForCurrent = false
                setCLIFollowPending(nil)
            } else {
                setCLIFollowPending(nil)
            }
            recordCLIFollowDiagnostic(target: target, phase: "done", status: String(describing: outcome.restoration))
            let notice = followNotice(target: target, restoration: outcome.restoration, previousTerminals: outcome.previousTerminals)
            return DefaultCLIFollow(restoration: outcome.restoration, notice: notice)
        } catch {
            cliConnection.defaultLoginDidChange()
            let message = error.localizedDescription
            recordCLIFollowDiagnostic(target: target, phase: phase, status: "error", detail: message)
            // A transaction whose rollback could not be confirmed must not offer an automatic retry.
            if message.contains("还原未确认") || message.contains("回滚未确认") || message.contains("停止切换") {
                setCLIFollowPending(nil)
                defaultCLISyncNeedsReview = true
                return DefaultCLIFollow(restoration: .needsLogin, notice: "默认终端登录同步未完成。\(message)")
            }
            let loginExpired = (error as? CLIPreparationFailure)?.loginRequired == true
                || error is CLIRecoveryLoginRequired
                || message.contains("已无法自动恢复") || message.contains("没有可用的刷新凭据") || message.contains("已失效")
            if loginExpired && phase == "targetRecovery" {
                cliRecoveryExhaustedProfiles.insert(target)
                cliRecoverableForCurrent = false
                setCLIFollowPending(nil)
                return DefaultCLIFollow(restoration: .needsLogin, notice: "已保存的终端登录已失效，请点击右上角终端图标重新登录。")
            }
            if loginExpired && phase == "outgoingRecovery" {
                setCLIFollowPending(target)
                return DefaultCLIFollow(restoration: .needsLogin, notice: "切出账号的默认终端登录已失效，未覆盖当前登录；请先确认原账号登录。")
            }
            setCLIFollowPending(target)
            let remaining = Set(terminalsBefore).intersection(runningCLITerminals()).count
            let oldTerminals = followNotice(target: target, restoration: .storedLogin, previousTerminals: remaining)
            return DefaultCLIFollow(restoration: .needsLogin,
                                    notice: ["默认终端登录同步未完成。\(message)", oldTerminals].compactMap { $0 }.joined(separator: " "))
        }
    }

    var canSyncDefaultCLI: Bool {
        // Directory routing has nothing to sync: each account keeps its own single login.
        guard !cliRoutingEnabled else { return false }
        return protection.desktopScope == .subscription && !defaultCLISyncNeedsReview &&
            (cliStatus == .different || cliFollowPending == current || (cliStatus == .needsLogin && cliRecoverableForCurrent))
    }

    /// Correct a known mismatch or retry the sync for the current desktop.
    func syncDefaultCLI() async {
        guard canSyncDefaultCLI, !updating, busy == nil, !refreshing, !statusRefreshInProgress,
              !currentCLIRecoveryRunning else { return }
        let target = current
        if isDemo {
            let gate = await protection.preflight(target: .cli)
            guard gate.allowed else { banner = gate.message; return }
            cliFollowPending = nil
            cliProfile = target
            cliEmail = active?.snapshot?.email
            cliStatus = .matched
            return
        }
        defer { busy = nil }
        let before = runningCLITerminals()
        let result = await followDefaultCLI(to: target, terminalsBefore: before)
        await refreshCLI(verify: false)
        if let result { presentCLIRestoration(result.restoration, target: target, identity: active?.snapshot?.identity) }
        banner = result?.notice
    }

    /// The account's own directory uses the official CLI's directory-scoped Keychain item with a
    /// private-file fallback, exactly like the recovery adapter. A denied read is never "empty".
    static func isolatedStore(_ directory: URL, allowInteraction: Bool) -> CLIDefaultMirror.DirectoryStore {
        let service = OfficialCLIRecovery.service(for: directory)
        let account = NSUserName()
        return CLIDefaultMirror.DirectoryStore(directory: directory,
            readScoped: { try KeychainReadAccess.read(service: service, account: account, allowInteraction: allowInteraction) },
            writeScoped: { data in
                if let data { try writeKeychain(service: service, account: account, json: CLIJSON.object(data)) }
                else {
                    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: service, kSecAttrAccount as String: account]
                    let status = SecItemDelete(query as CFDictionary)
                    guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw SafetyError("独立目录登录还原失败（状态 \(status)）。") }
                }
            },
            writeScopedIfUnchanged: { data, expected, absent in
                if let data { try writeKeychain(service: service, account: account, json: CLIJSON.object(data), ifUnchangedSince: expected, expectAbsent: absent) }
                else {
                    guard try KeychainReadAccess.read(service: service, account: account, allowInteraction: false) == expected else {
                        throw SafetyError("独立目录登录已变化，未删除。")
                    }
                    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
                    let status = SecItemDelete(query as CFDictionary)
                    guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw SafetyError("独立目录登录还原失败（状态 \(status)）。") }
                }
            })
    }

    func followNotice(target: String, restoration: CLIRestoration, previousTerminals: Int) -> String? {
        var notes: [String] = []
        if restoration == .needsLogin {
            notes.append(appText("switch.followNeedsLogin", language: appLanguage, arguments: ["target": target]))
        }
        if previousTerminals > 0 {
            notes.append(appText("switch.followOldTerminals", language: appLanguage,
                                 arguments: ["count": String(previousTerminals), "target": target]))
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
