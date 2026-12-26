import Foundation
import SwitcherCore

private extension CLIConnectionOperations {
    @MainActor init(context: @escaping () -> CLIConnectionContext?, load: @escaping (CLIIdentity) throws -> CLIBinding?,
                    save: @escaping (CLIBinding) throws -> Void, make: @escaping (CLIBindingChoice, CLIIdentity) throws -> CLIBinding,
                    status: @escaping (CLIBinding) async throws -> CLIBindingStatus, launch: @escaping (CLIBinding) async throws -> Void,
                    localRecord: @escaping (CLIIdentity, CLIBinding?) -> CLILocalRecord = { _, _ in .unconfirmed },
                    hasRecoverableBackup: @escaping (CLIConnectionContext) throws -> Bool = { _ in false },
                    restoreLegacyBackup: @escaping (CLIConnectionContext) async throws -> Void = { _ in throw SafetyError("fixture backup unavailable") }) {
        self.init(context: context, load: load, save: save, make: make,
                  access: { CLIConnectionAccess(status: status, launch: { binding, _ in try await launch(binding) }) },
                  localRecord: localRecord,
                  hasRecoverableBackup: hasRecoverableBackup, restoreLegacyBackup: restoreLegacyBackup)
    }
}

@MainActor func unifiedControlsChecks() async throws -> Int {
    var checks = 0
    func require(_ value: Bool, _ text: String) { precondition(value, text); checks += 1 }
    let identity = CLIIdentity(accountID: "fixture-a", organizationID: "fixture-org", email: "a@example.invalid")
    let other = CLIIdentity(accountID: "fixture-b", organizationID: "fixture-org", email: "b@example.invalid")
    var context: CLIConnectionContext? = .init(profile: "Personal", identity: identity)
    var bindings: [String: CLIBinding] = [:], launched: [CLIBinding] = []
    var defaultStatus: CLIBindingStatus = .matched, isolatedStatus: CLIBindingStatus = .notLoggedIn
    var failure = false, statusReads = 0
    let fakeHome = URL(fileURLWithPath: "/fixture-home")
    // R4/R5: fake binding store and CLI. The authenticated directory wins, never a stale label.
    let continuityHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: continuityHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: continuityHome) }
    let repo = CLIBindingRepository(file: continuityHome.appendingPathComponent("bindings.json"), home: continuityHome)
    let primary = CLIBinding(identity: identity, choice: .isolated,
                             directory: try CLIBinding.directory(for: .isolated, identity: identity, home: continuityHome))
    try repo.save(primary)
    let native = continuityHome.appendingPathComponent(".claude.json")
    try CLIJSON.encode(["oauthAccount": ["accountUuid":"fixture-a", "organizationUuid":"fixture-org",
                                         "emailAddress":"a@example.invalid"]]).write(to: native)
    var probes: [CLIBindingChoice] = []
    func inspect(_ first: CLILoginStatus, _ second: CLILoginStatus,
                 _ secondIdentity: CLIIdentity?, _ allow: Bool = true) async throws -> CLIStatusPresentation {
        probes = []
        return try await CLIContinuity.inspect(primary: primary, repository: repo, mayRecover: allow) { candidate in
            probes.append(candidate.choice)
            let status = candidate.choice == .isolated ? first : second
            return CLIStatusPresentation(status: status, identity: candidate.choice == .isolated ? identity : secondIdentity)
        }
    }
    let original = try await inspect(.reported, .reported, identity)
    require(original.checkedBinding == primary && probes == [.isolated], "R5 valid binding wins even when two logins exist")
    let recovered = try await inspect(.needsLogin, .reported, identity)
    require(recovered.checkedBinding?.choice == .defaultLogin && probes == [.isolated,.defaultLogin],
            "R5 reuse only a confirmed same-principal alternative")
    let waiting = try await inspect(.needsLogin, .reported, identity, false)
    require(waiting.checkedBinding == nil && probes == [.isolated], "pending authorizations stay pinned")
    let signedOutBoth = try await inspect(.needsLogin, .needsLogin, nil)
    require(signedOutBoth.status == .needsLogin && signedOutBoth.checkedBinding == nil, "R4 authorize original only")
    let uncertain = try await inspect(.needsLogin, .unverified, nil)
    require(uncertain.status == .unverified && uncertain.checkedBinding == nil, "unknown status never forces login")
    let mismatch = try await inspect(.needsLogin, .reported, other)
    require(mismatch.checkedBinding == nil && mismatch.status == .unverified, "ignore a conflicting alternative")
    let ambiguous = try await inspect(.unverified, .reported, identity)
    require(ambiguous.checkedBinding == nil && probes == [.isolated], "an unreadable primary must not change binding")
    let stillOriginal = try repo.load(identity)
    require(stillOriginal == primary, "an observation cannot write before the caller checks its generation")
    let operations = CLIConnectionOperations(context: { context }, load: { bindings[try CLIBinding.key($0)] }, save: {
        bindings[try CLIBinding.key($0.identity)] = $0
    }, make: { mode, id in
        CLIBinding(identity: id, choice: mode, directory: try CLIBinding.directory(for: mode, identity: id, home: fakeHome))
    }, status: { binding in
        statusReads += 1
        if failure { throw SafetyError("fixture timeout") }
        return binding.choice == .defaultLogin ? defaultStatus : isolatedStatus
    }, launch: { launched.append($0) })
    var withRecords = operations
    var observedRecord: CLILocalRecord = .sameAccount(.defaultLogin)
    withRecords.localRecord = { identity, binding in
        if identity.samePrincipal(as: other) { return .notPrepared }
        if binding?.choice == .isolated, observedRecord == .differentAccount { return .notPrepared }
        return observedRecord
    }
    let controller = CLIConnectionController(operations: withRecords)
    controller.contextDidChange()
    require(controller.localRecord == .sameAccount(.defaultLogin) && controller.phase == .unlinked
                && bindings.isEmpty && launched.isEmpty && statusReads == 0,
            "a local record is shown without being saved as a verified binding")
    await controller.open()
    require(controller.phase == .choosing && controller.defaultMatches && bindings.isEmpty && launched.isEmpty,
            "a matching default login is offered without creating a binding or opening before selection")
    await controller.choose(.defaultLogin)
    require(controller.phase == .matched && controller.choice == .defaultLogin && launched.count == 1,
            "explicit default selection reuses the matching login")
    let first = launched[0]
    await controller.open()
    require(launched.count == 2 && launched[1] == first && bindings.count == 1,
            "returning to an account reuses its binding and original history location")
    observedRecord = .differentAccount
    controller.refreshLocalRecord()
    require(controller.localRecord == .differentAccount && controller.phase == .unconfirmed && controller.checkedAt == nil,
            "a changed local account record invalidates the previous identity match without opening a CLI")
    defaultStatus = .different; controller.defaultLoginDidChange()
    require(controller.phase == .unconfirmed, "external default login change invalidates a prior match")
    await controller.open()
    require(controller.phase == .mismatched && launched.count == 2 && !controller.defaultLoginAvailable,
            "a different signed-in account is not offered as a default login option")
    await controller.choose(.isolated)
    require(controller.phase == .waitingForLogin && launched.last?.choice == .isolated,
            "opening an isolated directory does not mean official login has completed")
    require(bindings.values.first?.choice == .defaultLogin && controller.authorizationChoice == .isolated,
            "R4 a retry targets the pending isolated account, not the previously saved default")
    isolatedStatus = .matched; await controller.confirmLogin()
    require(bindings.values.first?.choice == .isolated,
            "R4 a confirmed same-account login commits the new choice")
    require(controller.phase == .matched && controller.checkedAt != nil, "the official identity report completes linking")
    var nativeFollowOperations = operations
    nativeFollowOperations.usesDefaultLogin = { $0.samePrincipal(as: identity) }
    let nativeFollow = CLIConnectionController(operations: nativeFollowOperations)
    defaultStatus = .matched
    await nativeFollow.open()
    require(launched.last?.choice == .defaultLogin && nativeFollow.preferredChoice == .defaultLogin,
            "a current default login takes precedence over the saved isolated binding")
    let nativeLaunchCount = launched.count
    await nativeFollow.choose(.isolated)
    require(launched.count == nativeLaunchCount && nativeFollow.currentBinding?.choice == .isolated,
            "an isolated binding is retained for write-back without launching another login")
    // When default CLI was thought to match (stale metadata) but official status reports notLoggedIn or unconfirmed,
    // clicking the terminal button must present actionable choices (including restore), never stay silently unconfirmed.
    var observedDefaultStatuses: [CLIBindingStatus] = []
    var staleDefaultOps = nativeFollowOperations
    staleDefaultOps.hasRecoverableBackup = { _ in true }
    staleDefaultOps.didObserveDefaultStatus = { _, status in observedDefaultStatuses.append(status) }
    let staleDefault = CLIConnectionController(operations: staleDefaultOps)
    defaultStatus = .notLoggedIn
    await staleDefault.open()
    require(staleDefault.phase == .choosing && staleDefault.legacyBackupAvailable && staleDefault.defaultLoginAvailable
                && staleDefault.detail != nil && observedDefaultStatuses == [.notLoggedIn],
            "clicking terminal when stale default is actually signed out opens choices with restore option instead of doing nothing")
    defaultStatus = .unconfirmed
    await staleDefault.open()
    require(staleDefault.phase == .choosing && !staleDefault.defaultLoginAvailable
                && staleDefault.detail != nil && observedDefaultStatuses == [.notLoggedIn, .unconfirmed],
            "unconfirmed default status opens choices with explanation instead of silently doing nothing")
    defaultStatus = .different
    await staleDefault.open()
    require(staleDefault.phase == .mismatched && staleDefault.localRecord == .differentAccount
                && observedDefaultStatuses == [.notLoggedIn, .unconfirmed, .different],
            "different default status reports mismatch and updates observed default status")
    var backedUp: [CLIConnectionContext] = []
    var backupDenied = false
    var backupOperations = operations
    backupOperations.backupDefaultLogin = {
        if backupDenied { throw SafetyError("fixture backup denied") }
        backedUp.append($0)
    }
    let loginBackup = CLIConnectionController(operations: backupOperations)
    defaultStatus = .matched
    await loginBackup.choose(.defaultLogin)
    require(backedUp == [context!] && loginBackup.phase == .matched, "opening the matching default login completes its backup")
    backupDenied = true
    await loginBackup.confirmLogin()
    require(loginBackup.phase == .matched && loginBackup.detail?.contains("备份尚未更新") == true,
            "backup failure preserves successful login while exposing that backup is pending")
    backupDenied = false
    await loginBackup.confirmLogin()
    require(backedUp.count == 2 && loginBackup.detail == nil, "confirming a login retries a pending default backup")
    let countBeforeSeparate = backedUp.count
    await loginBackup.choose(.isolated)
    require(backedUp.count == countBeforeSeparate, "an isolated login is never copied into the default-account backup")
    context = .init(profile: "Business", identity: other); defaultStatus = .different
    controller.contextDidChange()
    require(controller.localRecord == .notPrepared, "switching the desktop account immediately updates the CLI record")
    await controller.open()
    require(controller.phase == .choosing && controller.expectedProfile == "Business", "a second account gets a setup step, not the first account's directory")
    let before = launched.count; failure = true
    await controller.choose(.isolated)
    require(controller.phase == .failed && launched.count == before && bindings.count == 1,
            "status timeout is an error, not an instruction to relogin or create a successful binding")

    var finish: CheckedContinuation<CLIBindingStatus, Never>?
    let delayed = CLIConnectionController(operations: .init(context: { context }, load: { _ in nil }, save: { _ in preconditionFailure("stale result must not save") }, make: operations.make,
        status: { _ in await withCheckedContinuation { finish = $0 } }, launch: { _ in preconditionFailure("stale result must not launch") }))
    let request = Task { @MainActor in await delayed.open() }
    while finish == nil { await Task.yield() }
    context = .init(profile: "Personal", identity: identity); delayed.contextDidChange()
    finish!.resume(returning: .matched); await request.value
    require(delayed.phase == .unlinked && delayed.expectedProfile == "Personal", "a late report cannot link the account selected afterwards")

    observedRecord = .sameAccount(.isolated)
    let launchesBeforeReturn = launched.count
    controller.contextDidChange()
    require(controller.expectedProfile == "Personal" && controller.choice == .isolated
                && controller.localRecord == .sameAccount(.isolated) && launched.count == launchesBeforeReturn,
            "returning to account A restores A's saved terminal directory without starting a terminal")

    var reusedDirectory: CLIBinding?
    let existingIsolated = CLIConnectionController(operations: .init(context: { context }, load: { _ in nil }, save: { reusedDirectory = $0 }, make: operations.make,
        status: { $0.choice == .isolated ? .matched : .different }, launch: { _ in },
        localRecord: { _, _ in .sameAccount(.isolated) }))
    await existingIsolated.open()
    require(existingIsolated.phase == .choosing && reusedDirectory == nil,
            "an existing independent login does not bypass the first directory selection")
    await existingIsolated.choose(.isolated)
    require(existingIsolated.phase == .matched && reusedDirectory?.choice == .isolated,
            "choosing an existing owned directory reuses its verified login")

    var reopenedDefault: CLIBinding?
    let expiredDefault = CLIConnectionController(operations: .init(context: { context }, load: { try operations.make(.defaultLogin, $0) },
        save: { _ in }, make: operations.make, status: { _ in .notLoggedIn },
        launch: { reopenedDefault = $0 }, localRecord: { _, _ in .sameAccount(.defaultLogin) }))
    await expiredDefault.open()
    require(expiredDefault.phase == .waitingForLogin && reopenedDefault?.choice == .defaultLogin,
            "an explicit sign-in action reopens the matching default directory without creating a new profile")

    var recoverableDefaultLaunched = false
    var recoverableObserved: [CLIBindingStatus] = []
    var recoverableOps = CLIConnectionOperations(context: { context }, load: { try operations.make(.defaultLogin, $0) },
        save: { _ in }, make: operations.make,
        access: { .init(status: { _ in .notLoggedIn }, launch: { _, _ in recoverableDefaultLaunched = true }) },
        localRecord: { _, _ in .sameAccount(.defaultLogin) }, hasRecoverableBackup: { _ in true })
    recoverableOps.didObserveDefaultStatus = { _, status in recoverableObserved.append(status) }
    let recoverableDefault = CLIConnectionController(operations: recoverableOps)
    await recoverableDefault.open()
    require(recoverableDefault.phase == .choosing && recoverableDefault.legacyBackupAvailable
                && !recoverableDefaultLaunched && recoverableObserved == [.notLoggedIn],
            "bound default login that is signed out routes to choices with restore when a backup or isolated login exists")
    await recoverableDefault.choose(.defaultLogin)
    require(recoverableDefault.phase == .waitingForLogin && recoverableDefaultLaunched,
            "explicitly choosing default sign-in from the picker launches sign-in even when a local backup exists")
    recoverableDefault.cancelWaiting()
    require(recoverableDefault.phase == .unconfirmed,
            "cancelling waiting-for-login exits the pending authorization state cleanly")
    await recoverableDefault.choose(.defaultLogin)
    require(recoverableDefault.phase == .waitingForLogin, "re-entering sign-in returns to waitingForLogin")
    recoverableDefault.markDefaultLoginVerified()
    require(recoverableDefault.phase == .matched && recoverableDefault.checkedAt != nil,
            "passive default login detection auto-completes waitingForLogin")
    controller.dismissFailure()
    require(controller.phase != .failed, "dismissFailure clears a failed terminal phase cleanly")
    let exhaustedRestore = CLIConnectionController(operations: .init(context: { context }, load: { _ in nil },
        save: { _ in }, make: operations.make, status: { _ in .notLoggedIn }, launch: { _ in },
        hasRecoverableBackup: { _ in true },
        restoreLegacyBackup: { _ in throw SafetyError("已保存的终端登录已失效，请点击右上角终端图标重新登录。") }))
    await exhaustedRestore.open(showLoginChoices: true)
    require(exhaustedRestore.phase == .choosing && exhaustedRestore.legacyBackupAvailable,
            "restore card starts available before revoked-token attempt")
    await exhaustedRestore.restoreLegacyBackup(for: context!)
    require(exhaustedRestore.phase == .choosing && !exhaustedRestore.legacyBackupAvailable && exhaustedRestore.defaultLoginAvailable,
            "a revoked/exhausted restore drops the dead restore card so default sign-in becomes primary")

    var backupChecks: [String] = [], restored: [CLIConnectionContext] = [], openedForRecovery: [CLIBinding] = []
    var backupExists = true, backupReadable = true, backupMatches = true
    var reportedDefault: CLIBindingStatus = .notLoggedIn
    var reportedIsolated: CLIBindingStatus = .notLoggedIn
    var recoveryBinding: CLIBinding?
    let recovery = CLIConnectionController(operations: .init(context: { context }, load: { _ in recoveryBinding },
        save: { recoveryBinding = $0 }, make: operations.make,
        status: { $0.choice == .defaultLogin ? reportedDefault : reportedIsolated },
        launch: { openedForRecovery.append($0) },
        localRecord: { _, _ in .sameAccount(.defaultLogin) }, hasRecoverableBackup: { expected in
            backupChecks.append(expected.profile)
            if !backupReadable { throw SafetyError("fictional access failure") }
            return backupExists
        }, restoreLegacyBackup: {
            guard backupMatches else { throw SafetyError("fixture backup mismatch") }
            restored.append($0)
        }))
    let personal = context!
    await recovery.open(showLoginChoices: true)
    require(recovery.phase == .choosing && recovery.legacyBackupAvailable && recovery.defaultLoginAvailable &&
            openedForRecovery.isEmpty && restored.isEmpty && recoveryBinding == nil,
            "signed-out default remains a sign-in option even when an old backup exists")
    await recovery.restoreLegacyBackup(for: .init(profile: personal.profile, identity: other))
    require(restored.isEmpty && recovery.legacyBackupAvailable, "confirmation for a different identity cannot restore")
    backupMatches = false
    await recovery.restoreLegacyBackup(for: personal)
    require(recovery.phase == .choosing && recovery.detail == "fixture backup mismatch" && recovery.defaultLoginAvailable &&
            restored.isEmpty && openedForRecovery.isEmpty && recoveryBinding == nil,
            "a rejected backup returns to setup and leaves default sign-in available without changing any login")
    backupMatches = true
    await recovery.restoreLegacyBackup(for: personal)
    require(restored == [personal] && !recovery.legacyBackupAvailable && openedForRecovery.isEmpty,
            "only a matching explicit confirmation restores; it does not launch a terminal")

    reportedIsolated = .matched
    await recovery.open()
    require(recovery.phase == .choosing && recoveryBinding == nil && openedForRecovery.isEmpty && backupChecks.count == 1,
            "unbound setup offers a choice without launching or checking a legacy backup")
    await recovery.choose(.isolated)
    require(recovery.phase == .matched && recovery.choice == .isolated,
            "explicit selection reuses the existing isolated login")
    reportedDefault = .matched
    await recovery.open()
    require(recovery.phase == .matched && recovery.choice == .isolated && backupChecks.count == 1,
            "the saved isolated choice wins when both directories match")
    await recovery.open(showLoginChoices: true)
    require(recovery.phase == .choosing && recovery.defaultMatches && recovery.choice == .isolated,
            "manual terminal options offer a matching default without changing the saved choice")
    await recovery.choose(.defaultLogin)
    require(recovery.phase == .matched && recovery.choice == .defaultLogin,
            "an explicit selection changes the preferred directory")
    reportedIsolated = .notLoggedIn
    reportedDefault = .notLoggedIn
    backupReadable = false
    await recovery.open(showLoginChoices: true)
    require(recovery.phase == .choosing && !recovery.legacyBackupAvailable && recovery.detail != nil && openedForRecovery.count == 3,
            "unknown backup status does not silently start a fresh login")
    backupReadable = true
    await recovery.open()
    context = .init(profile: "Business", identity: other)
    await recovery.restoreLegacyBackup(for: personal)
    require(restored == [personal] && !recovery.legacyBackupAvailable,
            "an account switch invalidates a pending restore confirmation")
    context = personal; recoveryBinding = nil; backupExists = false
    await recovery.open()
    require(recovery.phase == .choosing && recoveryBinding == nil && restored == [personal],
            "an empty default still waits for the user to choose a directory")
    await recovery.choose(.defaultLogin)
    require(recovery.phase == .waitingForLogin && openedForRecovery.last?.choice == .defaultLogin && restored == [personal],
            "choosing the empty default starts official login without an automatic restore")
    backupExists = true
    let launchedBeforeOptions = openedForRecovery
    await recovery.open(showLoginChoices: true)
    require(recovery.phase == .choosing && recovery.legacyBackupAvailable && recovery.defaultLoginAvailable
            && openedForRecovery == launchedBeforeOptions && restored == [personal],
            "sign-in options return a waiting login to backup selection without launching or restoring")

    var uncertainLaunches: [CLIBinding] = [], uncertainSaves: [CLIBinding] = []
    let uncertainDefault = CLIConnectionController(operations: .init(context: { context }, load: { _ in nil },
        save: { uncertainSaves.append($0) }, make: operations.make,
        status: { $0.choice == .defaultLogin ? .unconfirmed : .notLoggedIn },
        launch: { uncertainLaunches.append($0) }))
    await uncertainDefault.open()
    require(uncertainDefault.phase == .choosing && uncertainSaves.isEmpty && uncertainLaunches.isEmpty,
            "an unconfirmed default may offer separate setup without declaring logout or changing the default")
    await uncertainDefault.choose(.defaultLogin)
    require(uncertainDefault.phase == .unconfirmed && uncertainSaves.isEmpty && uncertainLaunches.isEmpty,
            "an unconfirmed default is never saved or opened as the desktop account")
    await uncertainDefault.choose(.isolated)
    require(uncertainDefault.phase == .waitingForLogin && uncertainSaves.isEmpty
                && uncertainLaunches.last?.choice == .isolated,
            "separate official login starts without saving an unverified binding")

    var freshLaunch: CLIBinding?
    var defaultRecord: CLILocalRecord = .notPrepared
    let signedOut = CLIConnectionController(operations: .init(context: { context }, load: { _ in nil },
        save: { _ in }, make: operations.make, status: { _ in .notLoggedIn }, launch: { freshLaunch = $0 },
        localRecord: { _, _ in defaultRecord }))
    await signedOut.open()
    require(signedOut.phase == .choosing && signedOut.defaultLoginAvailable && freshLaunch == nil,
            "an empty default may be selected but is never launched automatically")
    defaultRecord = .differentAccount
    await signedOut.open()
    require(signedOut.phase == .choosing && !signedOut.defaultLoginAvailable && freshLaunch == nil,
            "a signed-out default with another account's local record cannot be selected")

    let arbitraryProfile = CLIConnectionContext(profile: "Research Team", identity: other)
    let separateBinding = try operations.make(.isolated, other)
    var heldBinding: CLIBinding? = separateBinding
    var preparations = 0
    var inspections: [CLIBindingChoice] = []
    var terminalIntents: [CLITerminalIntent] = []
    var routeBlocked = false
    var terminalVisible = true, terminalFocuses = 0
    var verifiedLogins: [CLIBinding] = []
    var routeStatus: CLIBindingStatus = .notLoggedIn
    let multiAccountOperations = CLIConnectionOperations(context: { arbitraryProfile }, load: { _ in heldBinding },
        save: { heldBinding = $0 }, make: operations.make, access: {
            preparations += 1
            if routeBlocked { throw CLITerminalFailure.route(SafetyDecision(.countryUnknown)) }
            return CLIConnectionAccess(status: { candidate in
                inspections.append(candidate.choice)
                return candidate.choice == .isolated ? routeStatus : .different
            }, launch: { candidate, intent in
                require(candidate == separateBinding, "only the selected account directory can be opened")
                terminalIntents.append(intent)
            })
        }, backupDefaultLogin: { _ in preconditionFailure("separate terminal must not write the default backup") },
        focusAuthorizationTerminal: { terminalFocuses += 1; return terminalVisible },
        didVerifyLogin: { _, candidate in verifiedLogins.append(candidate) },
        localRecord: { _, candidate in candidate?.choice == .isolated ? .notPrepared : .differentAccount },
        restoreLegacyBackup: { _ in preconditionFailure("opening and changing directories never restore a backup") })
    let staleOpen = CLIConnectionController(operations: multiAccountOperations)
    await staleOpen.choose(.isolated, allowSignIn: false)
    require(staleOpen.phase == .unconfirmed && terminalIntents.isEmpty && heldBinding == separateBinding,
            "an Open action does not start browser sign-in when the last probe reports signed out")
    routeStatus = .matched
    await staleOpen.choose(.isolated, allowSignIn: false)
    require(terminalIntents == [.open], "Open reuses a verified login with no authorization prompt")
    preparations = 0; inspections = []; terminalIntents = []; verifiedLogins = []; routeStatus = .notLoggedIn
    let multiAccount = CLIConnectionController(operations: multiAccountOperations)
    await multiAccount.open()
    require(multiAccount.expectedProfile == arbitraryProfile.profile && multiAccount.preferredChoice == .isolated
            && multiAccount.phase == .waitingForLogin && preparations == 1 && inspections == [.isolated]
            && terminalIntents == [.signIn],
            "a remembered separate account uses one gate, no default login check, and official sign-in when signed out")
    multiAccount.returnToAuthorizationTerminal()
    require(terminalFocuses == 1 && inspections == [.isolated] && terminalIntents == [.signIn],
            "manual callback acts on the existing terminal without starting another login or status check")
    terminalVisible = false
    multiAccount.returnToAuthorizationTerminal()
    require(terminalFocuses == 2 && multiAccount.detail != nil && multiAccount.phase == .waitingForLogin,
            "a closed terminal keeps login pending and tells the user how to restart manually")
    await multiAccount.confirmLogin()
    require(multiAccount.phase == .waitingForLogin && terminalIntents == [.signIn] && verifiedLogins.isEmpty,
            "a local signed-out report cannot confirm the browser flow or launch a second process")
    routeStatus = .matched
    await multiAccount.confirmLogin()
    multiAccount.returnToAuthorizationTerminal()
    require(terminalFocuses == 2 && verifiedLogins == [separateBinding],
            "fresh matched status confirms that binding only and the fallback is inactive afterwards")
    await multiAccount.open()
    require(multiAccount.phase == .matched && terminalIntents == [.signIn, .open],
            "a completed match opens a session without restarting sign-in")
    routeBlocked = true
    await multiAccount.open()
    require(multiAccount.phase == .failed && multiAccount.routeDecision?.reason == .countryUnknown
            && terminalIntents == [.signIn, .open] && inspections.allSatisfy { $0 == .isolated },
            "an indeterminate route fails closed before touching either login or opening a terminal")
    routeBlocked = false
    await multiAccount.open(showLoginChoices: true)
    require(multiAccount.phase == .choosing && !multiAccount.defaultLoginAvailable && heldBinding == separateBinding,
            "manual options keep another account's default login unavailable")
    await multiAccount.choose(.defaultLogin)
    require(multiAccount.phase == .mismatched && heldBinding == separateBinding && terminalIntents == [.signIn, .open],
            "manual choice rechecks identity and refuses another account's default directory")
    heldBinding = nil
    inspections.removeAll()
    routeStatus = .notLoggedIn
    let newAccount = CLIConnectionController(operations: multiAccountOperations)
    await newAccount.open()
    require(newAccount.phase == .choosing && !newAccount.defaultLoginAvailable && inspections == [.defaultLogin] && heldBinding == nil,
            "an unbound account with a different default owner must choose before any launch")
    await newAccount.choose(.isolated)
    require(newAccount.phase == .waitingForLogin && inspections == [.defaultLogin, .isolated] &&
                heldBinding == nil && terminalIntents.last == .signIn,
            "the explicit choice starts sign-in only in the selected account directory without claiming it")
    routeStatus = .matched
    try newAccount.confirmObservedLogin(primary)
    require(newAccount.phase == .waitingForLogin && heldBinding == nil, "another account cannot complete pending sign-in")
    try newAccount.confirmObservedLogin(separateBinding)
    require(heldBinding == separateBinding && newAccount.phase == .matched,
            "the explicit choice commits after the selected account has been verified")
    require(AppLocalization.text("cli.openNamedIsolated", language: "zh", arguments: ["account": arbitraryProfile.profile])
            .contains(arbitraryProfile.profile), "terminal action labels use the current account name")
    for prior in [nil, try operations.make(.defaultLogin, other)] as [CLIBinding?] {
        heldBinding = prior
        routeStatus = .notLoggedIn
        inspections.removeAll()
        terminalIntents.removeAll()
        var retryOps = multiAccountOperations
        retryOps.lastLoginDiagnostic = { .browserAuthorizationCanceled }
        let retry = CLIConnectionController(operations: retryOps)
        await retry.reSignInIsolated(for: arbitraryProfile)
        await retry.confirmLogin()
        require(retry.lastFailureReason == .browserAuthorizationCanceled && retry.authorizationChoice == .isolated,
                "cancelled isolated authorization preserves its exact pending target")
        await retry.retryWaitingSignIn()
        require(inspections == [.isolated, .isolated, .isolated] && heldBinding == prior &&
                terminalIntents == [.signIn, .signIn], "retry never uses an old default binding or creates a new one")
    }
    let gated = Store(demo: true)
    gated.cliRecoveryChecking = true
    let originalProfile = gated.current
    let installed = gated.cliShimInstalled
    await gated.switchTo("Business")
    gated.toggleCLIRouteShim()
    require(gated.current == originalProfile && gated.terminalChangeLocked && gated.cliShimInstalled == installed,
            "desktop switch and routing toggle reject an in-flight check")
    gated.cliRecoveryChecking = false
    gated.cliStatusRefreshing = true
    gated.toggleCLIRouteShim()
    require(gated.cliShimInstalled == installed && gated.terminalChangeLocked, "status check disables settings and one-shot open")
    gated.cliStatusRefreshing = false
    require(!gated.terminalChangeLocked, "controls unlock after the status check")

    // A new desktop sign-in continues with the terminal once, and never blocks changing accounts.
    let following = Store(demo: true)
    following.cliShimInstalled = true
    let desktopAccount = following.active!.snapshot!.identity.accountID!
    func desktop(_ account: String?, _ signedIn: Bool) -> LocalAccountObservation {
        LocalAccountObservation(desktopAccountID: account, fingerprint: "fixture-\(account ?? "none")-\(signedIn)",
                                desktopSignedIn: signedIn)
    }
    let link = following.cliConnection
    func signedOutTerminal() { following.cliStatus = .needsLogin; following.cliStatusCheckedAt = Date() }
    func newDesktopSignIn() {
        _ = following.applyLocalAccountObservation(desktop(nil, false))
        _ = following.applyLocalAccountObservation(desktop(desktopAccount, true))
    }
    signedOutTerminal()
    _ = following.applyLocalAccountObservation(desktop(desktopAccount, true))
    await following.continueWithTerminalSignIn()
    require(link.phase != .waitingForLogin, "a login that already existed at launch never opens a page")
    newDesktopSignIn()
    following.cliStatus = .unverified; following.cliStatusCheckedAt = nil
    await following.continueWithTerminalSignIn()
    require(link.phase != .waitingForLogin && following.terminalSignIn.pending != nil,
            "an unknown terminal status waits instead of guessing")
    signedOutTerminal()
    require(following.followPrompt == .login, "a checked signed-out terminal asks for sign-in")
    await following.continueWithTerminalSignIn()
    require(link.phase != .waitingForLogin && following.terminalSignIn.pending != nil,
            "a saved identity waits until the desktop's current login confirms it")
    following.profiles[0].snapshot?.fetchedAt = Date()
    await following.continueWithTerminalSignIn()
    require(link.phase != .waitingForLogin, "a fresh quota sample is not an identity check")
    following.updateTerminalSignIn { $0.didVerifyDesktop(account: desktopAccount, revision: "demo") }
    let followed = CLIBinding(identity: following.active!.snapshot!.identity, choice: .isolated, directory: fakeHome.appendingPathComponent("fixture-terminal"))
    try following.requireCurrentDesktopLogin(for: followed)
    following.updateTerminalSignIn { $0.didVerifyDesktop(account: desktopAccount, revision: "an earlier desktop login") }
    do {
        try following.requireCurrentDesktopLogin(for: followed)
        preconditionFailure("a desktop login that changed after the decision must stop the automatic window")
    } catch CLITerminalFailure.statusUnconfirmed { checks += 1 }
    following.updateTerminalSignIn { $0.didVerifyDesktop(account: desktopAccount, revision: "demo") }
    following.cliRouteError = "fixture leftover account text"
    require(following.followPrompt == .login, "leftover account text does not turn sign-in into a recheck")
    following.cliRouteError = nil
    following.beginYearAuthorization(following.active!.snapshot!.identity) { try await Task.sleep(nanoseconds: 9_000_000_000); return "" }
    await following.continueWithTerminalSignIn()
    require(link.phase != .waitingForLogin && following.terminalSignIn.pending != nil, "it waits while the user is authorizing for a year")
    await following.stopYearAuthorization()
    await following.continueWithTerminalSignIn()
    require(link.phase == .waitingForLogin && link.signInIsAutomatic, "a new desktop sign-in opens the terminal authorization page")
    require(following.terminalChangeLocked && !following.accountSwitchLocked, "an automatic page never locks the account list")
    await link.confirmLogin()
    require(link.phase == .waitingForLogin && !following.accountSwitchLocked, "checking an unfinished automatic page keeps the account list free")
    link.cancelWaiting()
    newDesktopSignIn()
    following.updateTerminalSignIn { $0.didVerifyDesktop(account: desktopAccount, revision: "demo") }
    await following.continueWithTerminalSignIn()
    require(link.phase != .waitingForLogin, "a dismissed page is not opened again by itself")
    await link.reSignInIsolated(for: .init(profile: following.current, identity: following.active!.snapshot!.identity))
    require(link.phase == .waitingForLogin && following.accountSwitchLocked, "a sign-in the user started still protects its account")
    let env = CLITerminalLaunch.environment(home: fakeHome, directory: fakeHome.appendingPathComponent(".claude"), inherited: ["CLAUDE_CONFIG_DIR": "/other", "ANTHROPIC_API_KEY": "fictional", "CLAUDE_ENV_FILE": "/fixture/previous-session-env", "HTTPS_PROXY": "http://fixture.invalid:1234"])
    require(env["CLAUDE_CONFIG_DIR"] == nil && env["ANTHROPIC_API_KEY"] == nil && env["CLAUDE_ENV_FILE"] == nil && env["HTTPS_PROXY"] != nil,
            "the explicit subscription launcher selects the probed directory and retains proxy routing")
    let proxy = try UsageQueryProxy(host: "127.0.0.1", port: 9876)
    let endpoint = CLITerminalLaunch.traceEndpoints[0]
    for (output, expected) in [
        (BoundedCLICommand.Output(status: 0, text: "loc=SG\n200", timedOut: false), "SG"),
        (.init(status: 0, text: "loc=US\n200", timedOut: false), "US"),
        (.init(status: 0, text: "loc=SG\n302", timedOut: false), nil),
        (.init(status: 56, text: "", timedOut: false), nil)
    ] {
        let country = await CLITerminalLaunch.traceCountry(endpoint: endpoint, proxy: proxy) { arguments in
            precondition(arguments.contains(proxy.url) && arguments.suffix(1) == [endpoint])
            precondition(arguments.contains("--noproxy") && !arguments.contains("--location"))
            return output
        }
        require(country == expected, "the terminal route probe preserves actual country, including a mismatch, and rejects redirects and errors")
    }
    let command = try CLITerminalLaunch.script(binding: first, executable: URL(fileURLWithPath: "/fixture/bin/claude"), home: fakeHome, proxy: proxy)
    require(!command.contains("/login") && !command.contains("/logout") && command.contains("exec /usr/bin/env") && command.contains("-u CLAUDE_ENV_FILE"),
            "launching never forces a login overwrite or logout")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-launch-fixture-" + UUID().uuidString)
    let quotedHome = root.appendingPathComponent("home with ' quote")
    try FileManager.default.createDirectory(at: quotedHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let privateCache = root.appendingPathComponent("preview-cache")
    let sharedCache = root.appendingPathComponent("original-cache")
    let old = Snapshot(fetchedAt: .distantPast)
    let verified = Snapshot(accountID: identity.accountID, organizationID: identity.organizationID, fetchedAt: Date())
    saveCache("Fixture", old, directory: sharedCache)
    require(loadCache("Fixture", directory: privateCache, legacy: sharedCache)?.identity.isComplete == false,
            "an old sample can still be displayed without pretending its identity was verified")
    saveCache("Fixture", verified, directory: privateCache)
    saveCache("Fixture", old, directory: sharedCache)
    require(loadCache("Fixture", directory: privateCache, legacy: sharedCache)?.identity.samePrincipal(as: identity) == true,
            "an original-version sample cannot overwrite the preview's verified identity")
    require(loadCache("Fixture", directory: sharedCache, legacy: sharedCache)?.identity.isComplete == false,
            "preview writes do not modify the original version's cache")
    let fakeCLI = quotedHome.appendingPathComponent("fictional-cli")
    try "#!/bin/sh\n[ -z \"$ANTHROPIC_API_KEY$CLAUDE_ENV_FILE\" ] || exit 7\n[ \"$CLAUDE_CONFIG_DIR\" = \"$EXPECTED_CLI_DIR\" ] || exit 8\n[ \"$HTTPS_PROXY:$https_proxy:$NO_PROXY:$no_proxy\" = 'http://127.0.0.1:9876:http://127.0.0.1:9876:localhost,127.0.0.1,::1:localhost,127.0.0.1,::1' ] || exit 9\nprintf fixture-ok\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    let quotedBinding = CLIBinding(identity: identity, choice: .defaultLogin, directory: quotedHome.appendingPathComponent(".claude"))
    let launcher = root.appendingPathComponent("launch.command")
    let separate = CLIBinding(identity: identity, choice: .isolated,
        directory: try CLIBinding.directory(for: .isolated, identity: identity, home: quotedHome))
    for launchBinding in [quotedBinding, separate] {
        try CLITerminalLaunch.script(binding: launchBinding, executable: fakeCLI, home: quotedHome, proxy: proxy)
            .write(to: launcher, atomically: true, encoding: .utf8)
        let launchedFixture = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [launcher.path], inherited: ["HOME": quotedHome.path, "ANTHROPIC_API_KEY": "fictional",
                "CLAUDE_ENV_FILE": "/fictional", "CLAUDE_CONFIG_DIR": "/fictional", "HTTPS_PROXY": "http://fixture.invalid:1234",
                "NO_PROXY": "*", "EXPECTED_CLI_DIR": launchBinding.choice == .isolated ? launchBinding.directory.path : ""],
            timeoutSeconds: 5, graceSeconds: 1)
        require(launchedFixture.status == 0 && launchedFixture.text == "fixture-ok",
                "both launch modes use the checked proxy, keep loopback callbacks local, and ignore stale auth overrides")
    }
    // The one-year login never reaches a script: the script only calls Switcher's own launcher.
    let router = root.appendingPathComponent("router with ' quote")
    try "#!/bin/sh\nprintf '%s|' \"$CLAUDE_SWITCHER_SELECTION\" \"$CLAUDE_CONFIG_DIR\" \"${CLAUDE_CODE_OAUTH_TOKEN-none}\" \"$@\"\n"
        .write(to: router, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: router.path)
    let routedScript = try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy,
        selection: ["CLAUDE_SWITCHER_SELECTION": "fixture-selection"], router: router)
    try routedScript.write(to: launcher, atomically: true, encoding: .utf8)
    let routedRun = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
        arguments: [launcher.path], inherited: ["HOME": quotedHome.path, "CLAUDE_CODE_OAUTH_TOKEN": "fictional-stale"],
        timeoutSeconds: 5, graceSeconds: 1)
    require(routedRun.text == "fixture-selection|\(separate.directory.path)|none|--switcher-cli-route|\(fakeCLI.path)|",
            "a one-year login opens through the checked launcher, pinned to its account, with no token in the script")
    do {
        _ = try CLITerminalLaunch.command(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, router: router)
        preconditionFailure("the launcher must always be told which account it opens")
    } catch CLITerminalFailure.statusUnconfirmed { checks += 1 }
    let yearStore = Store(demo: true)
    yearStore.cliShimInstalled = true
    let yearIdentity = yearStore.active!.snapshot!.identity
    let yearBinding = CLIBinding(identity: yearIdentity, choice: .isolated, directory: separate.directory)
    require(try yearStore.yearLoginStatus(yearBinding) == nil && yearStore.yearLoginRouter(yearBinding) == nil,
            "without a one-year login the regular sign-in is used as before")
    func years(_ created: Date) -> CLIYearLogin.Store {
        .init(info: { $0.samePrincipal(as: yearIdentity) ? .init(createdAt: created) : nil }, token: { _ in preconditionFailure("status never reads the token") },
              save: { _, _, _ in }, remove: { _ in })
    }
    yearStore.yearLogins = years(Date())
    let yearStatus = try yearStore.yearLoginStatus(yearBinding)
    require(yearStatus?.status == .reported && yearStatus?.usesYearLogin == true && yearStatus?.checkedBinding == yearBinding
            && yearStatus?.identity == yearIdentity, "a one-year login confirms the account without reading its token")
    require(try yearStore.yearLoginRouter(yearBinding) == Bundle.main.executableURL, "its terminals open through the launcher")
    require(try yearStore.yearLoginStatus(separate) == nil, "another account's one-year login is not this account's")
    yearStore.yearLogins = years(Date().addingTimeInterval(-366 * 86400))
    require(try yearStore.yearLoginStatus(yearBinding) == nil, "an expired one-year login falls back to the regular sign-in")
    yearStore.yearLogins = .init(info: { _ in throw SafetyError("locked") }, token: { _ in nil }, save: { _, _, _ in }, remove: { _ in })
    do { _ = try yearStore.yearLoginStatus(yearBinding); preconditionFailure("an unreadable keychain is not a missing login") }
    catch { checks += 1 }
    var locked = years(Date())
    locked.requireUnlocked = { throw SafetyError("locked") }
    yearStore.yearLogins = locked
    var failed = CLIStatusPresentation(detail: "unlock the fixture keychain")
    failed.usesYearLogin = true
    yearStore.invalidateCLIStatus()
    await yearStore.updateCLIStatus { failed }
    require(yearStore.followPrompt == .recheck && yearStore.yearLoginProblem == "unlock the fixture keychain",
            "a blocked one-year login tells the user what to do")
    await yearStore.updateCLIStatus { CLIStatusPresentation(detail: "try again later") }
    require(yearStore.yearLoginProblem == nil, "a regular sign-in keeps its own wording")
    do { _ = try yearStore.yearLoginStatus(yearBinding); preconditionFailure("a locked keychain must not look signed in") }
    catch { checks += 1 }
    locked = .init(info: { _ in nil }, token: { _ in nil }, save: { _, _, _ in }, remove: { _ in }, requireUnlocked: { throw SafetyError("locked") })
    yearStore.yearLogins = locked
    require(try yearStore.yearLoginStatus(yearBinding) == nil, "without a one-year login a locked keychain changes nothing")
    yearStore.cliStatus = .reported; yearStore.cliStatusCheckedAt = Date()
    yearStore.cliExpectedEnd = Date().addingTimeInterval(9 * 86400); yearStore.cliUsesYearLogin = true
    require(yearStore.followPrompt == .expiry, "a one-year login announces its end ten days ahead")
    yearStore.cliExpectedEnd = Date().addingTimeInterval(300 * 86400)
    require(yearStore.followPrompt == nil, "a fresh one-year login needs no reminder")
    yearStore.cliExpectedEnd = Date().addingTimeInterval(9 * 86400)
    require(yearStore.offersYearLoginRenewal, "renewing is offered next to opening Terminal")
    yearStore.cliUsesYearLogin = false
    require(!yearStore.offersYearLoginRenewal, "a regular sign-in is not renewed this way")
    yearStore.cliUsesYearLogin = true
    yearStore.invalidateCLIStatus()
    require(!yearStore.cliUsesYearLogin, "an account change forgets how the previous one was signed in")

    // Another account's text in the folder blocks the launch, so it is not reported as signed in.
    yearStore.yearLogins = years(Date())
    let conflicted = CLIBinding(identity: yearIdentity, choice: .isolated, directory: root.appendingPathComponent("conflicted"))
    try FileManager.default.createDirectory(at: conflicted.directory, withIntermediateDirectories: true)
    let conflictFile = conflicted.directory.appendingPathComponent(".claude.json")
    func leave(_ account: String, _ organization: String) throws {
        try CLIJSON.encode(["oauthAccount": ["accountUuid": account, "organizationUuid": organization]]).write(to: conflictFile)
    }
    try leave("someone-else", "another-organization")
    require(try yearStore.yearLoginStatus(conflicted) == nil && yearStore.yearLoginRouter(conflicted) == nil,
            "leftover text of another account goes to the regular check and its repair")
    try Data("not json".utf8).write(to: conflictFile)
    require(try yearStore.yearLoginStatus(conflicted) == nil, "unreadable account text is never taken as a match")
    try leave(yearIdentity.accountID!, yearIdentity.organizationID!)
    require(try yearStore.yearLoginStatus(conflicted) != nil, "the account's own text agrees with its one-year login")

    // The account's own terminal settings can choose another login. The launcher refuses that, so it is reported here too.
    let ownSettings = conflicted.directory.appendingPathComponent("settings.json")
    for text in ["{\"apiKeyHelper\":\"/fixture/helper\"}", "not json"] {
        try Data(text.utf8).write(to: ownSettings)
        do { _ = try yearStore.yearLoginStatus(conflicted); preconditionFailure("conflicting settings must not look signed in") }
        catch { checks += 1 }
    }
    try Data("{\"theme\":\"dark\"}".utf8).write(to: ownSettings)
    require(try yearStore.yearLoginStatus(conflicted) != nil, "ordinary settings do not matter")
    // The launcher refuses a link it does not know, whatever the target says.
    let ownLocal = conflicted.directory.appendingPathComponent("settings.local.json")
    try FileManager.default.createSymbolicLink(at: ownLocal, withDestinationURL: ownSettings)
    do { _ = try yearStore.yearLoginStatus(conflicted); preconditionFailure("settings the launcher refuses must not look signed in") }
    catch { checks += 1 }
    try FileManager.default.removeItem(at: ownLocal)
    // The server named another organization for this account.
    let movedOn = CLIIdentity(accountID: yearIdentity.accountID, organizationID: "another-organization", email: nil)
    yearStore.confirmedDesktop = (movedOn, "demo")
    do { _ = try yearStore.yearLoginStatus(conflicted); preconditionFailure("the old organization must not look current") }
    catch { require(error.localizedDescription == Store.organizationChanged.localizedDescription, "a changed organization is named") }
    yearStore.confirmedDesktop = (movedOn, "an earlier desktop login")
    do { _ = try yearStore.yearLoginStatus(conflicted); preconditionFailure("a renewed desktop login proves nothing") }
    catch { require(error.localizedDescription == Store.organizationChanged.localizedDescription, "the answer stands until the server gives another") }
    yearStore.confirmedDesktop = (yearIdentity, "demo")
    require(try yearStore.yearLoginStatus(conflicted) != nil, "the server naming this organization again clears it")
    yearStore.confirmedDesktop = nil

    // The page is locked to an organization, so the server must have named it for the login on disk now.
    let confirming = Store(demo: true)
    let mine = confirming.active!.snapshot!.identity
    let elsewhere = CLIIdentity(accountID: mine.accountID, organizationID: "new-organization", email: mine.email)
    var asked = 0
    for (answer, accepted) in [(nil, false), ((elsewhere, "demo"), false), ((mine, "an earlier login"), false), ((mine, "demo"), true)]
        as [((CLIIdentity, String)?, Bool)] {
        confirming.confirmedDesktop = (mine, "before the desktop signed in again")
        do {
            // The quota itself may be refused after the identity was settled.
            try await confirming.confirmDesktopOrganization(mine) { asked += 1; confirming.confirmedDesktop = answer; throw SafetyError("quota") }
            require(accepted, "only the current login's own organization may be authorized")
        } catch { require(!accepted, "a confirmed organization is enough") }
    }
    try await confirming.confirmDesktopOrganization(mine) { asked += 1 }
    require(asked == 4, "a login that is already confirmed is not asked about again")

    // An authorization belongs to the account it started with, even if the desktop moves on.
    @MainActor final class YearMemory { var saved: [String: String] = [:]; var removed: [String] = [] }
    let memory = YearMemory()
    func key(_ identity: CLIIdentity) -> String { identity.accountID! + "/" + identity.organizationID! }
    let authorizing = Store(demo: true)
    authorizing.yearLogins = .init(info: { _ in nil }, token: { _ in nil },
        save: { identity, token, _ in MainActor.assumeIsolated { memory.saved[key(identity)] = token } },
        remove: { identity in MainActor.assumeIsolated { memory.removed.append(key(identity)) } })
    let started = authorizing.active!.snapshot!.identity
    require(authorizing.cliShimInstalled == false, "fixture starts without terminal following")
    let later = CLIIdentity(accountID: "later-account", organizationID: "later-organization", email: "later@fixture.test")
    func settle() async { for _ in 0..<100 where authorizing.yearAuthorization != nil { try? await Task.sleep(nanoseconds: 20_000_000) } }
    var approve = false
    let approval: @MainActor () async throws -> String = {
        while !approve { try await Task.sleep(nanoseconds: 10_000_000) }
        return "fictional-token"
    }
    authorizing.beginYearAuthorization(started, obtain: approval)
    require(ApplicationInstall.hasActiveWork(authorizing), "an update waits for an authorization in progress")
    authorizing.beginYearAuthorization(later, obtain: approval)
    await authorizing.removeYearLogin(started)
    require(authorizing.yearAuthorization?.identity == started && memory.removed.isEmpty,
            "one authorization at a time, and nothing is removed under it")
    authorizing.profiles[authorizing.profiles.firstIndex { $0.name == authorizing.current }!].snapshot =
        Snapshot(accountID: later.accountID, organizationID: later.organizationID, fetchedAt: Date())
    authorizing.cliStatusRefreshing = true
    approve = true
    await settle()
    require(authorizing.yearLoginNotice?.text.contains("启用或更新终端跟随") == true,
            "without terminal following the result does not promise that a typed claude uses it")
    require(memory.saved == [key(started): "fictional-token"] && authorizing.yearLoginNotice?.identity == started,
            "the token and its message stay with the account that started, not the one now in the desktop")
    require(authorizing.yearAuthorization == nil && authorizing.cliStatusRefreshing,
            "a saved authorization is finished at once and offers no Cancel while an older check ends")
    authorizing.cliStatusRefreshing = false
    await authorizing.removeYearLogin(started)
    require(memory.removed == [key(started)], "removal deletes the confirmed account, not the current one")

    memory.saved = [:]; approve = false
    var cleaned = false
    authorizing.beginYearAuthorization(started) {
        defer { cleaned = true }
        return try await approval()
    }
    try await Task.sleep(nanoseconds: 50_000_000)
    await authorizing.stopYearAuthorization()
    require(cleaned && authorizing.yearAuthorization == nil && memory.saved.isEmpty && authorizing.yearLoginNotice == nil,
            "quitting waits for the helper's cleanup and saves nothing")
    // Cancelled just as the answer arrives: the user said no.
    authorizing.beginYearAuthorization(started) { authorizing.cancelYearAuthorization(); return "fictional-token" }
    await settle()
    require(memory.saved.isEmpty && authorizing.yearLoginNotice == nil, "a cancelled authorization is never saved")
    // A step that cannot stop midway may only fail after the user cancelled.
    authorizing.beginYearAuthorization(started) { authorizing.cancelYearAuthorization(); throw SafetyError("late failure") }
    await settle()
    require(authorizing.yearLoginNotice == nil, "a failure after Cancel is not shown")
    authorizing.beginYearAuthorization(started) { throw SafetyError("fixture failure") }
    await settle()
    require(authorizing.yearLoginNotice?.identity == started && authorizing.yearLoginNotice?.text == "fixture failure",
            "a failure is shown for its own account")
    let unnamed = CLIIdentity(accountID: started.accountID, organizationID: started.organizationID, email: nil)
    let startedProfile = authorizing.current
    approve = false
    authorizing.beginYearAuthorization(unnamed, obtain: approval)
    authorizing.current = "Moved On"
    require(authorizing.yearAuthorization?.name == startedProfile, "an account without an email keeps its own name while waiting")
    authorizing.cliShimInstalled = true
    authorizing.cliShimNeedsUpgrade = false
    approve = true
    await settle()
    require(authorizing.yearLoginNotice?.name == startedProfile && authorizing.yearLoginNotice?.text == "授权完成。新开的 claude 会自动使用。",
            "and in the result")

    // Finished after the desktop moved on: the account still opens, without a visit first.
    let pinnedHome = root.appendingPathComponent("pinned-home")
    try FileManager.default.createDirectory(at: pinnedHome, withIntermediateDirectories: true)
    let pinnedRepo = CLIBindingRepository(file: root.appendingPathComponent("pinned-bindings.json"), home: pinnedHome)
    yearStore.yearLogins = .none
    require(try yearStore.pinnedBinding(yearIdentity, profile: "Fixture", repository: pinnedRepo) == nil,
            "without a one-year login an account still needs its saved folder")
    yearStore.yearLogins = years(Date())
    let ownFolder = try CLIBinding.directory(for: .isolated, identity: yearIdentity, home: pinnedHome)
    require(try yearStore.pinnedBinding(yearIdentity, profile: "Fixture", repository: pinnedRepo)
            == CLIBinding(identity: yearIdentity, choice: .isolated, directory: ownFolder), "a one-year login opens in the account's own folder")
    require(try yearStore.pinnedBinding(later, profile: "Fixture", repository: pinnedRepo) == nil, "and only for its own account")
    try CLIJSON.encode(["oauthAccount": ["accountUuid": yearIdentity.accountID!, "organizationUuid": yearIdentity.organizationID!]])
        .write(to: pinnedHome.appendingPathComponent(".claude.json"))
    require(try yearStore.pinnedBinding(yearIdentity, profile: "Fixture", repository: pinnedRepo)?.choice == .defaultLogin,
            "an account already using the default folder keeps it")
    try """
    #!/bin/sh
    [ "$CLAUDE_CONFIG_DIR" = "$EXPECTED_CLI_DIR" ] || exit 11
    [ "$HTTPS_PROXY" = 'http://127.0.0.1:9876' ] || exit 12
    [ "$NO_PROXY" = 'localhost,127.0.0.1,::1' ] || exit 13
    [ -z "${ALL_PROXY-}${all_proxy-}" ] || exit 16
    [ "$#" = 5 ] && [ "$1" = '--setting-sources' ] && [ -z "$2" ] &&
        [ "$3 $4 $5" = 'auth login --claudeai' ] || exit 14
    IFS= read -r code
    [ "$code" = 'fictional-code' ] || exit 15
    printf official-login-fixture
    """.write(to: fakeCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    let directions = "Use the terminal's 100% fictional authorization prompt."
    try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                authorizationInstructions: directions)
        .write(to: launcher, atomically: true, encoding: .utf8)
    let signInFixture = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
        arguments: [launcher.path], inherited: ["HOME": quotedHome.path, "EXPECTED_CLI_DIR": separate.directory.path,
            "ALL_PROXY": "http://127.0.0.1:1082"],
        timeoutSeconds: 5, graceSeconds: 1, input: Data("fictional-code\n".utf8))
    require(signInFixture.status == 0 && signInFixture.text == directions + "\n\nofficial-login-fixture",
            "the launcher shows directions, omits the email hint, unsets ALL_PROXY, and passes standard input directly to native auth")
    for (language, web, longCode) in [("zh", "6 位验证码只填在最初请求邮件的网页", "长授权码"),
                                     ("en", "6-digit verification code only on the page", "longer authorization code")] {
        let guide = appText("cli.authorizationTerminalInstructions", language: language, arguments: ["account": "Demo"])
        try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy,
                                     intent: .signIn, authorizationInstructions: guide)
            .write(to: launcher, atomically: true, encoding: .utf8)
        let output = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [launcher.path], inherited: ["HOME": quotedHome.path, "EXPECTED_CLI_DIR": separate.directory.path],
            timeoutSeconds: 5, graceSeconds: 1, input: Data("fictional-code\n".utf8))
        require(output.status == 0 && output.text.contains(web) && output.text.contains(longCode)
                && output.text.hasSuffix("official-login-fixture"), "browser verification and terminal authorization stay distinct")
    }
    let attemptDiagDir = root.appendingPathComponent("Diagnostics", isDirectory: true)
    let attemptFail = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: attemptDiagDir, attemptID: "fixture-fail")
    let failLauncher = root.appendingPathComponent("launch-fail.command")
    try """
    #!/bin/sh
    [ "$1" = '--setting-sources' ] && [ -z "$2" ] && [ "$3" = '--debug-file' ] || exit 21
    [ "$#" = 7 ] && [ "$5 $6 $7" = 'auth login --claudeai' ] || exit 22
    [ -f "$4" ] && [ ! -s "$4" ] || exit 23
    printf '2026-12-08 [ERROR] oauth_callback_authorize_error\\n' > "$4"
    exit 1
    """.write(to: fakeCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                authorizationInstructions: directions, attempt: attemptFail, english: false)
        .write(to: failLauncher, atomically: true, encoding: .utf8)
    let failedSignIn = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
        arguments: [failLauncher.path], inherited: ["HOME": quotedHome.path], timeoutSeconds: 5, graceSeconds: 1)
    require(failedSignIn.status == 1 && failedSignIn.text.contains("无痕窗口") && failedSignIn.text.contains("回到 Claude Switcher"),
            "failed sign-in diagnoses cause, points back to Switcher for gated retry, and exits cleanly")
    require(!FileManager.default.fileExists(atPath: attemptFail.rawLog.path)
                && !FileManager.default.fileExists(atPath: failLauncher.path),
            "trap immediately removes both raw debug log and .command launcher on failure")
    require(CLILoginDiagnostics.readAttemptResult(from: attemptFail.resultFile) == .browserAuthorizationCanceled,
            "Switcher reads only the fixed enum failure code from the per-attempt result file")
    CLILoginDiagnostics.cleanupAttemptFiles(attemptFail)
    // A launcher whose attempt was called back stops before the official sign-in.
    let calledBack = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: attemptDiagDir, attemptID: "fixture-called-back")
    let ranMarker = root.appendingPathComponent("called-back-cli-ran")
    try "#!/bin/sh\n: > '\(ranMarker.path)'\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                authorizationInstructions: directions, attempt: calledBack, english: false)
        .write(to: failLauncher, atomically: true, encoding: .utf8)
    CLILoginDiagnostics.cleanupAttemptFiles(calledBack)
    let stopped = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
        arguments: [failLauncher.path], inherited: ["HOME": quotedHome.path], timeoutSeconds: 5, graceSeconds: 1)
    require(stopped.status == 78 && !FileManager.default.fileExists(atPath: ranMarker.path)
                && !FileManager.default.fileExists(atPath: failLauncher.path),
            "a called-back launcher never runs the official sign-in")
    // An automatic launcher checks the desktop login and the official CLI again, however late it runs.
    let pinnedSupport = root.appendingPathComponent("desktop support'fixture")
    let pinnedConfig = pinnedSupport.appendingPathComponent("Claude/config.json")
    for name in ["Claude", "Claude-3p"] {
        try FileManager.default.createDirectory(at: pinnedSupport.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let pinnedSettings = [root.appendingPathComponent("pinned settings.json"), root.appendingPathComponent("pinned-absent.json")]
    try "{\"theme\":\"dark\"}".write(to: pinnedSettings[0], atomically: true, encoding: .utf8)
    let pin = try CLITerminalLaunch.DesktopLoginPin(support: pinnedSupport, revision: desktopTokenDigest("djEwfixture+/=="), settingsFiles: pinnedSettings)
    // The terminal's own directory counts too, both when the window is prepared and while it is queued.
    let ownFiles = CLITerminalLaunch.DesktopLoginPin.settingsFiles(for: separate, home: quotedHome).map(\.path)
    require(["settings.json", "settings.local.json"].allSatisfy { ownFiles.contains(separate.directory.appendingPathComponent($0).path) }
            && ownFiles.contains(quotedHome.appendingPathComponent(".claude/settings.json").path)
            && ownFiles.contains(AuthenticationConfiguration.managedSettingsFile.path) && Set(ownFiles).count == ownFiles.count,
            "an automatic launcher pins the shared, managed and own-directory settings")
    let blockedSettings = root.appendingPathComponent("blocked settings.json")
    for (document, allowed) in [("{\"theme\":\"dark\"}", true), ("{\"apiKeyHelper\":\"/fixture/helper\"}", false), ("{broken", false)] {
        try document.write(to: blockedSettings, atomically: true, encoding: .utf8)
        let prepared = try? CLITerminalLaunch.DesktopLoginPin(support: pinnedSupport, revision: "fixture", settingsFiles: [blockedSettings])
        require((prepared != nil) == allowed, "a window is prepared only while the pinned settings allow a subscription sign-in")
        guard !allowed else { continue }
        // Retrying cannot change what the settings say, so this must not look like a busy status read.
        var refusalLaunches = 0
        let refusedContext = CLIConnectionContext(profile: "Personal", identity: separate.identity)
        let refused = CLIConnectionController(operations: CLIConnectionOperations(context: { refusedContext }, load: { _ in nil },
            save: { _ in }, make: { _, _ in separate }, access: { CLIConnectionAccess(status: { _ in .notLoggedIn }, launch: { _, _ in
                _ = try CLITerminalLaunch.DesktopLoginPin(support: pinnedSupport, revision: "fixture", settingsFiles: [blockedSettings])
                refusalLaunches += 1 }) }))
        await refused.continueDesktopSignIn(.isolated, for: refusedContext)
        require(refused.phase == .failed && refused.detail != nil && refusalLaunches == 0 && refused.startedAutomaticSignIn == nil,
                "settings that rule out a subscription end the automatic request instead of being retried")
    }
    let empty = "{\n  \"loggedIn\": false,\n  \"authMethod\": \"none\"\n}", kept: String? = "djEwfixture+/=="
    let sub = "{\"deploymentMode\":\"1p\"}", api = "{\"deploymentMode\":\"3p\"}"
    let guardedCases: [(String, String?, [String?], Bool)] = [
        (empty, kept, [nil, nil], true), (empty, kept, ["{\"theme\":\"dark\"}", sub], true), (empty, kept, [sub, nil], true),
        (empty, kept, [api, nil], false), (empty, kept, [sub, api], false), (empty, kept, ["{broken", nil], false),
        ("{\"loggedIn\":true,\"authMethod\":\"claude.ai\"}", kept, [nil, nil], false),
        ("{\"loggedIn\":false,\"authMethod\":\"api_key\"}", kept, [nil, nil], false), ("", kept, [nil, nil], false),
        (empty, "djEwanother-login", [nil, nil], false), (empty, nil, [nil, nil], false)]
    for (index, item) in guardedCases.enumerated() {
        let (state, desktopToken, modes, goesOn) = item
        for (name, mode) in zip(["Claude", "Claude-3p"], modes) {
            let file = pinnedSupport.appendingPathComponent(name + "/claude_desktop_config.json")
            try? FileManager.default.removeItem(at: file)
            if let mode { try mode.write(to: file, atomically: true, encoding: .utf8) }
        }
        let inspected = DesktopModeInspector.read(support: pinnedSupport) == .subscription
        require(inspected || !goesOn, "fixture: the launcher is never looser than the app about the desktop mode (\(index))")
        try? FileManager.default.removeItem(at: ranMarker); try? FileManager.default.removeItem(at: pinnedConfig)
        if let desktopToken { try CLIJSON.encode(["oauth:tokenCacheV2": desktopToken]).write(to: pinnedConfig) }
        let guarded = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: attemptDiagDir, attemptID: "fixture-guarded-\(index)")
        try """
        #!/bin/sh
        case "$*" in
          *"auth status --json") printf '%s' '\(state)'; [ ! -e '\(guarded.rawLog.path)' ] || exit 24; exit 1 ;;
          *"auth login --claudeai") : > '\(ranMarker.path)'; exit 0 ;;
          *) exit 25 ;;
        esac
        """.write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
        try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                    authorizationInstructions: directions, attempt: guarded, english: false, desktopLogin: pin)
            .write(to: failLauncher, atomically: true, encoding: .utf8)
        let run = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [failLauncher.path], inherited: ["HOME": quotedHome.path], timeoutSeconds: 5, graceSeconds: 1)
        require(FileManager.default.fileExists(atPath: ranMarker.path) == goesOn && run.status == (goesOn ? 0 : 78),
                "an automatic launcher signs in only for the same desktop login and an empty directory (\(index))")
        CLILoginDiagnostics.cleanupAttemptFiles(guarded)
    }
    // Changes made while the official status query is still running are seen as well.
    let modeFile = pinnedSupport.appendingPathComponent("Claude-3p/claude_desktop_config.json").path
    for (index, change) in [":", "printf '%s' '\(api)' > \"$MODE\"", "printf '{}' > '\(pinnedSettings[0].path)'",
                            "printf '{}' > '\(pinnedSettings[1].path)'", "rm '\(pinnedSettings[0].path)'"].enumerated() {
        try? FileManager.default.removeItem(at: ranMarker); try? FileManager.default.removeItem(atPath: modeFile)
        try? FileManager.default.removeItem(at: pinnedSettings[1])
        try "{\"theme\":\"dark\"}".write(to: pinnedSettings[0], atomically: true, encoding: .utf8)
        try CLIJSON.encode(["oauth:tokenCacheV2": "djEwfixture+/=="]).write(to: pinnedConfig)
        let slow = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: attemptDiagDir, attemptID: "fixture-slow-\(index)")
        try """
        #!/bin/sh
        MODE="\(modeFile)"
        case "$*" in
          *"auth status --json") \(change); printf '%s' '\(empty)'; exit 1 ;;
          *"auth login --claudeai") : > '\(ranMarker.path)'; exit 0 ;;
        esac
        """.write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
        try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                    authorizationInstructions: directions, attempt: slow, english: false, desktopLogin: pin)
            .write(to: failLauncher, atomically: true, encoding: .utf8)
        let run = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: [failLauncher.path], inherited: ["HOME": quotedHome.path], timeoutSeconds: 5, graceSeconds: 1)
        require(FileManager.default.fileExists(atPath: ranMarker.path) == (index == 0) && run.status == (index == 0 ? 0 : 78),
                "a change during the status query stops the automatic launcher (\(index))")
        CLILoginDiagnostics.cleanupAttemptFiles(slow)
    }
    // On success, both raw debug log, result file, and launcher script are cleaned up.
    let attemptOk = try CLILoginDiagnostics.createExclusiveAttemptFiles(in: attemptDiagDir, attemptID: "fixture-ok")
    let okLauncher = root.appendingPathComponent("launch-ok.command")
    try "#!/bin/sh\nexit 0\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                authorizationInstructions: directions, attempt: attemptOk, english: true)
        .write(to: okLauncher, atomically: true, encoding: .utf8)
    let okSignIn = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
        arguments: [okLauncher.path], inherited: ["HOME": quotedHome.path], timeoutSeconds: 5, graceSeconds: 1)
    require(okSignIn.status == 0 && !FileManager.default.fileExists(atPath: attemptOk.rawLog.path)
                && !FileManager.default.fileExists(atPath: attemptOk.resultFile.path)
                && !FileManager.default.fileExists(atPath: okLauncher.path),
            "successful sign-in cleans up raw log, result file, and launcher script")
    // Self-delete launcher works even when diagnostic attempt files are unavailable (attempt == nil).
    let noDiagLauncher = root.appendingPathComponent("launch-nodiag.command")
    try "#!/bin/sh\nexit 1\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
    try CLITerminalLaunch.script(binding: separate, executable: fakeCLI, home: quotedHome, proxy: proxy, intent: .signIn,
                                authorizationInstructions: directions, attempt: nil, english: true, selfDeleteLauncher: true)
        .write(to: noDiagLauncher, atomically: true, encoding: .utf8)
    let noDiagRun = try await BoundedCLICommand.run(home: quotedHome, executable: URL(fileURLWithPath: "/bin/zsh"),
        arguments: [noDiagLauncher.path], inherited: ["HOME": quotedHome.path], timeoutSeconds: 5, graceSeconds: 1)
    require(noDiagRun.status == 1 && !FileManager.default.fileExists(atPath: noDiagLauncher.path)
                && noDiagRun.text.contains("Return to Claude Switcher to retry"),
            "self-delete trap removes .command launcher even when diagnostics are disabled")
    // Isolated directory with stale wrong-account metadata when signed out must allow sign-in,
    // surface per-attempt FailureReason on failed confirm, enforce pinned context & auth-type checks,
    // and never save/publish a binding while the directory still reports a different account.
    var isoStatus: CLIBindingStatus = .notLoggedIn
    var isoOtherAuth = false
    var isoLaunches: [CLITerminalIntent] = []
    var isoCleared = 0
    var isoSaves = 0
    var isoStoredBinding: CLIBinding? = nil
    var isoDiagnostic: CLILoginDiagnostics.FailureReason? = .browserAuthorizationCanceled
    var isoFocuses = 0
    let isoExpected = CLIConnectionContext(profile: "Personal", identity: identity)
    let isoOtherContext = CLIConnectionContext(profile: "Design", identity: other)
    let isoOps = CLIConnectionOperations(
        context: { isoExpected },
        load: { _ in isoStoredBinding },
        save: { isoStoredBinding = $0; isoSaves += 1 },
        make: { _, _ in separate },
        access: { CLIConnectionAccess(status: { _ in
            if isoOtherAuth { throw CLITerminalFailure.otherAuthentication }
            return isoStatus
        }, launch: { _, intent in isoLaunches.append(intent) }) },
        focusAuthorizationTerminal: { isoFocuses += 1; return true },
        localRecord: { _, _ in .differentAccount },
        lastLoginDiagnostic: { isoDiagnostic },
        clearSignInAttempt: { isoCleared += 1 },
        mismatchDetail: { _, _ in "fixture actual b@example.invalid != a@example.invalid" }
    )
    // The automatic path decides on the last official status, not on the one that triggered it.
    let automatic = CLIConnectionController(operations: isoOps)
    isoStatus = .different
    await automatic.continueDesktopSignIn(.isolated, for: isoExpected)
    require(automatic.phase == .mismatched && isoLaunches.isEmpty && isoSaves == 0,
            "automatic sign-in never replaces another account that signed in meanwhile")
    automatic.didObserveSignedOut(in: root.appendingPathComponent("another-directory"))
    require(automatic.phase == .mismatched, "a signed-out report from another directory keeps the real conflict")
    automatic.didObserveSignedOut(in: separate.directory)
    require(automatic.phase == .unconfirmed && automatic.detail == nil, "a later signed-out report ends the old mismatch")
    isoStatus = .matched
    await automatic.continueDesktopSignIn(.isolated, for: isoExpected)
    require(automatic.phase == .unconfirmed && isoLaunches.isEmpty, "automatic sign-in never opens a session for a finished login")
    isoStatus = .notLoggedIn
    let busyRead = CLIConnectionController(operations: CLIConnectionOperations(context: { isoExpected }, load: { _ in nil },
        save: { _ in }, make: { _, _ in separate }, access: { CLIConnectionAccess(status: { _ in
            throw CLITerminalFailure.statusUnconfirmed }, launch: { _, _ in isoLaunches.append(.signIn) }) }))
    await busyRead.continueDesktopSignIn(.isolated, for: isoExpected)
    require(busyRead.phase == .unconfirmed && isoLaunches.isEmpty, "a busy or timed-out status read is retried later, not reported as a failure")
    var movedContext = isoExpected, movedClears = 0, movedReleases = 0, launcherRan = false, leavingFails = false
    let leaving = CLIConnectionController(operations: CLIConnectionOperations(context: { movedContext }, load: { _ in nil },
        save: { _ in }, make: { _, _ in separate }, access: { CLIConnectionAccess(status: { _ in
            if leavingFails { throw CLITerminalFailure.statusUnconfirmed }
            return .notLoggedIn }, launch: { _, _ in }) },
        clearSignInAttempt: { movedClears += 1 }, releaseSignInAttempt: { movedReleases += 1 },
        signInStarted: { launcherRan }))
    await leaving.continueDesktopSignIn(.isolated, for: isoExpected)
    require(leaving.phase == .waitingForLogin && leaving.startedAutomaticSignIn == nil,
            "a launcher that has not run the official sign-in does not use up the automatic offer")
    movedClears = 0
    leaving.recallUnstartedSignIn()
    require(leaving.phase == .unconfirmed && movedClears == 1 && !leaving.signInIsAutomatic,
            "a switch calls back an unstarted window before the desktop moves")
    await leaving.continueDesktopSignIn(.isolated, for: isoExpected)
    leavingFails = true
    await leaving.confirmLogin()
    require(leaving.phase == .failed, "fixture: a check fails while the automatic window is still queued")
    launcherRan = true
    require(leaving.startedAutomaticSignIn == identity.accountID, "a page that opened after a failed check still counts")
    try leaving.confirmObservedLogin(CLIBinding(identity: separate.identity, choice: .isolated, directory: root.appendingPathComponent("elsewhere")))
    require(leaving.startedAutomaticSignIn == identity.accountID, "a login in another directory does not settle this one")
    movedClears = 0
    try leaving.confirmObservedLogin(separate)
    require(leaving.startedAutomaticSignIn == nil && !leaving.signInIsAutomatic && movedClears == 1,
            "a login confirmed in the background after a failed check never uses up a later offer")
    require(leaving.phase == .matched && leaving.detail == nil && leaving.failureTitle == nil && leaving.checkedAt != nil,
            "a login confirmed in the background replaces the failed check on screen")
    // The user may close that failure, or have picked another account first, before signing in.
    var lateStatus: CLIBindingStatus? = .notLoggedIn, lateStarted = true, lateClears = 0, lateSaves = 0
    var lateLaunch: Error?
    let late = CLIConnectionController(operations: CLIConnectionOperations(context: { isoExpected }, load: { _ in nil },
        save: { _ in lateSaves += 1 }, make: { _, _ in separate }, access: { CLIConnectionAccess(status: { _ in
            guard let lateStatus else { throw CLITerminalFailure.statusTimedOut }
            return lateStatus }, launch: { _, _ in if let lateLaunch { throw lateLaunch } }) },
        clearSignInAttempt: { lateClears += 1; lateStarted = true }, signInStarted: { lateStarted }))
    for (result, dismissed) in [(CLIBindingStatus?.none, true), (.unconfirmed, false), (.different, false)] {
        lateStatus = .notLoggedIn
        late.resetChoice()
        await late.continueDesktopSignIn(.isolated, for: isoExpected)
        lateStatus = result
        await late.confirmLogin()
        if dismissed { late.dismissFailure() }
        require(late.phase == (result == .different ? .mismatched : .unconfirmed) && late.signInIsAutomatic,
                "fixture: the automatic sign-in is still open after an unfinished check")
        lateClears = 0; lateSaves = 0
        try late.confirmObservedLogin(separate)
        require(late.phase == .matched && late.startedAutomaticSignIn == nil && lateClears == 1 && lateSaves == (dismissed ? 1 : 0),
                "a later background confirmation settles the automatic sign-in and its old receipt")
    }
    lateStatus = .notLoggedIn; lateLaunch = CLITerminalFailure.otherAuthentication
    late.resetChoice()
    await late.continueDesktopSignIn(.isolated, for: isoExpected)
    require(late.phase == .failed && !late.signInIsAutomatic, "settings that rule out a subscription end the automatic sign-in")
    try late.confirmObservedLogin(separate)
    require(late.phase == .matched && late.detail == nil, "an automatic failure leaves the screen once that terminal is signed in")
    late.resetChoice(); lateStatus = nil
    await late.choose(.isolated)
    require(late.phase == .failed, "fixture: the user's own check fails")
    try late.confirmObservedLogin(separate)
    require(late.phase == .failed, "a background confirmation never hides the failure of the user's own click")
    leaving.resetChoice(); launcherRan = false; leavingFails = false
    await leaving.continueDesktopSignIn(.isolated, for: isoExpected)
    leavingFails = true
    await leaving.confirmLogin()
    require(leaving.phase == .failed, "fixture: the check fails again for the next queued window")
    movedClears = 0; leavingFails = false
    leaving.recallUnstartedSignIn()
    require(leaving.phase == .unconfirmed && movedClears == 1 && !leaving.signInIsAutomatic,
            "a failed check does not shield a queued window from being called back")
    await leaving.continueDesktopSignIn(.isolated, for: isoExpected)
    movedClears = 0; movedContext = isoOtherContext
    leaving.contextDidChange()
    require(movedClears == 1 && movedReleases == 0, "switching away calls back a launcher that has not run yet")
    movedContext = isoExpected
    await leaving.continueDesktopSignIn(.isolated, for: isoExpected)
    launcherRan = true
    require(leaving.startedAutomaticSignIn == identity.accountID, "a started official sign-in uses the offer of its own account")
    movedClears = 0
    leaving.recallUnstartedSignIn()
    require(leaving.phase == .waitingForLogin && movedClears == 0, "a running automatic sign-in is not called back")
    movedContext = isoOtherContext
    leaving.contextDidChange()
    require(movedClears == 0 && movedReleases == 1 && !leaving.signInIsAutomatic && leaving.startedAutomaticSignIn == nil, "switching away leaves a running automatic sign-in its files")
    await automatic.continueDesktopSignIn(.isolated, for: isoOtherContext)
    require(isoLaunches.isEmpty, "automatic sign-in for a replaced account does nothing")
    await automatic.continueDesktopSignIn(.isolated, for: isoExpected)
    require(automatic.phase == .waitingForLogin && automatic.signInIsAutomatic && isoLaunches == [.signIn] && isoSaves == 0,
            "automatic sign-in opens one official page and saves nothing before verification")
    isoStatus = .matched
    await automatic.confirmLogin()
    require(automatic.phase == .matched && !automatic.signInIsAutomatic && automatic.startedAutomaticSignIn == nil,
            "a finished automatic login can never use up a later offer")
    automatic.resetChoice(); isoStatus = .notLoggedIn; isoLaunches = []; isoSaves = 0; isoStoredBinding = nil
    await automatic.continueDesktopSignIn(.isolated, for: isoExpected)
    await automatic.retryWaitingSignIn()
    require(automatic.phase == .waitingForLogin && !automatic.signInIsAutomatic, "a retry click makes the sign-in the user's own")
    isoStatus = .notLoggedIn; isoLaunches = []; isoCleared = 0
    let isoRecovery = CLIConnectionController(operations: isoOps)
    // Unbound isolated directory currently reporting .different must NOT save/publish binding before .matched
    isoStatus = .different
    await isoRecovery.reSignInIsolated(for: isoOtherContext)
    require(isoLaunches.isEmpty && isoSaves == 0,
            "reSignInIsolated ignores stale click when active account differs from clicked context")
    isoOtherAuth = true
    await isoRecovery.reSignInIsolated(for: isoExpected)
    require(isoRecovery.phase == .failed && isoRecovery.failureTitle == "cli.otherAuthentication" && isoLaunches.isEmpty,
            "reSignInIsolated re-verifies auth type and refuses non-subscription authentication")
    isoOtherAuth = false
    await isoRecovery.reSignInIsolated(for: isoExpected, replacing: false)
    require(isoRecovery.phase == .mismatched && isoLaunches.isEmpty && isoRecovery.detail?.contains("b@example.invalid") == true,
            "an ordinary sign-in click stops at another account's login and shows it")
    isoStatus = .notLoggedIn
    await isoRecovery.reSignInIsolated(for: isoExpected, replacing: false)
    require(isoRecovery.phase == .waitingForLogin && isoLaunches == [.signIn], "an ordinary sign-in click fills an empty terminal")
    isoStatus = .different
    await isoRecovery.retryWaitingSignIn()
    require(isoRecovery.phase == .mismatched && isoLaunches == [.signIn], "retrying an ordinary sign-in still never replaces another account")
    isoLaunches = []
    await isoRecovery.reSignInIsolated(for: isoExpected)
    require(isoLaunches == [.signIn], "an explicit re-sign-in may replace the other account")
    isoRecovery.cancelWaiting(); isoStatus = .notLoggedIn; isoLaunches = []
    await isoRecovery.choose(.isolated)
    isoStatus = .different
    await isoRecovery.retryWaitingSignIn()
    require(isoRecovery.phase == .mismatched && isoLaunches == [.signIn],
            "an earlier re-sign-in lends no permission to replace to a later ordinary one")
    isoLaunches = []
    await isoRecovery.reSignInIsolated(for: isoExpected)
    require(isoRecovery.phase == .waitingForLogin && isoLaunches == [.signIn] && isoSaves == 0 && isoStoredBinding == nil,
            "reSignInIsolated defers saving/publishing an unbound isolated directory while status is still .different")
    isoRecovery.returnToAuthorizationTerminal()
    require(isoFocuses == 1, "returnToAuthorizationTerminal works while an isolated binding is pending confirmation")
    // Confirming while still .different preserves the failure reason alongside mismatch detail
    await isoRecovery.confirmLogin()
    require(isoRecovery.phase == .mismatched && isoRecovery.lastFailureReason == .browserAuthorizationCanceled
                && isoRecovery.detail?.contains("b@example.invalid") == true && isoCleared >= 1,
            "confirmLogin surfaces mismatch detail and preserves prior failure diagnosis on failed re-sign-in")
    // Once status becomes .matched, confirmLogin saves and commits the deferred binding
    isoStatus = .matched
    isoDiagnostic = nil
    await isoRecovery.confirmLogin()
    require(isoRecovery.phase == .matched && isoSaves == 1 && isoStoredBinding == separate,
            "confirmLogin commits deferred isolated binding only after live status matches")
    // Signed-out isolated directory with stale wrong-account metadata still launches sign-in
    isoStatus = .notLoggedIn
    isoDiagnostic = .browserAuthorizationCanceled
    await isoRecovery.choose(.isolated)
    require(isoRecovery.phase == .waitingForLogin && isoLaunches == [.signIn, .signIn],
            "signed-out isolated directory with stale wrong-account metadata still launches sign-in")
    await isoRecovery.confirmLogin()
    require(isoRecovery.phase == .waitingForLogin && isoRecovery.lastFailureReason == .browserAuthorizationCanceled,
            "confirmLogin exposes typed FailureReason for dynamic localization and failure-only retry")
    let cacheTime = Date().addingTimeInterval(-60)
    func usageDocument(for owner: CLIIdentity, used: Double) throws -> Data {
        try CLIJSON.encode(["oauthAccount": ["accountUuid": owner.accountID!, "organizationUuid": owner.organizationID!],
            "cachedUsageUtilization": ["accountUuid": owner.accountID!, "fetchedAtMs": cacheTime.timeIntervalSince1970 * 1000,
                "utilization": ["five_hour": ["utilization": used]]]])
    }
    let cacheDirectory = try CLIBinding.directory(for: .isolated, identity: identity, home: quotedHome)
    try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    let isolatedDocument = cacheDirectory.appendingPathComponent(".claude.json")
    let defaultDocument = quotedHome.appendingPathComponent(".claude.json")
    let accountAUsage = try usageDocument(for: identity, used: 17)
    let accountBUsage = try usageDocument(for: other, used: 81)
    try accountAUsage.write(to: isolatedDocument); try accountBUsage.write(to: defaultDocument)
    let sessionSentinel = cacheDirectory.appendingPathComponent("history.jsonl")
    try Data("fictional history must stay".utf8).write(to: sessionSentinel)
    let isolatedCacheBinding = CLIBinding(identity: identity, choice: .isolated, directory: cacheDirectory)
    let accountASample = try await OfficialCLIUsageReader.readBoundCache(home: quotedHome, binding: isolatedCacheBinding, expected: identity)
    require(accountASample?.identity.samePrincipal(as: identity) == true && accountASample?.session?.used == 17,
            "account A's separate cache is read instead of account B's default cache")
    require(abs(accountASample!.fetchedAt.timeIntervalSince(cacheTime)) < 0.001,
            "reading an associated cache retains the official sampling time")
    let accountBBinding = CLIBinding(identity: other, choice: .defaultLogin, directory: quotedHome.appendingPathComponent(".claude"))
    let accountBSample = try await OfficialCLIUsageReader.readBoundCache(home: quotedHome, binding: accountBBinding, expected: other)
    require(accountBSample?.session?.used == 81, "the existing default cache remains independently available")
    try accountBUsage.write(to: isolatedDocument)
    let rejectedSample = try await OfficialCLIUsageReader.readBoundCache(home: quotedHome, binding: isolatedCacheBinding, expected: identity)
    require(rejectedSample == nil, "another identity inside a selected directory cannot be adopted as account A's usage")
    let defaultAfterRead = try Data(contentsOf: defaultDocument)
    let historyAfterRead = try String(contentsOf: sessionSentinel)
    require(defaultAfterRead == accountBUsage && historyAfterRead == "fictional history must stay",
            "associated usage reads do not modify the default account record or session history")
    let updatingStore = Store(demo: true)
    updatingStore.currentCLIRecoveryRunning = true
    require(ApplicationInstall.hasActiveWork(updatingStore), "installation waits for an in-flight login operation")
    updatingStore.currentCLIRecoveryRunning = false; updatingStore.automaticRefreshInProgress = true
    require(ApplicationInstall.hasActiveWork(updatingStore), "installation waits for the existing automatic refresh to settle")
    updatingStore.automaticRefreshInProgress = false; updatingStore.updating = true
    let originalStatus = updatingStore.cliStatus
    await updatingStore.verifyDefaultCLI()
    require(updatingStore.busy == nil && updatingStore.cliStatus == originalStatus,
            "manual verification cannot start another login check during installation")
    return checks
}
