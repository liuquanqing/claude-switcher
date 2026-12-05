import Foundation
import AppKit
import Security
import LocalAuthentication
import SwitcherCore

@MainActor private final class CurrentFixtureIO: CLICredentialIO {
    let home: URL
    var backups: [String:Data] = [:]
    var liveWrites = 0
    var denyCredentialRead = false
    var credentialReadCount = 0
    init(home: URL) { self.home = home }
    func readCredentials() throws -> Data? {
        credentialReadCount += 1
        if denyCredentialRead { throw CLIInteractionRequired() }
        return try Data(contentsOf: home.appendingPathComponent(".claude/.credentials.json"))
    }
    func readIdentityDocument() throws -> Data? { try Data(contentsOf: home.appendingPathComponent(".claude.json")) }
    func writeCredentials(_ data: Data?) throws { liveWrites += 1; throw SafetyError("fixture must not write live credentials") }
    func writeIdentityDocument(_ data: Data?) throws { liveWrites += 1; throw SafetyError("fixture must not write identity") }
    func readBackup(_ profile: String) throws -> Data? { backups[profile] }
    func writeBackup(_ profile: String, data: Data) throws { backups[profile] = data }
    func readMarker() throws -> String? { "Personal" }
    func writeMarker(_ value: String?) throws { liveWrites += 1; throw SafetyError("fixture must not write marker") }
}

@MainActor func currentCLIRecoveryChecks() async throws -> Int {
    var checks=0
    func require(_ condition: Bool, _ message: String) { precondition(condition,message);checks += 1 }
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("current-cli-fixture-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    defer {try? FileManager.default.removeItem(at:root)}
    let home=root.appendingPathComponent("home"),cli=home.appendingPathComponent(".local/bin/claude")
    try FileManager.default.createDirectory(at:cli.deletingLastPathComponent(),withIntermediateDirectories:true)
    try FileManager.default.createDirectory(at:home.appendingPathComponent(".claude"),withIntermediateDirectories:true)
    let code = #"""
    #!/bin/sh
    if [ "$1" = "--version" ]; then printf '2.1.314 (Claude Code)\n'; exit 0; fi
    [ "$1" = "-p" ] && [ "$2" = "ok" ] && [ "$3" = "--model" ] && [ "$4" = "haiku" ] && [ "$5" = "--max-turns" ] && [ "$6" = "1" ] || exit 90
    [ -z "$CLAUDE_CONFIG_DIR" ] && [ -z "$ANTHROPIC_API_KEY" ] && [ -z "$CLAUDE_CODE_OAUTH_TOKEN" ] && [ -z "$CLAUDE_CODE_OAUTH_REFRESH_TOKEN" ] || exit 91
    mode=$(/bin/cat "$HOME/scenario")
    printf 'called\n' >> "$HOME/calls"
    case "$mode" in
      success) /bin/cp "$HOME/new.json" "$HOME/.claude/.credentials.json"; printf 'Usage read complete\n'; exit 0 ;;
      login) printf 'Login expired · Please run /login\n' >&2; exit 1 ;;
      authorize) printf 'User interaction is not allowed\n' >&2; exit 1 ;;
      network) printf 'ECONNRESET request failed\n' >&2; exit 1 ;;
      unsupported) printf 'unknown option --permission-prompts\n' >&2; exit 1 ;;
      huge) exec /usr/bin/python3 -c 'import sys;sys.stdout.write("x"*300000+"\nLogin expired · Please run /login\n");sys.exit(1)' ;;
      timeout) exec /usr/bin/python3 -c 'import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);time.sleep(10)' ;;
    esac
    exit 92
    """#
    try Data(code.utf8).write(to:cli)
    try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:cli.path)
    let inherited=["ANTHROPIC_API_KEY":"fixture-key", "CLAUDE_CONFIG_DIR":"/fixture/other", "CLAUDE_CODE_OAUTH_TOKEN":"fixture-token",
                   "CLAUDE_CODE_OAUTH_REFRESH_TOKEN":"fixture-refresh", "CLAUDE_CODE_SIMPLE":"1", "HTTPS_PROXY":"http://127.0.0.1:19999"]
    let env=OfficialCLICurrentRenewal.environment(home:home,inherited:inherited)
    require(env["HOME"]==home.path && env["CLAUDE_CONFIG_DIR"]==nil,"current renewal must use the default native directory, not clone the current refresh token")
    require(env["ANTHROPIC_API_KEY"]==nil && env["CLAUDE_CODE_OAUTH_TOKEN"]==nil && env["CLAUDE_CODE_OAUTH_REFRESH_TOKEN"]==nil && env["CLAUDE_CODE_SIMPLE"]==nil,
            "ambient API and token overrides, and bare mode, cannot hijack native current-account recovery")
    require(env["HTTPS_PROXY"]==inherited["HTTPS_PROXY"],"the CLI's proxy environment must survive without changing system routing")
    require(OfficialCLICurrentRenewal.supportsVersion("2.1.314 (Claude Code)") && !OfficialCLICurrentRenewal.supportsVersion("2.1.210")
            && !OfficialCLICurrentRenewal.supportsVersion("unknown"),"native automatic recovery requires a compatible CLI generation with coordinated credential renewal")
    let outcomes:[(String,CLINativeRenewalOutcome)]=[("login",.loginRequired),("authorize",.authorizationRequired),("network",.temporaryFailure),("unsupported",.unsupported),("huge",.loginRequired)]
    for (scenario,expected) in outcomes {
        try scenario.write(to:home.appendingPathComponent("scenario"),atomically:true,encoding:.utf8)
        let result=try await OfficialCLICurrentRenewal.run(home:home,executable:cli,inherited:inherited,timeoutSeconds:10)
        require(result==expected,"bounded native output must classify the fixture without persisting or displaying secret text")
    }
    try "timeout".write(to:home.appendingPathComponent("scenario"),atomically:true,encoding:.utf8)
    let start=Date()
    let timedOut=try await OfficialCLICurrentRenewal.run(home:home,executable:cli,inherited:[:],timeoutSeconds:0.1,graceSeconds:0.1)
    require(timedOut == .timedOut && Date().timeIntervalSince(start)<5,"a stuck newly spawned CLI is bounded without waiting on existing terminal tasks")
    let fixtureNow=Date(timeIntervalSince1970:1_800_000_000)
    let store=Store(demo:true);let identity=store.active!.snapshot!.identity
    store.setBackgroundCLIRenewalPermission(true)
    func data(token:String,seconds:Double) throws -> Data {
        try CLIJSON.encode(["claudeAiOauth":["accessToken":token,"refreshToken":"fake-refresh-"+token,
            "expiresAt":fixtureNow.addingTimeInterval(seconds).timeIntervalSince1970*1000]])
    }
    let old=try data(token:"fixture-old",seconds:-60),new=try data(token:"fixture-new",seconds:3600)
    try old.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    try new.write(to:home.appendingPathComponent("new.json"))
    try CLIJSON.encode(["oauthAccount":["accountUuid":identity.accountID!,"organizationUuid":identity.organizationID!,"emailAddress":identity.email!]])
        .write(to:home.appendingPathComponent(".claude.json"))
    let io=CurrentFixtureIO(home:home);let guardBefore=store.protection.lastDecision;let countBefore=store.profiles.count
    try "success".write(to:home.appendingPathComponent("scenario"),atomically:true,encoding:.utf8)
    let result=await store.recoverCurrentCLI(io:io,context:{true},gate:{true},native:{
        try await OfficialCLICurrentRenewal.run(home:home,executable:cli,inherited:[:])
    },verify:{_ in identity},now:fixtureNow)
    require(result == .renewed && store.cliStatus == .matched && store.cliStatusCheckedAt==fixtureNow,"candidate Store and fake native CLI complete current-account recovery together")
    require(io.liveWrites==0 && store.current=="Personal" && store.profiles.count==countBefore && store.protection.lastDecision==guardBefore,
            "Store never writes live credentials, moves accounts, changes guard policy or touches sessions")
    require(try CLIBackup(data:io.backups["Personal"]!).trustedIdentity()==identity,"only the new verified current login is saved to our backup")
    let backupStore = Store(demo: true)
    let backupIO = CurrentFixtureIO(home: home)
    let beforeBackup = try Data(contentsOf: home.appendingPathComponent(".claude/.credentials.json"))
    try await backupStore.backupCurrentDefaultCLI(manual: true, io: backupIO, gate: { true },
        verify: { _ in identity }, context: { true })
    require(try CLIBackup(data: backupIO.backups["Personal"]!).login
        == CLIOwnedLogin(credentials: beforeBackup, identityDocument: Data(contentsOf: home.appendingPathComponent(".claude.json"))),
        "the login/refresh backup entry saves a fresh already-valid credential without requesting native renewal")
    require(backupIO.liveWrites == 0 && !backupStore.currentCLIRecoveryRunning,
            "the production backup entry only writes its backup and releases its operation slot")
    let watcher = Store(demo: true)
    watcher.cliObservedIdentity = identity
    watcher.cliProfile = watcher.current
    watcher.cliStatus = .unverified
    var watcherCalls = 0
    let watcherIO = CurrentFixtureIO(home: home)
    func snapshot() async throws {
        watcherCalls += 1
        try await watcher.backupCurrentDefaultCLI(manual: false, io: watcherIO, context: { true })
    }
    await watcher.maintainCurrentCLIBackup(now: fixtureNow, operation: snapshot)
    require(watcherCalls == 1 && watcherIO.backups["Personal"] != nil,
            "a cold-start local identity record can bootstrap a backup without online status verification")
    await watcher.maintainCurrentCLIBackup(now: fixtureNow.addingTimeInterval(15), operation: snapshot)
    require(watcherCalls == 1, "the passive backup watcher is bounded to once per minute")
    try data(token: "fixture-officially-rotated", seconds: 7200).write(to: home.appendingPathComponent(".claude/.credentials.json"))
    await watcher.maintainCurrentCLIBackup(now: fixtureNow.addingTimeInterval(61), operation: snapshot)
    let watchedLogin = try CLIOwnedLogin(credentials: watcherIO.readCredentials(), identityDocument: watcherIO.readIdentityDocument())
    let watchedBackup = try CLIBackup(data: watcherIO.backups["Personal"]!).login
    require(watcherCalls == 2 && watchedBackup == watchedLogin && watcherIO.liveWrites == 0,
            "an official CLI token rotation is backed up on the next eligible watcher tick without native renewal")
    watcher.currentCLIBackupAttemptAt = nil
    await watcher.maintainCurrentCLIBackup(now: fixtureNow.addingTimeInterval(122), operation: { throw CLIInteractionRequired() })
    require(watcher.currentCLIBackupPending?.name == "Personal" && watcher.displayedCLIBackupNotice == nil && watcher.banner == nil,
            "a background permission failure stays pending without reopening the warning")
    let unrelated = "fixture unrelated notice"
    watcher.banner = unrelated
    watcherIO.denyCredentialRead = true
    await watcher.refreshCurrentCLIBackup {
        try await watcher.backupCurrentDefaultCLI(manual: true, io: watcherIO, gate: { true },
            verify: { _ in identity }, context: { true })
    }
    require(watcher.displayedCLIBackupNotice == "CLI 备份需要 macOS 钥匙串授权。" && watcher.banner == unrelated,
            "manual refresh explains the precise failure without replacing another operation's notice")
    watcher.cliBackupNotice = nil
    await watcher.maintainCurrentCLIBackup(now: fixtureNow.addingTimeInterval(183), operation: { throw CLIInteractionRequired() })
    require(watcher.displayedCLIBackupNotice == nil && watcher.banner == unrelated,
            "a later background failure does not recreate a dismissed notice")
    watcherIO.denyCredentialRead = false
    var manualVerifications = 0
    watcherIO.backups["Personal"] = try CLIBackup.verifiedData(login: watchedLogin, identity: identity, now: fixtureNow)
    let staleVerifiedBackup = watcherIO.backups["Personal"]
    try CLIJSON.encode(["claudeAiOauth": ["accessToken": "fictional-expired",
        "refreshToken": "fictional-refresh", "expiresAt": 1]])
        .write(to: home.appendingPathComponent(".claude/.credentials.json"))
    await watcher.refreshCurrentCLIBackup {
        try await watcher.backupCurrentDefaultCLI(manual: true, io: watcherIO, gate: { true },
            verify: { _ in preconditionFailure("an expired credential cannot verify online") }, context: { true })
    }
    require(watcher.displayedCLIBackupNotice == "CLI 备份待更新，等待 Claude Code 续期。"
            && watcherIO.backups["Personal"] == staleVerifiedBackup,
            "expired credentials explain the dependency on native renewal and preserve the existing backup")
    try data(token: "fixture-latest", seconds: 10800).write(to: home.appendingPathComponent(".claude/.credentials.json"))
    await watcher.refreshCurrentCLIBackup {
        try await watcher.backupCurrentDefaultCLI(manual: true, io: watcherIO, gate: { true },
            verify: { _ in manualVerifications += 1; return identity }, context: { true })
    }
    let manuallySaved = try CLIBackup(data: watcherIO.backups["Personal"]!)
    require(manualVerifications == 1 && manuallySaved.login != watchedLogin
            && manuallySaved.verification != nil && watcherIO.liveWrites == 0,
            "manual refresh replaces a stale verified backup only after verifying the newer credential")
    require(watcher.currentCLIBackupPending == nil && watcher.displayedCLIBackupNotice == nil && watcher.banner == unrelated,
            "successful backup clears only its own state")
    let api = Store(demo: true, demoScope: .api)
    api.cliObservedIdentity = api.active?.snapshot?.identity
    api.cliProfile = api.current
    api.cliStatus = .reported
    api.cliBackupNotice = (.init(name: api.current, identity: api.cliObservedIdentity), "stale subscription notice")
    var apiAttempts = 0
    await api.maintainCurrentCLIBackup(now: fixtureNow, operation: { apiAttempts += 1 })
    await api.refreshCurrentCLIBackup(operation: { apiAttempts += 1 })
    require(apiAttempts == 0 && api.displayedCLIBackupNotice == nil,
            "API mode suppresses an existing subscription notice and skips both backup routes")
    let readsBeforeAPI = watcherIO.credentialReadCount
    do {
        try await api.backupCurrentDefaultCLI(manual: true, io: watcherIO, context: { true })
        preconditionFailure("API mode must reject direct subscription backup")
    } catch {}
    require(watcherIO.credentialReadCount == readsBeforeAPI, "API mode never reads default subscription credentials for backup")
    watcher.cliStatus = .needsLogin
    await watcher.maintainCurrentCLIBackup(now: fixtureNow.addingTimeInterval(244), operation: snapshot)
    require(watcherCalls == 2, "an explicit rejected login cannot silently replace a backup")
    try new.write(to: home.appendingPathComponent(".claude/.credentials.json"))
    let delayedRejectionStore = Store(demo: true)
    delayedRejectionStore.cliStatus = .reported
    let delayedIO = CurrentFixtureIO(home: home)
    let reorderedCredential = try data(token: "fixture-later-login", seconds: 7200)
    let delayed = await delayedRejectionStore.recoverCurrentCLI(io: delayedIO, context: { true }, gate: { true }, native: {
        preconditionFailure("a rejection for old credentials must not start another native login")
    }, verify: { _ in
        try reorderedCredential.write(to: home.appendingPathComponent(".claude/.credentials.json"))
        throw ProfileHTTPFailure(code: 401)
    }, now: fixtureNow)
    require(delayed == .contextChanged && delayedRejectionStore.cliStatus == .reported
            && delayedRejectionStore.banner == nil && delayedIO.backups.isEmpty && delayedIO.liveWrites == 0,
            "late HTTP rejection cannot change the current login or trigger repair after a newer login is saved")
    let demoRefusal=await store.recoverCurrentCLI(manual:true)
    require(demoRefusal == .unsupported,"demo mode refuses all production recovery adapters")
    let consentStore=Store(demo:true)
    require(consentStore.allowBackgroundCLIRenewal==false,"native background system-authorization consent is off until explicitly chosen")
    try old.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    let noConsent=await consentStore.recoverCurrentCLI(io:io,context:{true},gate:{true},native:{preconditionFailure("no consent must mean no native process")},verify:{_ in identity},now:fixtureNow)
    require(noConsent == .authorizationRequired && !consentStore.currentCLIRecoveryDidRunNative,
            "an expired login cannot start even a fixture native process without background consent")
    consentStore.setBackgroundCLIRenewalPermission(true)
    require(consentStore.allowBackgroundCLIRenewal,"the candidate supports explicitly enabling native automatic recovery without mutating real defaults in demo mode")
    let failedStore=Store(demo:true)
    failedStore.setBackgroundCLIRenewalPermission(true)
    try old.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    let failed=await failedStore.recoverCurrentCLI(io:io,context:{true},gate:{true},native:{.loginRequired},verify:{_ in identity},now:fixtureNow)
    require(failed == .needsLogin && failedStore.cliStatus == .needsLogin && failedStore.banner?.contains("/login")==true,
            "an explicit native login failure produces a clear official /login instruction")
    let failedChecked=failedStore.cliStatusCheckedAt
    var metadata=CLIStatusPresentation();metadata.identity=identity;metadata.profile="Personal";metadata.metadataOnly=true
    await failedStore.updateCLIStatus { metadata }
    require(failedStore.cliStatus == .needsLogin && failedStore.cliStatusCheckedAt==failedChecked,
            "the next local metadata tick must not hide a confirmed login failure")
    failedStore.banner=nil
    let paused=await failedStore.recoverCurrentCLI(io:io,context:{true},gate:{true},native:{preconditionFailure("no automatic retry loop")},verify:{_ in identity},now:fixtureNow.addingTimeInterval(600))
    require(paused == .needsLogin && failedStore.banner==nil,"dismissing the login notice does not make it reappear on every automatic check")
    try new.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    let healthy=await failedStore.recoverCurrentCLI(io:io,context:{true},gate:{true},native:{preconditionFailure("new native login must win")},verify:{_ in identity},now:fixtureNow.addingTimeInterval(661))
    require(healthy == .renewed && !failedStore.cliRecoveryNeedsAttention,"a real new login generation clears the paused failure and backs up that newer native login without restoring an old one")
    let coldStore=Store(demo:true)
    coldStore.profiles[0].snapshot=nil
    let coldResult=await coldStore.recoverCurrentCLI(manual:true,io:io,context:{true},gate:{true},native:{preconditionFailure("bootstrap first")},verify:{_ in identity},now:fixtureNow)
    require(coldResult == .notNeeded,"current recovery must not intercept an explicit first-install desktop identity bootstrap")
    let blockedReadback=Store(demo:true)
    blockedReadback.setBackgroundCLIRenewalPermission(true)
    try old.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    let authorizedLater=await blockedReadback.recoverCurrentCLI(io:io,context:{true},gate:{true},native:{
        try new.write(to:home.appendingPathComponent(".claude/.credentials.json"));io.denyCredentialRead=true;return .completed
    },verify:{_ in identity},now:fixtureNow)
    require(authorizedLater == .authorizationRequired && blockedReadback.currentCLIBackupPending != nil,
            "authorization blocking readback after native rotation keeps a pending backup, never spends the refresh token again")
    io.denyCredentialRead=false
    let finishedReadback=await blockedReadback.recoverCurrentCLI(manual:true,io:io,context:{true},gate:{true},native:{preconditionFailure("renewal already saved")},verify:{_ in identity},now:fixtureNow)
    require(finishedReadback == .renewed && blockedReadback.currentCLIBackupPending==nil,"explicit authorization can finish validation and backup without another native renewal")
    let unsupportedStore=Store(demo:true);var nativeChecks=0
    let unsupportedResult=await unsupportedStore.recoverCurrentCLI(manual:true,requestNativeCheck:true,io:io,context:{true},gate:{true},native:{nativeChecks += 1;return .unsupported},verify:{_ in identity},now:fixtureNow)
    require(unsupportedResult == .unsupported && unsupportedStore.currentCLIBackupPending==nil,
            "an unsupported native command with unchanged credentials cannot become a pending successful renewal")
    let supportedAgain=await unsupportedStore.recoverCurrentCLI(manual:true,requestNativeCheck:true,io:io,context:{true},gate:{true},native:{nativeChecks += 1;return .completed},verify:{_ in identity},now:fixtureNow)
    require(supportedAgain == .renewed && nativeChecks==2 && unsupportedStore.banner==nil,
            "a later explicit native success is remotely verified and backed up before clearing the obsolete unsupported notice")
    var wrote=false
    try KeychainWriteAccess.backup(service:switcherService,account:"fixture",data:Data("fake".utf8),allowInteraction:false,update:{query,_ in
        let q=query as NSDictionary
        require((q[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed==true,"automatic backup writes forbid authorization UI")
        return errSecItemNotFound
    },add:{query,_ in
        let q=query as NSDictionary
        require((q[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed==true,"automatic backup insertion also forbids authorization UI")
        wrote=true;return errSecSuccess
    })
    require(wrote,"the isolated keychain adapter writes only the fixture's own backup")
    var denied=false
    do {try KeychainWriteAccess.backup(service:"Claude Code-credentials",account:"fixture",data:Data(),allowInteraction:false,update:{_,_ in preconditionFailure("never write native OAuth")},add:{_,_ in preconditionFailure("never add native OAuth")})}
    catch {denied=true}
    require(denied,"current recovery's keychain writer refuses every native credential service")
    require(OfficialCLICurrentRenewal.classify(status:1,text:"401 from a provider") == .temporaryFailure,
            "HTTP 401 alone is not proof that a refresh token was revoked")
    failedStore.publishCurrentCLIRecovery(.needsLogin,profile:"Personal",identity:identity,now:fixtureNow)
    _ = failedStore.applyLocalAccountObservation(LocalAccountObservation(desktopAccountID:"fixture-other-account",fingerprint:"fixture-other"))
    require(failedStore.currentCLIRecoveryOutcome==nil && failedStore.banner==nil && failedStore.cliStatus == .unverified,
            "switching the real desktop identity does not carry the previous account's recovery failure into the new one")
    let networkHeldStore=Store(demo:true)
    let readsBefore=io.credentialReadCount
    let held=await networkHeldStore.recoverCurrentCLI(manual:true,requestNativeCheck:true,io:io,context:{true},gate:{false},
        native:{preconditionFailure("unsafe route cannot start official CLI")},verify:{_ in preconditionFailure("unsafe route cannot query identity")},now:fixtureNow)
    require(held == .retryLater && io.credentialReadCount==readsBefore && !networkHeldStore.currentCLIRecoveryRunning && networkHeldStore.busy==nil,
            "network rejection precedes every interactive credential read and releases the operation slot")
    require(networkHeldStore.banner?.contains("网络检查未通过")==true && networkHeldStore.cliStatus != .needsLogin,
            "unsafe network is explained as a network hold, not a revoked login")
    let changedNetworkStore=Store(demo:true)
    try old.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    var networkRounds=0
    let afterAuthorization=await changedNetworkStore.recoverCurrentCLI(manual:true,io:io,context:{true},gate:{networkRounds += 1;return networkRounds==1},
        native:{preconditionFailure("network lost during authorization")},verify:{_ in preconditionFailure("no identity query after route loss")},now:fixtureNow)
    require(afterAuthorization == .retryLater && networkRounds==2 && !changedNetworkStore.currentCLIRecoveryDidRunNative,
            "a successful pre-authorization check is never reused after authorization has had time to finish")
    require(OfficialCLICurrentRenewal.guaranteesNoSystemPrompt == false,
            "the current official adapter does not falsely promise control over macOS authorization UI")
    let changedBeforeAuth=Store(demo:true)
    let countBeforeChange=io.credentialReadCount
    let changed=await changedBeforeAuth.recoverCurrentCLI(manual:true,io:io,context:{false},gate:{true},
        native:{preconditionFailure("changed owner")},verify:{_ in identity},now:fixtureNow)
    require(changed == .contextChanged && io.credentialReadCount==countBeforeChange && changedBeforeAuth.busy==nil && changedBeforeAuth.banner==nil,
            "an account change during the initial network check is not mislabeled as a network failure and cannot request authorization")
    let notExpiredFailure=Store(demo:true)
    try new.write(to:home.appendingPathComponent(".claude/.credentials.json"))
    _ = await notExpiredFailure.recoverCurrentCLI(manual:true,requestNativeCheck:true,io:io,context:{true},gate:{true},native:{.loginRequired},verify:{_ in identity},now:fixtureNow)
    let retained=await notExpiredFailure.recoverCurrentCLI(io:io,context:{true},gate:{preconditionFailure("unchanged rejected login")},native:{preconditionFailure("paused login")},verify:{_ in identity},now:fixtureNow.addingTimeInterval(61))
    require(retained == .needsLogin && notExpiredFailure.cliStatus == .needsLogin,
            "a future local timestamp cannot clear the official CLI's explicit login rejection on the next automatic tick")
    let nearExpiry=Store(demo:true)
    nearExpiry.setBackgroundCLIRenewalPermission(true)
    try data(token:"fixture-near",seconds:120).write(to:home.appendingPathComponent(".claude/.credentials.json"))
    let quietlyWait=await nearExpiry.recoverCurrentCLI(io:io,context:{true},gate:{preconditionFailure("no near-expiry warning needs a network probe")},native:{preconditionFailure("no silent capability")},nativeIsSilent:false,verify:{_ in identity},now:fixtureNow)
    require(quietlyWait == .notNeeded && nearExpiry.banner==nil && nearExpiry.cliStatus == .matched,
            "a usable near-expiry login does not generate a false recovery warning while ordinary CLI sessions can still renew it")
    let autoRefreshSource = try String(contentsOfFile: "App/AutomaticAccountRefresh.swift", encoding: .utf8)
    require(!autoRefreshSource.contains("maintainCurrentCLIBackup(")
            && !autoRefreshSource.contains("backupCurrentDefaultCLI(")
            && !autoRefreshSource.contains("recoverCurrentCLI("),
            "background automaticRefresh must never touch the foreign file-based Claude Code-credentials keychain item")
    return checks
}
