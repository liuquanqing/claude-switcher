import Foundation
import Combine
import SwitcherCore

struct CLIConnectionContext: Equatable {
    let profile: String
    let identity: CLIIdentity
}

enum CLITerminalIntent: Equatable { case open, signIn }

@MainActor struct CLIConnectionAccess {
    let status: (CLIBinding) async throws -> CLIBindingStatus
    let launch: (CLIBinding, CLITerminalIntent) async throws -> Void
}

@MainActor struct CLIConnectionOperations {
    let context: () -> CLIConnectionContext?
    let load: (CLIIdentity) throws -> CLIBinding?
    let save: (CLIBinding) throws -> Void
    let make: (CLIBindingChoice, CLIIdentity) throws -> CLIBinding
    let access: () async throws -> CLIConnectionAccess
    var usesDefaultLogin: (CLIIdentity) -> Bool = { _ in false }
    var backupDefaultLogin: (CLIConnectionContext) async throws -> Void = { _ in }
    var focusAuthorizationTerminal: () -> Bool = { false }
    var didVerifyLogin: (CLIConnectionContext, CLIBinding) -> Void = { _, _ in }
    var didObserveDefaultStatus: (CLIConnectionContext, CLIBindingStatus) -> Void = { _, _ in }
    var localRecord: (CLIIdentity, CLIBinding?) -> CLILocalRecord = { _, _ in .unconfirmed }
    var hasRecoverableBackup: (CLIConnectionContext) throws -> Bool = { _ in false }
    var restoreLegacyBackup: (CLIConnectionContext) async throws -> Void = { _ in
        throw SafetyError("旧 CLI 备份无法恢复。")
    }
    var lastLoginDiagnostic: () -> CLILoginDiagnostics.FailureReason? = { nil }
    var clearSignInAttempt: () -> Void = { }
    /// Forgets the attempt but leaves its files to the sign-in that is already running.
    var releaseSignInAttempt: () -> Void = { }
    /// Whether the launcher got as far as running the official sign-in.
    var signInStarted: () -> Bool = { true }
    var mismatchDetail: (CLIBinding, CLIConnectionContext) -> String? = { _, _ in nil }
}

@MainActor final class CLIConnectionController: ObservableObject {
    enum Phase { case unlinked, checking, choosing, opening, waitingForLogin, matched, mismatched, unconfirmed, failed }
    @Published private(set) var phase: Phase = .unlinked {
        // A finished login settles the automatic sign-in; nothing later may count it again.
        didSet {
            if phase == .matched { signInIsAutomatic = false }
            if phase != .failed { failedAutomatically = false }
        }
    }
    @Published private(set) var choice: CLIBindingChoice?
    @Published private(set) var detail: String?
    @Published private(set) var routeDecision: SafetyDecision?
    @Published private(set) var failureTitle: String?
    @Published private(set) var defaultMatches = false
    @Published private(set) var defaultLoginAvailable = false
    @Published private(set) var expectedProfile = ""
    @Published private(set) var checkedAt: Date?
    @Published private(set) var localRecord: CLILocalRecord = .unconfirmed
    @Published private(set) var legacyBackupAvailable = false
    @Published private(set) var lastFailureReason: CLILoginDiagnostics.FailureReason?
    /// A restore whose rollback could not be confirmed stays unavailable until a fresh login check.
    private var restoreBlockedFor: Set<String> = []
    /// The directory behind the current `.mismatched` result.
    private var mismatchedDirectory: URL?
    /// Whether the app, not a click, opened the authorization now pending. Belongs to that one sign-in.
    @Published private(set) var signInIsAutomatic = false
    /// The failure on screen comes from an automatic sign-in that never opened, not from a click.
    private var failedAutomatically = false
    /// Whether the pending sign-in was explicitly asked to replace another account's login.
    private var signInReplaces = false
    var isBusy: Bool { phase == .checking || phase == .opening }
    var startedAutomaticSignIn: String? {
        // A failed check does not undo a page that did open; only a finished login settles it.
        guard signInIsAutomatic, !isBusy, operations.signInStarted() else { return nil }
        return context?.identity.accountID
    }
    private let operations: CLIConnectionOperations
    private var binding: CLIBinding?
    /// The exact directory awaiting sign-in. A previous verified binding may still be in use.
    private var pendingLoginBinding: CLIBinding?
    var currentBinding: CLIBinding? { binding }
    var authorizationChoice: CLIBindingChoice? {
        guard phase == .waitingForLogin else { return nil }
        return (pendingLoginBinding ?? binding)?.choice
    }
    var preferredChoice: CLIBindingChoice? {
        if let context, operations.usesDefaultLogin(context.identity) { return .defaultLogin }
        if let binding { return binding.choice }
        switch localRecord {
        case .sameAccount(let choice): return choice
        case .differentAccount: return .isolated
        case .notPrepared, .unconfirmed: return nil
        }
    }
    func bindingForCachedUsage() -> CLIBinding? {
        guard let context else { return nil }
        if operations.usesDefaultLogin(context.identity) { return try? operations.make(.defaultLogin, context.identity) }
        if let binding { return binding }
        guard case .sameAccount(let choice) = localRecord else { return nil }
        return try? operations.make(choice, context.identity)
    }
    private var context: CLIConnectionContext?
    private var generation = 0
    private var lastObservedPreferredChoice: CLIBindingChoice?
    init(operations: CLIConnectionOperations) { self.operations = operations }

    func contextDidChange() {
        let observed = operations.context()
        guard observed != context else { return }
        // Leaving an automatic page is allowed at any time. One already running keeps its files and cleans
        // up after itself; a launcher that has not run yet loses them and stops before any sign-in.
        if signInIsAutomatic && operations.signInStarted() { operations.releaseSignInAttempt() }
        else { operations.clearSignInAttempt() }
        pendingLoginBinding = nil; signInIsAutomatic = false
        generation += 1; context = observed
        legacyBackupAvailable = false
        expectedProfile = observed?.profile ?? ""; clearFeedback(); defaultMatches = false; defaultLoginAvailable = false
        checkedAt = nil; localRecord = .unconfirmed
        do { binding = try observed.flatMap { try operations.load($0.identity) } }
        catch { binding = nil; choice = nil; phase = .failed; detail = error.localizedDescription; lastObservedPreferredChoice = nil; return }
        choice = binding?.choice
        if let observed { localRecord = operations.localRecord(observed.identity, binding) }
        phase = binding == nil ? .unlinked : .unconfirmed
        lastObservedPreferredChoice = preferredChoice
    }
    func adoptVerifiedBinding(_ candidate: CLIBinding) {
        guard !isBusy, phase != .waitingForLogin, let context,
              candidate.identity.samePrincipal(as: context.identity), operations.context() == context else { return }
        generation += 1
        pendingLoginBinding = nil
        binding = candidate
        choice = candidate.choice
        localRecord = .sameAccount(candidate.choice)
        checkedAt = Date()
        phase = .matched
        clearFeedback()
    }

    func refreshLocalRecord() {
        guard let context else {
            localRecord = .unconfirmed
            lastObservedPreferredChoice = nil
            return
        }
        let observed = operations.localRecord(context.identity, binding)
        if observed != localRecord {
            localRecord = observed
            if phase == .matched {
                generation += 1; phase = .unconfirmed; checkedAt = nil
            }
            lastObservedPreferredChoice = preferredChoice
            return
        }
        let currentChoice = preferredChoice
        if currentChoice != lastObservedPreferredChoice {
            lastObservedPreferredChoice = currentChoice
            objectWillChange.send()
        }
    }
    private func stillCurrent(_ captured: CLIConnectionContext, generation: Int) -> Bool {
        guard generation == self.generation, operations.context() == captured else {
            contextDidChange(); return false
        }
        return true
    }
    private func clearFeedback() {
        detail = nil; routeDecision = nil; failureTitle = nil; lastFailureReason = nil
    }

    private func recordFailure(_ error: Error) {
        if let failure = error as? CLITerminalFailure {
            failureTitle = failure.title
            if case .route(let decision) = failure { routeDecision = decision }
        }
        phase = .failed
        detail = error.localizedDescription
    }

    func open(showLoginChoices: Bool = false) async {
        contextDidChange()
        guard !isBusy else { return }
        guard let context, context.identity.isComplete else {
            phase = .unconfirmed; detail = "桌面账号身份尚未确认，暂不能关联 CLI。"; return
        }
        let generation = self.generation
        let needsPicker = showLoginChoices || binding == nil
        phase = .checking; clearFeedback(); signInIsAutomatic = false
        pendingLoginBinding = nil
        legacyBackupAvailable = false
        defaultLoginAvailable = false
        defaultMatches = false
        do {
            let access = try await operations.access()
            guard stillCurrent(context, generation: generation) else { return }
            if !showLoginChoices, operations.usesDefaultLogin(context.identity) {
                let candidate = try operations.make(.defaultLogin, context.identity)
                let status = try await access.status(candidate)
                guard stillCurrent(context, generation: generation) else { return }
                if status == .matched {
                    try await complete(status, binding: candidate, access: access, context: context, generation: generation)
                    return
                }
                operations.didObserveDefaultStatus(context, status)
                guard stillCurrent(context, generation: generation) else { return }
                if status == .different {
                    defaultMatches = false
                    defaultLoginAvailable = false
                    localRecord = .differentAccount
                    detail = operations.mismatchDetail(candidate, context)
                    mismatchedDirectory = candidate.directory; phase = .mismatched
                    return
                }
                let defaultRecord = operations.localRecord(context.identity, candidate)
                defaultMatches = false
                defaultLoginAvailable = status == .notLoggedIn && defaultRecord != .differentAccount
                if !restoreBlockedFor.contains(context.profile) {
                    do { legacyBackupAvailable = try operations.hasRecoverableBackup(context) }
                    catch is CLIInteractionRequired { detail = "旧 CLI 备份暂无法检查。" }
                    catch { detail = error.localizedDescription }
                }
                if detail == nil {
                    if status == .notLoggedIn {
                        detail = legacyBackupAvailable
                            ? "默认终端尚未登录；可直接恢复已保存的终端登录，或选择终端目录。"
                            : "默认终端尚未登录，请选择要使用的终端目录。"
                    } else {
                        detail = "未能确认默认终端登录状态，请选择终端目录或重试。"
                    }
                }
                phase = .choosing
                return
            }
            if !needsPicker, let binding {
                try await inspectAndOpen(binding, access: access, context: context, generation: generation, offerRestoreIfSignedOut: true)
                return
            }

            let defaultBinding = try operations.make(.defaultLogin, context.identity)
            let defaultStatus = try await access.status(defaultBinding)
            guard stillCurrent(context, generation: generation) else { return }
            if defaultStatus == .notLoggedIn || defaultStatus == .different {
                operations.didObserveDefaultStatus(context, defaultStatus)
                guard stillCurrent(context, generation: generation) else { return }
            }
            let defaultRecord = operations.localRecord(context.identity, defaultBinding)
            defaultMatches = defaultStatus == .matched
            if defaultMatches { restoreBlockedFor.remove(context.profile) }
            defaultLoginAvailable = defaultMatches || (defaultStatus == .notLoggedIn && defaultRecord != .differentAccount)
            if showLoginChoices, !defaultMatches, !restoreBlockedFor.contains(context.profile) {
                do { legacyBackupAvailable = try operations.hasRecoverableBackup(context) }
                catch is CLIInteractionRequired { detail = "旧 CLI 备份暂无法检查。" }
                catch { detail = error.localizedDescription }
            }
            phase = .choosing
        } catch {
            guard stillCurrent(context, generation: generation) else { return }
            recordFailure(error)
            if needsPicker { phase = .choosing }
        }
    }

    private func inspectAndOpen(_ candidate: CLIBinding, access: CLIConnectionAccess,
                                context: CLIConnectionContext, generation: Int,
                                offerRestoreIfSignedOut: Bool, allowSignIn: Bool = true) async throws {
        let status = try await access.status(candidate)
        guard stillCurrent(context, generation: generation) else { return }
        if candidate.choice == .defaultLogin, status == .notLoggedIn || status == .different {
            operations.didObserveDefaultStatus(context, status)
            guard stillCurrent(context, generation: generation) else { return }
        }
        let differs = status == .different || (candidate.choice == .defaultLogin && status == .notLoggedIn
            && operations.localRecord(context.identity, candidate) == .differentAccount)
        if candidate.choice == .defaultLogin {
            defaultMatches = status == .matched
            if defaultMatches { restoreBlockedFor.remove(context.profile) }
            defaultLoginAvailable = !differs && (defaultMatches || status == .notLoggedIn)
            if offerRestoreIfSignedOut, !differs, status == .notLoggedIn, !restoreBlockedFor.contains(context.profile),
               (try? operations.hasRecoverableBackup(context)) == true {
                legacyBackupAvailable = true
                detail = "默认终端尚未登录；可直接恢复已保存的终端登录，或选择终端目录。"
                phase = .choosing
                return
            }
        }
        guard !differs, status == .matched || status == .notLoggedIn else {
            checkedAt = Date()
            mismatchedDirectory = candidate.directory
            phase = differs ? .mismatched : .unconfirmed
            if differs {
                localRecord = .differentAccount
                detail = operations.mismatchDetail(candidate, context)
            }
            return
        }
        if status == .notLoggedIn && !allowSignIn {
            // Never turn an Open click into a sign-in if the last status probe changed.
            checkedAt = Date()
            phase = .unconfirmed
            detail = "当前账号的终端未登录。"
            return
        }
        try await select(candidate, status: status, access: access, context: context, generation: generation)
    }

    private func select(_ candidate: CLIBinding, status: CLIBindingStatus, access: CLIConnectionAccess,
                        context: CLIConnectionContext, generation: Int) async throws {
        if status == .notLoggedIn && binding != candidate {
            // Only commit a new selection after an official identity match.
            pendingLoginBinding = candidate
        } else if binding != candidate {
            try operations.save(candidate)
            binding = candidate; choice = candidate.choice
            refreshLocalRecord()
        }
        try await complete(status, binding: candidate, access: access, context: context, generation: generation)
    }

    /// Invoked only by the explicit, account-scoped confirmation in the picker.
    func restoreLegacyBackup(for expected: CLIConnectionContext) async {
        contextDidChange()
        guard phase == .choosing, legacyBackupAvailable, context == expected else { return }
        let generation = self.generation
        phase = .checking; clearFeedback()
        do {
            try await operations.restoreLegacyBackup(expected)
            guard stillCurrent(expected, generation: generation) else { return }
            legacyBackupAvailable = false
            phase = .unconfirmed; checkedAt = nil
            refreshLocalRecord()
        } catch {
            guard stillCurrent(expected, generation: generation) else { return }
            detail = error.localizedDescription
            let message = error.localizedDescription
            if message.contains("还原未确认") || message.contains("回滚未确认") || message.contains("停止切换") {
                legacyBackupAvailable = false
                restoreBlockedFor.insert(expected.profile)
                phase = .unconfirmed
            } else {
                if message.contains("已失效") || message.contains("已无法自动恢复") || message.contains("未找到此账号可恢复") {
                    legacyBackupAvailable = false
                }
                phase = .choosing
            }
        }
    }
    func choose(_ selected: CLIBindingChoice, allowSignIn: Bool = true) async {
        contextDidChange()
        guard !isBusy else { return }
        guard let context, context.identity.isComplete else {
            phase = .unconfirmed; detail = "桌面账号身份尚未确认，暂不能关联 CLI。"; return
        }
        let generation = self.generation
        guard selected != .isolated || !operations.usesDefaultLogin(context.identity) else {
            detail = "当前账号已使用默认终端。"
            return
        }
        phase = .checking; clearFeedback(); signInIsAutomatic = false
        pendingLoginBinding = nil
        legacyBackupAvailable = false
        do {
            let chosen = try binding.flatMap { $0.choice == selected ? $0 : nil }
                ?? operations.make(selected, context.identity)
            let access = try await operations.access()
            guard stillCurrent(context, generation: generation) else { return }
            try await inspectAndOpen(chosen, access: access, context: context, generation: generation, offerRestoreIfSignedOut: false, allowSignIn: allowSignIn)
        } catch {
            guard stillCurrent(context, generation: generation) else { return }
            recordFailure(error)
        }
    }
    private func complete(_ status: CLIBindingStatus, binding: CLIBinding, access: CLIConnectionAccess,
                          context: CLIConnectionContext, generation: Int, replacing: Bool = false) async throws {
        signInReplaces = replacing // Permission belongs to this one sign-in; every other entry resets it.
        if status == .matched, binding.choice == .defaultLogin {
            restoreBlockedFor.remove(context.profile)
            await backupDefaultLogin(context, generation: generation)
            guard stillCurrent(context, generation: generation) else { return }
        }
        phase = .opening
        try await access.launch(binding, status == .matched ? .open : .signIn)
        guard stillCurrent(context, generation: generation) else { return }
        checkedAt = Date()
        phase = status == .matched ? .matched : .waitingForLogin
        if status == .matched {
            operations.clearSignInAttempt()
            localRecord = .sameAccount(binding.choice)
            operations.didVerifyLogin(context, binding)
        }
    }
    private func backupDefaultLogin(_ context: CLIConnectionContext, generation: Int) async {
        do { try await operations.backupDefaultLogin(context) }
        catch {
            guard stillCurrent(context, generation: generation) else { return }
            detail = "已登录，但备份尚未更新。"
        }
    }
    func confirmLogin() async {
        contextDidChange()
        guard !isBusy, let context, let targetBinding = pendingLoginBinding ?? binding else { return }
        let generation = self.generation
        let previousFailure = lastFailureReason
        phase = .checking; clearFeedback()
        do {
            let access = try await operations.access()
            guard stillCurrent(context, generation: generation) else { return }
            let status = try await access.status(targetBinding)
            guard stillCurrent(context, generation: generation) else { return }
            checkedAt = Date()
            switch status {
            case .matched:
                operations.clearSignInAttempt()
                if binding != targetBinding {
                    try operations.save(targetBinding)
                    binding = targetBinding; choice = targetBinding.choice
                }
                pendingLoginBinding = nil
                if targetBinding.choice == .defaultLogin { restoreBlockedFor.remove(context.profile) }
                if targetBinding.choice == .defaultLogin {
                    await backupDefaultLogin(context, generation: generation)
                    guard stillCurrent(context, generation: generation) else { return }
                }
                phase = .matched; localRecord = .sameAccount(targetBinding.choice)
                operations.didVerifyLogin(context, targetBinding)
            case .notLoggedIn:
                phase = .waitingForLogin
                lastFailureReason = operations.lastLoginDiagnostic() ?? previousFailure
                detail = lastFailureReason == nil
                    ? "终端还在等待授权。6 位验证码请填在最初请求邮件的网页，完成授权后再检查。"
                    : nil
            case .different:
                let failure = operations.lastLoginDiagnostic() ?? previousFailure
                // Read before its files go: a launcher that never ran has not used the automatic offer.
                if !operations.signInStarted() { signInIsAutomatic = false }
                operations.clearSignInAttempt()
                lastFailureReason = failure
                mismatchedDirectory = targetBinding.directory; phase = .mismatched
                localRecord = .differentAccount
                detail = operations.mismatchDetail(targetBinding, context)
            case .unconfirmed: phase = .unconfirmed
            }
        } catch {
            guard stillCurrent(context, generation: generation) else { return }
            recordFailure(error)
        }
    }
    func returnToAuthorizationTerminal() {
        contextDidChange()
        guard phase == .waitingForLogin, (binding != nil || pendingLoginBinding != nil) else { return }
        if !operations.focusAuthorizationTerminal() {
            detail = "未能切回授权终端。如果已关闭，请从终端选项重新开始。"
        }
    }

    /// Explicitly re-launches official sign-in inside the pinned account's own isolated directory
    /// after an accidental wrong-account authorization. Re-verifies authentication type via
    /// `access.status` (so API / other authentication is never bypassed), never saves or publishes
    /// a binding while the directory still reports a different account, and never touches `~/.claude`.
    func reSignInIsolated(for expected: CLIConnectionContext, replacing: Bool = true) async {
        await startIsolatedSignIn(for: expected, retry: nil, replacing: replacing)
    }

    func retryWaitingSignIn() async {
        contextDidChange()
        guard phase == .waitingForLogin, let context, let target = pendingLoginBinding ?? binding,
              target.identity.samePrincipal(as: context.identity) else { return }
        if target.choice == .isolated {
            await startIsolatedSignIn(for: context, retry: target, replacing: signInReplaces)
        } else {
            await choose(.defaultLogin)
        }
    }

    private func startIsolatedSignIn(for expected: CLIConnectionContext, retry: CLIBinding?, replacing: Bool) async {
        contextDidChange()
        guard !isBusy, let context, context == expected, context.identity.isComplete else { return }
        let generation = self.generation
        phase = .checking; clearFeedback(); signInIsAutomatic = false
        do {
            let candidate = try retry ?? (binding?.choice == .isolated ? binding : nil)
                ?? operations.make(.isolated, context.identity)
            let access = try await operations.access()
            guard stillCurrent(context, generation: generation) else { return }
            let status = try await access.status(candidate)
            guard stillCurrent(context, generation: generation) else { return }
            guard status == .matched || status == .notLoggedIn || status == .different else {
                checkedAt = Date()
                phase = .unconfirmed
                return
            }
            if status == .matched {
                if binding != candidate {
                    try operations.save(candidate)
                    binding = candidate; choice = candidate.choice
                    refreshLocalRecord()
                }
                pendingLoginBinding = nil
                try await complete(.matched, binding: candidate, access: access, context: context, generation: generation)
                return
            }
            guard status == .notLoggedIn || replacing else {
                stopAtOtherAccount(candidate, context: context)
                return
            }
            if binding != candidate {
                // Defer saving/publishing any new isolated binding until `confirmLogin()` verifies `.matched`.
                pendingLoginBinding = candidate
            } else {
                pendingLoginBinding = nil
            }
            try await complete(.notLoggedIn, binding: candidate, access: access, context: context, generation: generation,
                               replacing: replacing)
        } catch {
            guard stillCurrent(context, generation: generation) else { return }
            recordFailure(error)
        }
    }

    /// Continues a new desktop sign-in. Unlike a click, this may only fill an empty terminal: any login
    /// already there, matching or not, is left exactly as it is and no terminal window is opened.
    func continueDesktopSignIn(_ choice: CLIBindingChoice, for expected: CLIConnectionContext) async {
        contextDidChange()
        guard !isBusy, phase != .waitingForLogin, let context, context == expected, context.identity.isComplete else { return }
        let generation = self.generation
        phase = .checking; clearFeedback()
        pendingLoginBinding = nil
        do {
            let candidate = try binding.flatMap { $0.choice == choice ? $0 : nil } ?? operations.make(choice, context.identity)
            let access = try await operations.access()
            guard stillCurrent(context, generation: generation) else { return }
            let status = try await access.status(candidate)
            guard stillCurrent(context, generation: generation) else { return }
            switch status {
            case .notLoggedIn:
                if binding != candidate { pendingLoginBinding = candidate }
                signInIsAutomatic = true
                try await complete(.notLoggedIn, binding: candidate, access: access, context: context, generation: generation)
            case .different:
                stopAtOtherAccount(candidate, context: context)
            case .matched, .unconfirmed:
                phase = .unconfirmed // The next status read publishes a verified login.
            }
        } catch {
            guard stillCurrent(context, generation: generation) else { return }
            signInIsAutomatic = false
            switch error as? CLITerminalFailure {
            case .statusTimedOut?, .statusUnconfirmed?: phase = .unconfirmed // Another read was busy; try again later.
            default: recordFailure(error); failedAutomatically = true
            }
        }
    }

    /// Someone else is signed in here. Only an explicit "sign in again" may replace that login.
    private func stopAtOtherAccount(_ candidate: CLIBinding, context: CLIConnectionContext) {
        checkedAt = Date(); pendingLoginBinding = nil
        mismatchedDirectory = candidate.directory; phase = .mismatched
        localRecord = .differentAccount
        detail = operations.mismatchDetail(candidate, context)
    }

    /// The official CLI reports nobody signed in there, so that directory's "another account" result is over.
    func didObserveSignedOut(in directory: URL) {
        guard phase == .mismatched,
              mismatchedDirectory?.standardizedFileURL.path == directory.standardizedFileURL.path else { return }
        generation += 1; phase = .unconfirmed; clearFeedback()
    }

    func resetChoice() {
        guard !isBusy else { return }
        operations.clearSignInAttempt()
        pendingLoginBinding = nil; signInIsAutomatic = false
        generation += 1; phase = .choosing; clearFeedback()
    }
    func cancelWaiting() {
        guard phase == .waitingForLogin else { return }
        operations.clearSignInAttempt()
        pendingLoginBinding = nil; signInIsAutomatic = false
        generation += 1; phase = .unconfirmed; checkedAt = nil; clearFeedback()
        refreshLocalRecord()
    }
    /// Stops an automatic window whose launcher has not begun the official sign-in. A running one is left alone.
    func recallUnstartedSignIn() {
        guard signInIsAutomatic, !operations.signInStarted() else { return }
        // A failed check may have replaced the waiting state; the queued window still has to be called back.
        operations.clearSignInAttempt()
        pendingLoginBinding = nil; signInIsAutomatic = false; generation += 1
        if phase == .waitingForLogin || phase == .failed { phase = .unconfirmed; checkedAt = nil; clearFeedback() }
        refreshLocalRecord()
    }
    func dismissFailure() {
        guard phase == .failed else { return }
        generation += 1; phase = .unconfirmed; clearFeedback()
        refreshLocalRecord()
    }
    /// Commit only the exact directory awaiting authorization. A status for the old
    /// default account cannot close another directory's browser flow.
    func confirmObservedLogin(_ verified: CLIBinding) throws {
        guard let context, operations.context() == context,
              let pending = pendingLoginBinding ?? binding,
              pending.directory.path == verified.directory.path, pending.choice == verified.choice,
              verified.identity.samePrincipal(as: context.identity) else { return }
        switch phase {
        case .waitingForLogin: break
        // An automatic sign-in can finish after its check failed, was dismissed or found somebody else.
        // Settle it here too, or its old receipt would count again. A click's own result stays on screen.
        case .failed where signInIsAutomatic || failedAutomatically: break
        case .unconfirmed where signInIsAutomatic, .mismatched where signInIsAutomatic: break
        default: return
        }
        if binding != pending { try operations.save(pending) }
        binding = pending
        choice = pending.choice
        finishVerifiedLogin()
    }

    func markDefaultLoginVerified() {
        guard phase == .waitingForLogin, binding != nil else { return }
        finishVerifiedLogin()
    }

    private func finishVerifiedLogin() {
        operations.clearSignInAttempt()
        pendingLoginBinding = nil
        checkedAt = Date()
        phase = .matched
        if let binding { localRecord = .sameAccount(binding.choice) }
        clearFeedback()
    }
    func defaultLoginDidChange() {
        refreshLocalRecord()
        defaultLoginAvailable = false
        legacyBackupAvailable = false
        guard choice == .defaultLogin else { return }
        if phase == .waitingForLogin { checkedAt = nil; return }
        generation += 1; phase = .unconfirmed; checkedAt = nil; clearFeedback()
    }
}
