import Foundation

/// A native renewal keeps its durable recovery copy until the verified backup has
/// been written and read back. Cleanup is never run on a failure path.
@MainActor public struct CLIRecoveredLogin {
    public let login: CLIOwnedLogin
    public let finish: () throws -> Void
    public init(login: CLIOwnedLogin, finish: @escaping () throws -> Void = {}) {
        self.login = login; self.finish = finish
    }
}

public struct CLIRecoveryPersistenceFailure: Error, LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "新 CLI 登录尚未可靠保存，恢复资料已保留；尚未切换。" }
}

@MainActor public enum CLIBackupRecovery {
    public enum Outcome: Equatable { case notNeeded, recovered, recoveredCleanupPending }

    public static func canAttemptRestore(_ data: Data?, expected: CLIIdentity, now: Date = Date()) throws -> Bool {
        guard let data else { return false }
        let login = try CLIBackup(data: data).login
        guard try login.identity?.samePrincipal(as: expected) == true else {
            throw SafetyError("保存的终端备份属于其他账号或组织，请直接登录当前账号。")
        }
        guard login.usableAccessToken(now: now) != nil || login.hasRefreshToken else {
            throw SafetyError("保存的终端备份没有可用凭据，请直接登录当前账号。")
        }
        return true
    }

    /// Called by explicit switch/sync, after the network gate and before Desktop quits.
    /// Does not write the default CLI, its marker, or any Desktop directory.
    public static func prepare(target: CLIProfileIdentity, io: CLICredentialIO,
                               source: CLIDefaultMirror.DirectoryStore? = nil,
                               now: () -> Date = Date.init,
                               requireUsableLogin: Bool = false,
                               renew: (CLIOwnedLogin, CLIIdentity) async throws -> CLIRecoveredLogin,
                               remote: (String) async throws -> CLIIdentity) async throws -> Outcome {
        let original = try CLIOwnedLogin(credentials: io.readCredentials(), identityDocument: io.readIdentityDocument())
        guard let expected = target.identity, expected.isComplete else { return .notNeeded }
        let sameAccountDefault = original.hasSecrets && (try? original.identity?.samePrincipal(as: expected)) == true
        if sameAccountDefault {
            // A newer verified backup of the same account (renewed in its own directory) wins over
            // an older or expired default; the transaction verifies it online this round.
            if let raw = try io.readBackup(target.name), let backup = try? CLIBackup(data: raw),
               backup.login.hasSecrets, (try? backup.login.identity?.samePrincipal(as: expected)) == true,
               !CLIBackupFreshness.mayReplace(original, verifiedBackup: backup) {
                if backup.login.usableAccessToken(now: now()) != nil { return .notNeeded }
            } else {
                if requireUsableLogin, original.usableAccessToken(now: now()) == nil {
                    throw SafetyError("当前默认 CLI 仍保留该账号的凭据。请在官方 CLI 中更新登录，再核对状态。")
                }
                return .notNeeded
            }
        }
        let raw = try io.readBackup(target.name)
        var usableBackup: CLIBackup?
        if let raw {
            let backup = try CLIBackup(data: raw)
            if backup.login.hasSecrets {
                guard let identity = try backup.login.identity, identity.samePrincipal(as: expected) else {
                    throw SafetyError("目标 CLI 备份与桌面账号或组织不一致，未修改账号。")
                }
                usableBackup = backup
            }
        }
        let sourceOwned = try source.flatMap { try CLIDefaultMirror.ownedLogin(in: $0, expected: expected) }
        let seed: CLIOwnedLogin
        let seedFromSource: Bool
        if let usableBackup {
            if usableBackup.login.usableAccessToken(now: now()) != nil { return .notNeeded }
            if let sourceOwned, sourceOwned.usableAccessToken(now: now()) != nil,
               CLIBackupFreshness.mayReplace(sourceOwned, verifiedBackup: usableBackup) {
                return .notNeeded
            }
            if let sourceOwned, sourceOwned.hasRefreshToken,
               (!usableBackup.login.hasRefreshToken || CLIBackupFreshness.mayReplace(sourceOwned, verifiedBackup: usableBackup)) {
                seed = sourceOwned
                seedFromSource = true
            } else if usableBackup.login.hasRefreshToken {
                // Preserve the established stored-login path. Native CLI can renew a
                // previously verified login when it is next used; do not force rotation.
                if !requireUsableLogin, try usableBackup.trustedIdentity()?.samePrincipal(as: expected) == true { return .notNeeded }
                seed = usableBackup.login
                seedFromSource = false
            } else {
                throw SafetyError("目标 CLI 登录已无法自动恢复，请在官方 CLI 重新登录该账号。")
            }
        } else {
            guard let sourceOwned else { return .notNeeded }
            if sourceOwned.usableAccessToken(now: now()) != nil { return .notNeeded }
            guard sourceOwned.hasRefreshToken else {
                throw SafetyError("目标 CLI 登录已无法自动恢复，请在官方 CLI 重新登录该账号。")
            }
            seed = sourceOwned
            seedFromSource = true
        }
        let recovered = try await renew(seed, expected)
        guard let actualLocal = try recovered.login.identity, actualLocal.samePrincipal(as: expected),
              let access = recovered.login.usableAccessToken(now: now()) else {
            throw SafetyError("官方 CLI 未提供可核验的目标登录，恢复资料已保留；尚未切换。")
        }
        let actual: CLIIdentity
        do { actual = try await remote(access) }
        catch { throw SafetyError("目标 CLI 在线核验未完成，恢复资料已保留；请稍后重试。") }
        guard actual.isComplete, actual.samePrincipal(as: expected) else {
            throw SafetyError("恢复的 CLI 登录与目标账号不一致，未覆盖原备份。")
        }
        // A real CLI or another switcher may have written while renewal was running.
        guard try CLIOwnedLogin(credentials: io.readCredentials(), identityDocument: io.readIdentityDocument()) == original,
              try io.readBackup(target.name).map({ try CLIJSON.encode(CLIJSON.object($0)) })
                == raw.map({ try CLIJSON.encode(CLIJSON.object($0)) }) else {
            throw SafetyError("登录或备份在恢复期间变化，恢复资料已保留；请重新检查。")
        }
        if seedFromSource, let source, try CLIDefaultMirror.ownedLogin(in: source, expected: expected) != sourceOwned {
            throw SafetyError("独立目录登录在恢复期间变化，恢复资料已保留；请重新检查。")
        }
        let verified = try CLIBackup.verifiedData(login: recovered.login, identity: actual, now: now())
        if let usableBackup, !CLIBackupFreshness.mayReplace(recovered.login, verifiedBackup: usableBackup) {
            throw SafetyError("恢复的登录不比现有已核验备份更新，保留原备份与恢复资料。")
        }
        do {
            try io.writeBackup(target.name, data: verified, ifUnchangedSince: raw)
            guard try io.readBackup(target.name).map({ try CLIJSON.encode(CLIJSON.object($0)) }) == verified else {
                throw SafetyError("readback")
            }
        } catch {
            throw CLIRecoveryPersistenceFailure()
        }
        do { try recovered.finish(); return .recovered }
        catch { return .recoveredCleanupPending }
    }

    /// Renew an expired outgoing (or same-account) default CLI login into its own profile backup
    /// before `CLIDefaultMirror.follow` runs, so overnight-expired rotated tokens never block switching.
    /// Does not modify the live default CLI store, its marker, or any Desktop directory.
    public static func prepareOutgoing(profiles: [CLIProfileIdentity], target: CLIProfileIdentity,
                                       io: CLICredentialIO, now: () -> Date = Date.init,
                                       renew: (CLIOwnedLogin, CLIIdentity) async throws -> CLIRecoveredLogin,
                                       remote: (String) async throws -> CLIIdentity) async throws -> Outcome {
        let original = try CLIOwnedLogin(credentials: io.readCredentials(), identityDocument: io.readIdentityDocument())
        guard original.hasSecrets else { return .notNeeded }
        guard original.usableAccessToken(now: now()) == nil else { return .notNeeded }
        guard let metadata = try original.identity, metadata.isComplete else { return .notNeeded }
        let candidates = profiles.filter { $0.identity?.samePrincipal(as: metadata) == true }
        guard candidates.count == 1, let owner = candidates.first,
              let expected = owner.identity, expected.isComplete else { return .notNeeded }
        let priorRaw = try io.readBackup(owner.name)
        var priorBackup: CLIBackup?
        if let priorRaw {
            let backup = try CLIBackup(data: priorRaw)
            if backup.login.hasSecrets {
                guard try backup.login.identity?.samePrincipal(as: expected) == true else {
                    throw SafetyError("该档案已有其他账号或组织的 CLI 备份，未覆盖。")
                }
                priorBackup = backup
                // Match CLITransaction.prepare / CLIBackupRecovery.prepare: if a trusted backup already
                // exists that is at least as fresh as `original`, keep it without rotating `original`.
                // (For a different outgoing profile CLITransaction preserves it; for same-account target
                // switches CLIBackupRecovery.prepare renews the newer backup itself if expired.)
                if try backup.trustedIdentity()?.samePrincipal(as: expected) == true,
                   !CLIBackupFreshness.mayReplace(original, verifiedBackup: backup) {
                    return .notNeeded
                }
            }
        }
        guard original.hasRefreshToken else { return .notNeeded }
        let recovered = try await renew(original, expected)
        guard let actualLocal = try recovered.login.identity, actualLocal.samePrincipal(as: expected),
              let access = recovered.login.usableAccessToken(now: now()) else {
            throw SafetyError("官方 CLI 未提供可核验的切出账号登录，恢复资料已保留；尚未切换。")
        }
        let actual: CLIIdentity
        do { actual = try await remote(access) }
        catch { throw SafetyError("切出账号 CLI 在线核验未完成，恢复资料已保留；请稍后重试。") }
        guard actual.isComplete, actual.samePrincipal(as: expected) else {
            throw SafetyError("恢复的切出 CLI 登录与原账号不一致，未覆盖原备份。")
        }
        // Reject if either the live default CLI or the owner's backup changed during async renewal.
        guard try CLIOwnedLogin(credentials: io.readCredentials(), identityDocument: io.readIdentityDocument()) == original,
              try io.readBackup(owner.name).map({ try CLIJSON.encode(CLIJSON.object($0)) })
                == priorRaw.map({ try CLIJSON.encode(CLIJSON.object($0)) }) else {
            throw SafetyError("登录或备份在恢复期间变化，恢复资料已保留；请重新检查。")
        }
        let verified = try CLIBackup.verifiedData(login: recovered.login, identity: actual, now: now())
        if let priorBackup, !CLIBackupFreshness.mayReplace(recovered.login, verifiedBackup: priorBackup) {
            throw SafetyError("恢复的登录不比现有已核验备份更新，保留原备份与恢复资料。")
        }
        do {
            try io.writeBackup(owner.name, data: verified, ifUnchangedSince: priorRaw)
            guard try io.readBackup(owner.name).map({ try CLIJSON.encode(CLIJSON.object($0)) }) == verified else {
                throw SafetyError("readback")
            }
        } catch {
            throw CLIRecoveryPersistenceFailure()
        }
        do { try recovered.finish(); return .recovered }
        catch { return .recoveredCleanupPending }
    }
}
