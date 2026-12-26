import Foundation
import SwiftUI
import AppKit
import Security
import LocalAuthentication
import SwitcherCore

actor FixtureGuardWorker: GuardWorking {
 let files: SafetyFiles
 var registeredValue = true
 var failure: String?
 private var holdLookup: Bool
 private var pendingLookup: CheckedContinuation<Bool, Never>?
 private var lookupStarted: CheckedContinuation<Void, Never>?
 init(files: SafetyFiles, holdLookup: Bool = false) { self.files = files; self.holdLookup = holdLookup }
 func registered() async -> Bool {
  guard holdLookup else { return registeredValue }
  return await withCheckedContinuation {
   pendingLookup = $0
   lookupStarted?.resume(); lookupStarted = nil
  }
 }
 func waitUntilLookupStarted() async {
  if pendingLookup != nil { return }
  await withCheckedContinuation { lookupStarted = $0 }
 }
 func completeLookup() {
  guard let pending = pendingLookup else { preconditionFailure("Fixture service lookup must start before completion") }
  holdLookup = false; pendingLookup = nil
  pending.resume(returning: registeredValue)
 }
 func setFailure(_ value: String?) { failure = value }
 func setRegistered(_ value: Bool) { registeredValue = value }
 func enable(_ config: SafetyConfig) throws {
  if let failure { throw SafetyError(failure) }
  try files.save(config, to: files.configURL)
 }
 func disable() throws {
  if let failure { throw SafetyError(failure) }
  try files.save(SafetyConfig(enabled: false), to: files.configURL); registeredValue = false
 }
}

@MainActor final class FixtureCLIProbe {
 private var pending: CheckedContinuation<CLIStatusPresentation, Never>?
 private var started: CheckedContinuation<Void, Never>?

 func run() async -> CLIStatusPresentation {
  await withCheckedContinuation { continuation in
   pending = continuation
   started?.resume(); started = nil
  }
 }
 func waitUntilStarted() async {
  if pending != nil { return }
  await withCheckedContinuation { started = $0 }
 }
 func complete(_ result: CLIStatusPresentation) {
  guard let continuation = pending else { preconditionFailure("Fixture probe must start before completion") }
  pending = nil
  continuation.resume(returning: result)
 }
}

@main struct ControllerChecks {
 @MainActor static func main() async throws {
  var checks = 0
  func require(_ value: Bool, _ description: String) { precondition(value, description); checks += 1 }
  func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
   let deadline = Date().addingTimeInterval(5)
   while !condition() {
    precondition(Date() < deadline, "Timed out: " + description)
    try await Task.sleep(nanoseconds: 1_000_000)
   }
  }
  var deniedRead = false
  do {
   _ = try KeychainReadAccess.read(service: "fixture", perform: { query, _ in
    let q = query as NSDictionary
    require((q[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true, "automatic credential query must prohibit authorization UI")
    return errSecInteractionNotAllowed
   })
  } catch { deniedRead = true }
  require(deniedRead, "authorization required is not missing login")
  let credential = try KeychainReadAccess.read(service: "fixture", allowInteraction: true, perform: { query, output in
   let q = query as NSDictionary
   require((q[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == false, "explicit verification may request authorization")
   output.pointee = Data("fictional".utf8) as CFData
   return errSecSuccess
  })
  require(credential == Data("fictional".utf8), "authorized fixture read succeeds without touching system Keychain")
  require(try KeychainReadAccess.read(service: "fixture", perform: { _, _ in errSecItemNotFound }) == nil, "only missing item is absence")
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("controller-fixture-" + UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  // Renewal workspace checks: fictional credentials, in-memory keychain and fake executables only.
  let recoveryIdentity = CLIIdentity(accountID: "recovery-account", organizationID: "recovery-org", email: "recovery@example.test")
  func recoveryLogin(expired: Bool) throws -> CLIOwnedLogin {
   CLIOwnedLogin(oauth: try CLIJSON.encode(["accessToken":expired ? "fixture-old" : "fixture-new", "refreshToken":"fixture-refresh", "expiresAt":Date().addingTimeInterval(expired ? -60 : 3600).timeIntervalSince1970*1000]),
                metadata:try CLIJSON.encode(["accountUuid":recoveryIdentity.accountID!,"organizationUuid":recoveryIdentity.organizationID!,"emailAddress":recoveryIdentity.email!]))
  }
  let recoverySeed = try recoveryLogin(expired:true), recoveryNew = try recoveryLogin(expired:false)
  let recoveryRoot = root.appendingPathComponent("recovery-workspaces")
  var scopedSecrets: [String:Data] = [:], renewalRuns = 0, recoveryDirectory: URL?
  let recoveryAdapter = OfficialCLIRecovery(root:recoveryRoot,readSecret:{scopedSecrets[$0]},deleteSecret:{scopedSecrets.removeValue(forKey:$0)},run:{ directory in
   renewalRuns += 1; recoveryDirectory = directory
   let staged = try CLIOwnedLogin(credentials:CLIPrivateFile.read(directory.appendingPathComponent(".credentials.json")),identityDocument:CLIPrivateFile.read(directory.appendingPathComponent(".claude.json")))
   require(staged == recoverySeed,"native recovery receives only its target fixture, not a default login")
   scopedSecrets[OfficialCLIRecovery.service(for:directory)] = try CLIJSON.replacing(nil,key:"claudeAiOauth",with:recoveryNew.oauth)
  })
  let recovered = try await recoveryAdapter.recover(recoverySeed,expected:recoveryIdentity)
  require(recovered.login == recoveryNew && renewalRuns == 1,"scoped native keychain rotation takes precedence over the old seed file")
  require(FileManager.default.fileExists(atPath:recoveryDirectory!.path),"native recovery remains durable until the caller verifies and saves it")
  let resumedRecovery = try await recoveryAdapter.recover(recoverySeed,expected:recoveryIdentity)
  require(resumedRecovery.login == recoveryNew && renewalRuns == 1,"retry resumes retained rotation without overwriting it or renewing twice")
  try resumedRecovery.finish()
  require(scopedSecrets.isEmpty && !FileManager.default.fileExists(atPath:recoveryDirectory!.path),"successful verified commit can remove only its scoped recovery material")
  let retainedRoot = root.appendingPathComponent("recovery-interrupted")
  var failedRuns = 0
  let interrupted = OfficialCLIRecovery(root:retainedRoot,readSecret:{_ in nil},deleteSecret:{_ in},run:{ directory in
   failedRuns += 1
   try CLIPrivateFile.write(CLIJSON.replacing(nil,key:"claudeAiOauth",with:recoveryNew.oauth),to:directory.appendingPathComponent(".credentials.json"))
   throw SafetyError("fixture exit after rotation")
  })
  var interruptedRejected = false
  do { _ = try await interrupted.recover(recoverySeed,expected:recoveryIdentity) } catch { interruptedRejected = true }
  require(interruptedRejected,"native nonzero exit does not report a completed renewal")
  let retainedRotation = try await interrupted.recover(recoverySeed,expected:recoveryIdentity)
  require(retainedRotation.login == recoveryNew && failedRuns == 1,"a failed native command retains its changed credential for verification on retry")
  try retainedRotation.finish()
  var noOpRuns = 0
  let unchanged = OfficialCLIRecovery(root:root.appendingPathComponent("recovery-noop"),readSecret:{_ in nil},deleteSecret:{_ in},run:{_ in noOpRuns += 1})
  var noOpRejected = false
  do { _ = try await unchanged.recover(recoverySeed,expected:recoveryIdentity) } catch { noOpRejected = true }
  require(noOpRejected && noOpRuns == 1,"native exit zero with an unchanged expired credential must fail recovery")
  let env = OfficialCLIRecovery.childEnvironment(home:root,directory:retainedRoot,inherited:["ANTHROPIC_API_KEY":"fixture", "ANTHROPIC_AUTH_TOKEN":"fixture", "CLAUDE_CONFIG_DIR":"/fixture/other", "CLAUDE_ENV_FILE":"/fixture/env", "HTTPS_PROXY":"http://fixture-proxy:8080", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1"])
  require(env["ANTHROPIC_API_KEY"] == nil && env["ANTHROPIC_AUTH_TOKEN"] == nil && env["CLAUDE_ENV_FILE"] == nil && env["CLAUDE_CONFIG_DIR"] == retainedRoot.path,
          "recovery child rejects ambient API and project credentials and pins its isolated directory")
  require(env["HTTPS_PROXY"] == "http://fixture-proxy:8080" && env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == "1","recovery preserves explicit routing and user no-network preference")
  let fakeNativeHome = root.appendingPathComponent("recovery-native-home")
  let fakeNative = fakeNativeHome.appendingPathComponent(".local/bin/claude")
  try FileManager.default.createDirectory(at:fakeNative.deletingLastPathComponent(),withIntermediateDirectories:true)
  try "#!/bin/sh\n[ \"$1\" = -p ] && [ \"$2\" = ok ] && [ \"$3\" = --model ] && [ \"$4\" = haiku ] && [ \"$5\" = --max-turns ] && [ \"$6\" = 1 ] || exit 5\n[ -n \"$CLAUDE_CONFIG_DIR\" ] && [ \"$PWD\" -ef \"$CLAUDE_CONFIG_DIR\" ] || exit 6\n[ -z \"$ANTHROPIC_API_KEY$CLAUDE_ENV_FILE\" ] || exit 7\nprintf fixture > \"$CLAUDE_CONFIG_DIR/native-invoked\"\n".write(to:fakeNative,atomically:true,encoding:.utf8)
  try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:fakeNative.path)
  try FileManager.default.createDirectory(at:retainedRoot,withIntermediateDirectories:true)
  try await OfficialCLIRecovery.runOfficial(home:fakeNativeHome,directory:retainedRoot,inherited:["PATH":"/usr/bin:/bin","ANTHROPIC_API_KEY":"fixture","CLAUDE_ENV_FILE":"/fixture/env"])
  require(FileManager.default.fileExists(atPath:retainedRoot.appendingPathComponent("native-invoked").path),"the native runner executes only the selected fake CLI in the pinned preparation directory")
  let partialDirectory = try FileManager.default.contentsOfDirectory(at:root.appendingPathComponent("recovery-noop"),includingPropertiesForKeys:nil).first!
  try FileManager.default.removeItem(at:partialDirectory.appendingPathComponent("switcher-recovery.json"))
  try FileManager.default.removeItem(at:partialDirectory.appendingPathComponent(".claude.json"))
  do { _ = try await unchanged.recover(recoverySeed,expected:recoveryIdentity) } catch {}
  let resumedIdentityDocument = try CLIPrivateFile.read(partialDirectory.appendingPathComponent(".claude.json"))
  require(noOpRuns == 2 && resumedIdentityDocument != nil,
          "interrupted seed initialization completes missing fields and still requires a new login")
  try CLIPrivateFile.write(CLIJSON.encode(["oauthAccount": ["accountUuid": "another-account", "organizationUuid": "another-org"]]),
                           to: partialDirectory.appendingPathComponent(".claude.json"))
  var foreignRecoveryRejected = false
  do { _ = try await unchanged.recover(recoverySeed,expected:recoveryIdentity) } catch { foreignRecoveryRejected = true }
  require(foreignRecoveryRejected && noOpRuns == 2,"retained workspace with a changed owner cannot invoke native renewal")
  try CLIPrivateFile.write(CLIJSON.replacing(nil,key:"claudeAiOauth",with:recoveryNew.oauth),to:partialDirectory.appendingPathComponent(".credentials.json"))
  try FileManager.default.removeItem(at:partialDirectory.appendingPathComponent("switcher-recovery.json"))
  var unknownRotationRejected = false
  do { _ = try await unchanged.recover(recoverySeed,expected:recoveryIdentity) } catch { unknownRotationRejected = true }
  require(unknownRotationRejected,"an unreceipted changed credential is retained instead of overwritten by its old seed")
  var cleanupDirectories: [URL] = [], cleanupSecrets: [String:Data] = [:]
  let cleanupAdapter = OfficialCLIRecovery(root:root.appendingPathComponent("recovery-cleanup-pending"),readSecret:{cleanupSecrets[$0]},deleteSecret:{_ in throw SafetyError("fixture delete denied")},run:{ directory in
   cleanupDirectories.append(directory)
   cleanupSecrets[OfficialCLIRecovery.service(for:directory)] = try CLIJSON.replacing(nil,key:"claudeAiOauth",with:recoveryNew.oauth)
  })
  let cleanupPending = try await cleanupAdapter.recover(recoverySeed,expected:recoveryIdentity)
  do { try cleanupPending.finish() } catch {}
  let retainedFile = try CLIOwnedLogin(credentials:CLIPrivateFile.read(cleanupDirectories[0].appendingPathComponent(".credentials.json")),identityDocument:CLIPrivateFile.read(cleanupDirectories[0].appendingPathComponent(".claude.json")))
  require(retainedFile == recoveryNew,"cleanup writes the renewed file before deleting any scoped keychain record")
  let laterSeed = CLIOwnedLogin(oauth:try CLIJSON.encode(["accessToken":"later-expired-fixture","refreshToken":"later-refresh-fixture","expiresAt":Date().addingTimeInterval(-60).timeIntervalSince1970*1000]),metadata:recoverySeed.metadata)
  _ = try await cleanupAdapter.recover(laterSeed,expected:recoveryIdentity)
  require(cleanupDirectories.count == 2 && cleanupDirectories[0] != cleanupDirectories[1] && FileManager.default.fileExists(atPath:cleanupDirectories[0].path),"a new backup generation can recover without deleting or being blocked by previous cleanup-pending material")
  let privateAttrs = try FileManager.default.attributesOfItem(atPath:cleanupDirectories[1].appendingPathComponent(".credentials.json").path)
  let excludedValues = try cleanupDirectories[1].resourceValues(forKeys:[.isExcludedFromBackupKey])
  require((privateAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600 && excludedValues.isExcludedFromBackup == true,"recovery credentials are private and the directory is excluded from automatic backups")
  try "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n".write(to:fakeNative,atomically:true,encoding:.utf8)
  var timedOutNatively = false
  do { try await OfficialCLIRecovery.runOfficial(home:fakeNativeHome,directory:retainedRoot,inherited:["PATH":"/usr/bin:/bin"],timeoutSeconds:0.05,terminationGrace:0.05) }
  catch { timedOutNatively = error is CLIRecoveryTimedOut }
  require(timedOutNatively,"a stuck fixture CLI is bounded and reports timeout uncertainty rather than a successful recovery")

  try "#!/bin/sh\nexit 0\n".write(to:fakeNative,atomically:true,encoding:.utf8)
  for _ in 0..<8 {
   try await OfficialCLIRecovery.runOfficial(home:fakeNativeHome,directory:retainedRoot,inherited:["PATH":"/usr/bin:/bin"],timeoutSeconds:1,terminationGrace:0.1)
  }
  require(true,"repeated fast native exits complete through callbacks without a task-thread waitUntilExit hang")
  require(OfficialCLIRecovery.isPostAuthInferenceResponse("{\"type\":\"result\",\"is_error\":true,\"num_turns\":1,\"result\":\"429 rate_limit exceeded\"}")
          && !OfficialCLIRecovery.isPostAuthInferenceResponse("{\"type\":\"result\",\"is_error\":true,\"num_turns\":1,\"result\":\"Not logged in · Please run /login\"}")
          && !OfficialCLIRecovery.isPostAuthInferenceResponse("invalid_grant: refresh token revoked"),
          "post-auth 429/quota rejections allow workspace readback while auth failures still reject")
  try "#!/bin/sh\nprintf '{\"type\":\"result\",\"is_error\":true,\"num_turns\":1,\"result\":\"You have hit your usage limit (429)\"}\n'; exit 1\n".write(to:fakeNative,atomically:true,encoding:.utf8)
  try await OfficialCLIRecovery.runOfficial(home:fakeNativeHome,directory:retainedRoot,inherited:["PATH":"/usr/bin:/bin"],timeoutSeconds:2,terminationGrace:0.2)
  require(true,"post-auth 429 exit allows recover() to inspect whether OAuth rotation succeeded")
  try "#!/bin/sh\nprintf '{\"type\":\"result\",\"is_error\":true,\"num_turns\":1,\"result\":\"Not logged in · Please run /login\"}\n'; exit 1\n".write(to:fakeNative,atomically:true,encoding:.utf8)
  var authFailureIsLoginRequired = false
  do { try await OfficialCLIRecovery.runOfficial(home:fakeNativeHome,directory:retainedRoot,inherited:["PATH":"/usr/bin:/bin"],timeoutSeconds:2,terminationGrace:0.2) }
  catch { authFailureIsLoginRequired = error is CLIRecoveryLoginRequired }
  require(authFailureIsLoginRequired,"auth failure exit from official CLI reports CLIRecoveryLoginRequired instead of generic retry")
  var deletedRevokedSecret = false
  var revokedDir: URL?
  var revokedSecret: Data? = nil
  let revokedRecovery = OfficialCLIRecovery(root:root.appendingPathComponent("recovery-revoked"),
      readSecret:{ _ in revokedSecret },
      deleteSecret:{ _ in deletedRevokedSecret = true; revokedSecret = nil },
      run:{ dir in
          revokedDir = dir
          revokedSecret = try CLIJSON.encode(["claudeAiOauth":["accessToken":"","refreshToken":"","expiresAt":0]])
          throw CLIRecoveryLoginRequired()
      })
  var revokedLoginRequired = false
  do { _ = try await revokedRecovery.recover(recoverySeed, expected: recoveryIdentity) }
  catch { revokedLoginRequired = error is CLIRecoveryLoginRequired }
  require(revokedLoginRequired && deletedRevokedSecret && revokedDir.map({ !FileManager.default.fileExists(atPath: $0.path) }) == true,
          "revoked empty recovery workspace is cleaned up and surfaces CLIRecoveryLoginRequired")
  var metadataOnly = false
  let fixtureExists = try KeychainReadAccess.contains(service:"fixture",account:"fixture",perform:{ query,_ in
   let q = query as NSDictionary
   metadataOnly = q[kSecReturnData] == nil && (q[kSecReturnAttributes] as? Bool) == true && (q[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true
   return errSecSuccess
  })
  require(fixtureExists && metadataOnly,"backup existence checks do not decrypt credentials or request interactive authorization")

  let reportHome = root.appendingPathComponent("official-cli-fixture")
  let reportBin = reportHome.appendingPathComponent(".local/bin/claude")
  try FileManager.default.createDirectory(at: reportBin.deletingLastPathComponent(), withIntermediateDirectories: true)
  let reportDir = reportHome.appendingPathComponent(".claude")
  let reportedJSON = try CLIJSON.encode(["loggedIn": true, "authMethod": "claude.ai", "configDirectory": reportDir.path,
                                        "accountId": "fixture-account", "orgId": "fixture-org", "email": "cli@example.test"])
  let fakeProgram = "#!/bin/sh\n[ \"$1\" = auth ] && [ \"$2\" = status ] || exit 2\ncat <<'FIXTURE_JSON'\n" + String(decoding: reportedJSON, as: UTF8.self) + "\nFIXTURE_JSON\n"
  try fakeProgram.write(to: reportBin, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reportBin.path)
  let report = try await CLIStatusReader.read(home: reportHome)
  let normalAuth = AuthenticationConfiguration.inspect(environment: [:], documents: [])
  let localPresentation = CLIStatusPresentation.localReport(report, expectedDirectory: reportDir, configuration: normalAuth)
  require(localPresentation.presentation.status == .reported && localPresentation.presentation.email == "cli@example.test", "explicit status reads official CLI report without a token or credential store")
  require(!localPresentation.presentation.standaloneVerified && localPresentation.presentation.status != .matched, "local logged-in report never claims online verification or desktop match")
  require(CLIStatusPresentation.localReport(report, expectedDirectory: root, configuration: normalAuth).presentation.status == .unsupportedStorage, "nondefault CLI config is not paired to default identity")
  let apiReport = try CLIReportedStatus(data: CLIJSON.encode(["loggedIn": true, "authMethod": "api_key", "configDirectory": reportDir.path]))
  require(CLIStatusPresentation.localReport(apiReport, expectedDirectory: reportDir, configuration: normalAuth).presentation.status == .otherAuthentication, "CLI API auth is independent of desktop mode")
  let signedOut = try CLIReportedStatus(data: CLIJSON.encode(["loggedIn": false, "authMethod": "none", "configDirectory": reportDir.path]))
  require(CLIStatusPresentation.localReport(signedOut, expectedDirectory: reportDir, configuration: normalAuth).presentation.status == .needsLogin, "only explicit CLI signed-out report indicates signed out")
  let files = SafetyFiles(directory: root.appendingPathComponent("state"))
  let config = SafetyConfig(enabled: true)
  let takeoverTime = Date()
  var takeoverReceipt = GuardReceipt(checkedAt: takeoverTime, config: config,
                                     decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"))
  func canEnroll() -> Bool {
    ProtectionController.canProtectDesktop(receipt: takeoverReceipt, config: config, now: takeoverTime)
  }
  require(canEnroll(), "a fresh allowed subscription check permits explicit desktop protection")
  takeoverReceipt.runtimeGrace = true
  require(!canEnroll(), "runtime grace receipt cannot permit explicit desktop protection")
  takeoverReceipt.runtimeGrace = nil
  takeoverReceipt.desktopScope = .api
  require(!canEnroll(), "API desktop cannot be enrolled")
  takeoverReceipt.desktopScope = .subscription
  takeoverReceipt.termination = "failed"
  require(!canEnroll(), "failed protection action blocks enrollment")
  takeoverReceipt.termination = "not_needed"
  takeoverReceipt.decision = SafetyDecision(.countryMismatch)
  require(!canEnroll(), "a new blocked network decision invalidates the visible action")
  takeoverReceipt.decision = SafetyDecision(.allowed)
  takeoverReceipt.checkedAt = .distantPast
  require(!canEnroll(), "an expired check cannot authorize desktop protection")
  try files.save(config, to: files.configURL)
  try files.save(GuardReceipt(config: config, decision: SafetyDecision(.allowed)), to: files.receiptURL)
  let worker = FixtureGuardWorker(files: files, holdLookup: true)
  let liveBranch = ProtectionController(testFiles: files, worker: worker)
  await worker.waitUntilLookupStarted()
  var uiResponsive = false
  await Task { @MainActor in uiResponsive = true }.value
  require(uiResponsive && !liveBranch.guardOnline, "main actor stays responsive while service lookup is pending")
  await worker.completeLookup()
  try await waitUntil("service lookup publishes its completed result") { liveBranch.guardOnline }
  require(liveBranch.guardOnline, "completed service lookup publishes online state")
  require(liveBranch.guardCheckedAt == files.loadReceipt()?.checkedAt,
          "guard time comes from its receipt rather than a manual diagnostic")
  liveBranch.lastDecision = SafetyDecision(.proxyDisconnected)
  require(liveBranch.guardStatusIssue?.reason == .proxyDisconnected,
          "a subscription guard's network failure remains visible")
  liveBranch.guardOnline = false; liveBranch.lastDecision = SafetyDecision(.allowed)
  require(liveBranch.guardStatusIssue?.reason == .guardUnavailable,
          "an unconfirmed guard cannot publish a previously allowed result as its current issue")
  await worker.setFailure("fixture: configuration is read only")
  liveBranch.country = "JP"
  await liveBranch.enable()
  require(liveBranch.operationError == "fixture: configuration is read only", "live failure is surfaced")
  require(liveBranch.enabled && liveBranch.guardOnline && liveBranch.activeCountry == "SG", "failed save preserves actual live state")
  liveBranch.clearOperationError()
  require(liveBranch.operationError == nil && liveBranch.enabled, "dismiss is presentation only")
  liveBranch.disable()
  try await waitUntil("failed disable completes") { !liveBranch.working }
  require(liveBranch.operationError != nil && liveBranch.enabled, "failed stop does not fake off")
  await worker.setFailure(nil)
  liveBranch.country = "SG"; await liveBranch.enable()
  require(liveBranch.operationError == nil, "successful retry clears operation error")

  let apiRoot = root.appendingPathComponent("api-mode")
  let apiFiles = SafetyFiles(directory: apiRoot.appendingPathComponent("state"))
  let apiController = ProtectionController(testFiles: apiFiles, worker: FixtureGuardWorker(files: apiFiles))
  let library = apiRoot.appendingPathComponent("Claude-3p/configLibrary")
  try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
  try CLIJSON.encode(["deploymentMode": "3p"]).write(to: apiRoot.appendingPathComponent("Claude-3p/claude_desktop_config.json"))
  for (manager, expected) in [(APIConfigurationInspector.magpieID, APIConfigurationStatus.magpie), (APIConfigurationInspector.ccSwitchID, .ccSwitch)] {
   try CLIJSON.encode(["appliedId": manager, "entries": [["id": manager]]]).write(to: library.appendingPathComponent("_meta.json"))
   try CLIJSON.encode(["inferenceProvider": "gateway"]).write(to: library.appendingPathComponent(manager + ".json"))
   apiController.refreshScope()
   require(apiController.desktopScope == .api && apiController.apiConfiguration == expected, "local refresh identifies changed API manager without saved guard config or credential reads")
   apiController.enabled = true; apiController.guardOnline = true
   apiController.lastDecision = SafetyDecision(.proxyDisconnected)
   require(apiController.guardStatusIssue == nil,
           "an API desktop never claims that a subscription network verdict blocked its launch")
  }
  let apiUsageFiles = SafetyFiles(directory: apiRoot.appendingPathComponent("usage-state"))
  try apiUsageFiles.save(config, to: apiUsageFiles.configURL)
  try apiUsageFiles.save(GuardReceipt(config: config, decision: SafetyDecision(.allowed), desktopScope: .api), to: apiUsageFiles.receiptURL)
  var usageProbeCount = 0
  let apiUsageController = ProtectionController(testFiles: apiUsageFiles, worker: FixtureGuardWorker(files: apiUsageFiles), observeNetwork: { _ in
   usageProbeCount += 1
   return NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
  })
  apiUsageController.country = "JP" // unsaved input must not replace the operation's saved target
  let apiUsageGate = await apiUsageController.preflight(target: .subscriptionUsage)
  require(apiUsageGate.allowed && usageProbeCount == 1 && apiUsageController.desktopScope == .api,
          "API subscription usage uses an injected live-network gate without probing real network or adopting a desktop")
  require(apiUsageController.lastCheckReport?.origin == .operation && apiUsageController.lastCheckReport?.targetCountry == "SG"
          && apiUsageController.lastCheckReport?.observation?.country == "SG" && apiUsageController.lastCheckReport?.proxyMode == .shadowrocket,
          "operation preflight publishes its actual saved target and observation without requiring a manual check")
  let terminalRoute = await apiUsageController.preflight(target: .cli, observe: { _ in
   NetworkObservation(proxyConnected: true, tunOnline: true, country: "US")
  })
  require(terminalRoute.reason == .countryMismatch && usageProbeCount == 1
          && apiUsageController.lastDecision.allowed && apiUsageController.lastCheckReport?.observation?.country == "SG",
          "terminal preflight checks its own route without replacing the desktop network report")
  require((await apiUsageController.preflight(target: .desktop)).reason == .unsupportedMode && usageProbeCount == 1,
          "allowing saved usage reads never opens the API desktop through the subscription launch gate")
  let apiUsageBlocked = ProtectionController(testFiles: apiUsageFiles, worker: FixtureGuardWorker(files: apiUsageFiles), observeNetwork: { _ in
   NetworkObservation(proxyConnected: true, tunOnline: true, country: "JP")
  })
  require((await apiUsageBlocked.preflight(target: .subscriptionUsage)).reason == .countryMismatch,
          "API usage reads remain blocked on a wrong-country mock observation")

  let demo = ProtectionController(demo: true)
  require(!demo.hasUnsavedChanges, "saved demo settings begin clean")
  demo.country = " sg "; require(!demo.hasUnsavedChanges, "normalized country is not an unsaved edit")
  demo.mode = .auto; require(demo.hasUnsavedChanges, "proxy mode edit requires save")
  demo.mode = .shadowrocket; demo.country = "SG"
  let original = demo.lastDecision
  demo.country = "ZZ"; await demo.enable()
  require(demo.operationError != nil && demo.lastDecision == original && demo.guardOnline, "invalid input cannot replace runtime health")
  demo.clearOperationError(); demo.disable(); demo.country = "SG"; await demo.checkNow()
  require(!demo.enabled && !demo.guardOnline && demo.lastCheckReport?.passed == true, "readonly result cannot enable protection")
  await demo.enable()
  await demo.protectCurrentDesktop()
  let protectedDecision = demo.lastDecision
  let protectedGuardTime = demo.guardCheckedAt
  await demo.checkNow()
  require(demo.enabled && demo.guardOnline && demo.desktopManaged && demo.lastDecision == protectedDecision
          && demo.guardCheckedAt == protectedGuardTime,
          "diagnosing while protected preserves the switch, desktop binding and guard decision")
  let recordedGuardTime = demo.guardCheckedAt
  if let checked = demo.exitConfirmation {
    require(demo.showsExitConfirmation(now: checked.addingTimeInterval(2.99)), "manual acknowledgement visible before deadline")
    require(!demo.showsExitConfirmation(now: checked.addingTimeInterval(3)), "acknowledgement expires without a new guard receipt")
  } else { preconditionFailure("successful saved manual check must acknowledge once") }
  demo.country = "JP"; await demo.checkNow()
  require(demo.exitConfirmation == nil, "failed check supersedes successful acknowledgement")
  require(demo.activeCountry == "SG" && demo.lastCheckReport?.passed == false, "draft target is not saved target")
  require(demo.guardCheckedAt == recordedGuardTime,
          "new manual diagnostics do not rewrite the guard's timestamp or grant launch permission")
  demo.country = "ZZ"; await demo.checkNow()
  require(demo.lastCheckReport?.observation == nil && demo.lastCheckReport?.validationMessage != nil, "invalid diagnostic has no fake observation")

  // A desktop opened outside Switcher is enrolled only with proof of its mode and a later network pass.
  let enrollSupport = root.appendingPathComponent("automatic-protection")
  let enrollFiles = SafetyFiles(directory: enrollSupport.appendingPathComponent("ClaudeSwitcher"))
  for name in ["Claude", "Claude-3p"] {
    try FileManager.default.createDirectory(at: enrollSupport.appendingPathComponent(name), withIntermediateDirectories: true)
    try Data(#"{"deploymentMode":"1p"}"#.utf8).write(to: enrollSupport.appendingPathComponent(name + "/claude_desktop_config.json"))
  }
  let enrollConfig = SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .shadowrocket)
  let enrollSuite = "claude-switcher-automatic-protection-check-\(UUID().uuidString)"
  let enrollPreferences = UserDefaults(suiteName: enrollSuite)!
  defer { enrollPreferences.removePersistentDomain(forName: enrollSuite) }
  try await Task.sleep(nanoseconds: 20_000_000)
  var enrollLaunchedAt = Date()
  func enrollRecord() -> ManagedDesktopSession {
    let evidence = DesktopModeInspector.evidence(support: enrollSupport)
    return ManagedDesktopSession(pid: 987_654, launchedAt: enrollLaunchedAt, modeRevision: evidence.revision,
                                 subscriptionModeMarker: evidence.subscriptionModeMarker)
  }
  func enrollReceipt(_ decision: SafetyDecision = SafetyDecision(.allowed, expected: "SG", observed: "SG"), verified: Date = Date(),
                   explicit: Bool = true) throws {
    try? FileManager.default.removeItem(at: enrollFiles.managedDesktopURL)
    var receipt = GuardReceipt(checkedAt: verified, config: enrollConfig, decision: decision, termination: "not_needed",
                               desktopScope: .subscription, desktopManaged: false)
    receipt.heartbeatAt = Date(); receipt.fullVerifiedAt = decision.allowed ? verified : nil
    receipt.fullProbeStartedAt = receipt.fullVerifiedAt
    receipt.supportsUnchangedModeMarker = true; receipt.supportsExplicitPrimaryMode = explicit
    try enrollFiles.save(receipt, to: enrollFiles.receiptURL)
  }
  try enrollReceipt()
  var enrollCountry: String? = "SG", enrollChallenge = false, enrollHold = false
  let enrollController = ProtectionController(testFiles: enrollFiles, worker: FixtureGuardWorker(files: enrollFiles),
                                            preferences: enrollPreferences, runningDesktop: { enrollRecord() },
                                            managesDesktop: { files, _ in files.loadManagedDesktop() == enrollRecord() }, observeNetwork: { _ in
    while enrollHold { try? await Task.sleep(nanoseconds: 10_000_000) }
    return NetworkObservation(proxyConnected: true, tunOnline: true, country: enrollCountry, cloudflareChallenge: enrollChallenge)
  })
  var enrollBlocked = false
  enrollController.automaticProtectionBlocked = { enrollBlocked }
  func settleAutomatic(_ expected: Bool, _ message: String) async throws {
    if expected {
      try await waitUntil(message) { enrollController.refreshStatus(); return enrollFiles.loadManagedDesktop() == enrollRecord() }
    } else {
      for _ in 0..<12 { enrollController.refreshStatus(); try await Task.sleep(nanoseconds: 25_000_000) }
      require(enrollFiles.loadManagedDesktop() == nil, message)
    }
  }
  require(enrollController.protectsDesktopAutomatically, "automatic protection starts on")
  try enrollReceipt()
  await enrollController.enable()
  require(enrollFiles.loadManagedDesktop() == enrollRecord(), "turning the guard on enrolls the desktop without a further wait")
  try enrollReceipt()
  try await settleAutomatic(true, "a proven subscription desktop is enrolled without a click")
  try enrollReceipt(verified: enrollLaunchedAt.addingTimeInterval(-1))
  try await settleAutomatic(false, "a network pass from before the launch does not enroll it")
  require(enrollController.automaticProtectionPending, "the panel says the first check is still due")
  try enrollReceipt(SafetyDecision(.countryMismatch, expected: "SG", observed: "JP"))
  try await settleAutomatic(false, "a wrong country never enrolls a desktop the guard would then close")
  require(!enrollController.automaticProtectionPending, "a refused network is not reported as about to be protected")
  try enrollReceipt(SafetyDecision(.countryUnknown, expected: "SG"))
  try await settleAutomatic(false, "an unknown country never enrolls a desktop")
  try enrollReceipt(explicit: false)
  try await settleAutomatic(false, "an earlier guard that would drop the record is left to the button")
  enrollCountry = "JP"; try enrollReceipt(); await enrollController.checkNow()
  try await settleAutomatic(false, "a newer failed check outweighs the guard's earlier pass")
  require(!enrollController.automaticProtectionPending, "a failed check is not reported as waiting")
  enrollCountry = "SG"; try enrollReceipt()
  try await settleAutomatic(true, "the guard's next pass enrolls the desktop")
  let proofReceipt = enrollFiles.loadReceipt()!, proofAt = proofReceipt.fullVerifiedAt!
  func proof(_ age: TimeInterval, started: TimeInterval = -60, unconfirmed: TimeInterval? = nil) -> ProtectionController.AutomaticProof {
    ProtectionController.automaticProof(receipt: proofReceipt, launchedAt: enrollLaunchedAt, controllerStartedAt: proofAt.addingTimeInterval(started),
                                        unconfirmedAt: unconfirmed.map { proofAt.addingTimeInterval($0) }, now: proofAt.addingTimeInterval(age))
  }
  require(proof(9) == .confirmed && proof(11) == .awaitingCheck && proof(-1) == .awaitingCheck,
          "a pass from an earlier guard tick waits for the next check")
  require(proof(2, started: 1) == .awaitingCheck, "a pass from before Switcher started waits for the next check")
  require(proof(2, unconfirmed: 1) == .refused && proof(2, unconfirmed: -1) == .confirmed,
          "only a failed check newer than the guard's samples outweighs them")
  var longReceipt = proofReceipt; longReceipt.fullVerifiedAt = proofAt.addingTimeInterval(8)
  func longProof(_ age: TimeInterval, unconfirmed: TimeInterval? = nil) -> ProtectionController.AutomaticProof {
    ProtectionController.automaticProof(receipt: longReceipt, launchedAt: enrollLaunchedAt,
                                        unconfirmedAt: unconfirmed.map { proofAt.addingTimeInterval($0) }, now: proofAt.addingTimeInterval(age))
  }
  require(longProof(9, unconfirmed: 5) == .refused, "a check that started before the failure does not end the refusal")
  require(longProof(9) == .confirmed && longProof(13) == .awaitingCheck, "a slow check is as old as its first sample")
  longReceipt.fullProbeStartedAt = nil
  require(longProof(9) == .refused, "a guard that does not say when it started is left to the button")

  // What a check saw must survive everything that can replace the report on screen.
  func staysOff(_ message: String) async throws {
    enrollController.setProtectsDesktopAutomatically(true)
    try await settleAutomatic(false, message)
    enrollCountry = "SG"; enrollChallenge = false; enrollController.country = "SG"; try enrollReceipt()
    try await settleAutomatic(true, "a later guard pass ends the refusal: " + message)
    enrollController.setProtectsDesktopAutomatically(false)
  }
  enrollController.setProtectsDesktopAutomatically(false)
  try enrollReceipt(); enrollCountry = "JP"; enrollController.country = "JP"; await enrollController.checkNow()
  require(enrollController.lastCheckReport?.passed == true, "the draft check passes against its own country")
  try await staysOff("a pass against an unsaved country is judged by the saved one")
  try enrollReceipt(); enrollCountry = nil; enrollChallenge = true; await enrollController.checkNow()
  require(enrollController.lastCheckReport?.passed == true, "an unfinished human check counts as allowed on screen")
  try await staysOff("an unfinished human check does not confirm the country")
  try enrollReceipt(); enrollCountry = "JP"; await enrollController.checkNow()
  enrollController.country = "ZZ"; await enrollController.checkNow()
  require(enrollController.lastCheckReport?.observation == nil, "the input error replaced the report on screen")
  try await staysOff("an input error does not erase what the previous check saw")
  try enrollReceipt(SafetyDecision(.countryUnknown, expected: "SG"))
  try await settleAutomatic(false, "the guard cannot tell the country yet")
  enrollController.setProtectsDesktopAutomatically(true)
  enrollCountry = "JP"; enrollHold = true
  let heldCheck = Task { await enrollController.checkNow(origin: .automatic) }
  try await waitUntil("the automatic check is running") { enrollController.checking }
  try enrollReceipt()
  try await waitUntil("the guard's pass reached the screen first") { enrollController.refreshStatus(); return enrollController.lastCheckReport?.origin == .guardReceipt }
  for _ in 0..<8 { enrollController.refreshStatus(); try await Task.sleep(nanoseconds: 25_000_000) }
  require(enrollFiles.loadManagedDesktop() == nil, "nothing is enrolled while a check is still running")
  enrollHold = false; await heldCheck.value
  require(enrollController.lastCheckReport?.origin == .guardReceipt, "the overtaken result is not shown")
  try await staysOff("a result too late for the screen still counts")
  enrollController.setProtectsDesktopAutomatically(true)
  try enrollReceipt(); enrollLaunchedAt = Date()
  try await waitUntil("the first check is due again") { enrollController.refreshStatus(); return enrollController.automaticProtectionPending }
  let waitingDetail = enrollController.desktopScopeDetail
  enrollController.refreshScope()
  require(waitingDetail?.contains("等待网络检查") == true && enrollController.desktopScopeDetail == waitingDetail,
          "another refresh of the scope keeps the waiting hint")
  try await Task.sleep(nanoseconds: 100_000_000)
  enrollCountry = "JP"; await enrollController.checkNow()
  for _ in 0..<40 where enrollController.automaticProtectionPending { try await Task.sleep(nanoseconds: 25_000_000) }
  require(enrollController.desktopScopeDetail?.contains("等待网络检查") == false, "the waiting hint ends with the waiting")
  require(!enrollController.automaticProtectionPending, "a finished check updates the waiting state by itself")
  enrollCountry = "SG"; await enrollController.checkNow()
  enrollBlocked = true; try enrollReceipt()
  try await settleAutomatic(false, "an account switch is not interrupted by enrollment")
  enrollBlocked = false
  let currentLaunch = enrollLaunchedAt; enrollLaunchedAt = Date().addingTimeInterval(-3600)
  try enrollReceipt()
  try await settleAutomatic(false, "a desktop started before its mode marker is left to the button")
  enrollLaunchedAt = currentLaunch
  enrollController.setProtectsDesktopAutomatically(false); try enrollReceipt()
  try await settleAutomatic(false, "turning the preference off stops automatic enrollment")
  require(!ProtectionController(testFiles: enrollFiles, worker: FixtureGuardWorker(files: enrollFiles), preferences: enrollPreferences).protectsDesktopAutomatically,
          "the preference survives a restart")
  enrollController.setProtectsDesktopAutomatically(true)
  try await settleAutomatic(true, "turning it back on enrolls the desktop again")
  try await waitUntil("the enrolled desktop shows as protected") { enrollController.refreshStatus(); return enrollController.desktopManaged }
  let enrolledFile = try FileManager.default.attributesOfItem(atPath: enrollFiles.managedDesktopURL.path)[.systemFileNumber] as? Int
  for _ in 0..<8 { enrollController.refreshStatus(); try await Task.sleep(nanoseconds: 25_000_000) }
  require(try FileManager.default.attributesOfItem(atPath: enrollFiles.managedDesktopURL.path)[.systemFileNumber] as? Int == enrolledFile,
          "an enrolled desktop is not written again")
  enrollController.setProtectsDesktopAutomatically(false)
  for _ in 0..<8 { enrollController.refreshStatus(); try await Task.sleep(nanoseconds: 25_000_000) }
  require(enrollFiles.loadManagedDesktop() == enrollRecord() && enrollController.desktopManaged,
          "turning the preference off keeps a protected desktop protected")
  let protectedLaunch = enrollLaunchedAt, protectedRecord = enrollFiles.loadManagedDesktop()
  enrollLaunchedAt = Date()
  for _ in 0..<8 { enrollController.refreshStatus(); try await Task.sleep(nanoseconds: 25_000_000) }
  require(!enrollController.desktopManaged && enrollFiles.loadManagedDesktop() == protectedRecord,
          "a restarted desktop does not inherit protection while the preference is off")
  enrollLaunchedAt = protectedLaunch
  enrollController.setProtectsDesktopAutomatically(true)
  enrollPreferences.set(false, forKey: "protectsDesktopAutomatically"); try enrollReceipt()
  try await settleAutomatic(false, "a preference turned off in another running copy is respected")
  require(!enrollController.protectsDesktopAutomatically, "the switch shows what the other copy saved")
  enrollPreferences.set(true, forKey: "protectsDesktopAutomatically")
  let lateWorker = FixtureGuardWorker(files: enrollFiles, holdLookup: true)
  let lateController = ProtectionController(testFiles: enrollFiles, worker: lateWorker, preferences: enrollPreferences,
                                          runningDesktop: { enrollRecord() }, managesDesktop: { files, _ in files.loadManagedDesktop() == enrollRecord() })
  await lateWorker.waitUntilLookupStarted()
  require(lateController.protectsDesktopAutomatically, "the refresh starts with the preference on")
  try enrollReceipt()
  enrollPreferences.set(false, forKey: "protectsDesktopAutomatically")
  await lateWorker.completeLookup()
  try await waitUntil("the held refresh finished") { lateController.guardOnline && lateController.guardCheckedAt == enrollFiles.loadReceipt()?.checkedAt }
  require(!lateController.protectsDesktopAutomatically && enrollFiles.loadManagedDesktop() == nil,
          "a preference turned off during a refresh stops that refresh from enrolling")

  // Fresh passing guard receipt syncs into lastCheckReport; newer failing or inconsistent receipts
  // immediately invalidate older green reports; drawer auto-refresh skips only fresh live observations
  // and never overwrites concurrent operation reports or cancels manual exit confirmation early.
  let syncDir = root.appendingPathComponent("guard-sync-check")
  try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
  let syncFiles = SafetyFiles(directory: syncDir)
  let syncConfig = SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .shadowrocket)
  let t0 = Date().addingTimeInterval(-10)
  let syncReceipt = GuardReceipt(checkedAt: t0, config: syncConfig,
                                 decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                 termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(syncReceipt, to: syncFiles.receiptURL)
  let syncWorker = FixtureGuardWorker(files: syncFiles)
  var syncProbeCalls = 0
  let syncController = ProtectionController(testFiles: syncFiles, worker: syncWorker, observeNetwork: { _ in
    syncProbeCalls += 1
    return NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
  })
  syncController.country = "SG"; syncController.mode = .shadowrocket
  await syncController.enable()
  require(syncController.lastCheckReport?.origin == .guardReceipt
          && syncController.lastCheckReport?.observation?.country == "SG"
          && syncController.lastCheckReport?.observation?.proxyConnected == true
          && syncController.lastCheckReport?.observation?.tunOnline == true
          && syncController.exitConfirmation == nil,
          "fresh passing guard receipt populates diagnostic report without manual confirmation")
  let syncedAt = syncController.lastCheckReport!.checkedAt
  await syncController.refreshDiagnosticIfStale(now: syncedAt.addingTimeInterval(5))
  require(syncProbeCalls == 0, "fresh guard-synced diagnostic skips redundant network probe on drawer open")

  // Manual check acknowledgement survives a newer passing guard receipt within 3s.
  await syncController.checkNow()
  let manualAt = syncController.exitConfirmation!
  require(syncController.showsExitConfirmation(now: manualAt.addingTimeInterval(1.0)), "manual check starts acknowledgement window")
  try await Task.sleep(nanoseconds: 50_000_000)
  let laterPassReceipt = GuardReceipt(checkedAt: Date(), config: syncConfig,
                                      decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                      termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(laterPassReceipt, to: syncFiles.receiptURL)
  syncController.refreshStatus()
  try await waitUntil("later passing guard receipt synced") {
    syncController.lastCheckReport?.origin == .guardReceipt && syncController.lastCheckReport?.checkedAt == laterPassReceipt.checkedAt
  }
  require(syncController.showsExitConfirmation(now: manualAt.addingTimeInterval(2.0)),
          "newer passing guard receipt for same config keeps manual exit confirmation visible until 3s")
  require(!syncController.showsExitConfirmation(now: manualAt.addingTimeInterval(3.0)),
          "manual exit confirmation still expires after 3s")

  // P1: newer failing guard receipt immediately invalidates an older green report and clears confirmation.
  try await Task.sleep(nanoseconds: 50_000_000)
  let failingAt = Date()
  let laterFailReceipt = GuardReceipt(checkedAt: failingAt, config: syncConfig,
                                      decision: SafetyDecision(.countryMismatch, expected: "SG", observed: "JP"),
                                      termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(laterFailReceipt, to: syncFiles.receiptURL)
  syncController.refreshStatus()
  try await waitUntil("failing guard receipt invalidates old green report") {
    syncController.lastCheckReport?.checkedAt == failingAt
  }
  require(syncController.lastCheckReport?.passed == false
          && syncController.lastCheckReport?.observation == nil
          && syncController.lastCheckReport?.decision.reason == .countryMismatch
          && syncController.exitConfirmation == nil,
          "newer failing guard receipt invalidates stale green report without fabricating observation")
  let beforeFailProbeCalls = syncProbeCalls
  await syncController.refreshDiagnosticIfStale(now: failingAt.addingTimeInterval(2.0))
  require(syncProbeCalls == beforeFailProbeCalls + 1
          && syncController.lastCheckReport?.origin == .automatic
          && syncController.lastCheckReport?.observation?.country == "SG"
          && syncController.exitConfirmation == nil,
          "observation-less failing guard report allows immediate automatic live probe without manual confirmation")

  // Inconsistent passing-looking receipts (termination failed / mismatched observed country) never synthesize passing observations.
  try await Task.sleep(nanoseconds: 50_000_000)
  let termFailAt = Date()
  let termFailReceipt = GuardReceipt(checkedAt: termFailAt, config: syncConfig,
                                     decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                     termination: "failed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(termFailReceipt, to: syncFiles.receiptURL)
  syncController.refreshStatus()
  try await waitUntil("termination failed receipt invalidates passing report") {
    syncController.lastCheckReport?.checkedAt == termFailAt
  }
  require(syncController.lastCheckReport?.passed == false
          && syncController.lastCheckReport?.observation == nil
          && syncController.lastCheckReport?.decision.reason == .terminationFailed,
          "termination=failed receipt cannot synthesize a passing diagnostic observation")

  // Country-mismatched .allowed receipt is treated as countryMismatch for both lastDecision and diagnostic report.
  await syncController.checkNow()
  require(syncController.lastCheckReport?.passed == true, "manual check restores passing report before mismatch test")
  try await Task.sleep(nanoseconds: 50_000_000)
  let mismatchAllowedAt = Date()
  let mismatchAllowedReceipt = GuardReceipt(checkedAt: mismatchAllowedAt, config: syncConfig,
                                            decision: SafetyDecision(.allowed, expected: "SG", observed: "JP"),
                                            termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(mismatchAllowedReceipt, to: syncFiles.receiptURL)
  syncController.refreshStatus()
  try await waitUntil("inconsistent allowed receipt rejected") {
    syncController.lastCheckReport?.checkedAt == mismatchAllowedAt
  }
  require(!syncController.lastDecision.allowed && syncController.lastDecision.reason == .countryMismatch
          && syncController.lastCheckReport?.passed == false
          && syncController.lastCheckReport?.observation == nil
          && syncController.lastCheckReport?.decision.reason == .countryMismatch,
          "allowed receipt with mismatched observedCountry is downgraded to countryMismatch everywhere")

  // P1: Failing guard receipt received while editing draft invalidates saved passing report so reverting draft never resurrects green.
  await syncController.checkNow()
  require(syncController.lastCheckReport?.passed == true, "fresh SG passing report before draft edit")
  syncController.country = "JP"
  let callsBeforeDraft = syncProbeCalls
  await syncController.refreshDiagnosticIfStale(now: Date().addingTimeInterval(SafetyConfig.maximumReceiptAge + 120))
  require(syncProbeCalls == callsBeforeDraft, "unsaved draft edits prevent automatic drawer probe")
  try await Task.sleep(nanoseconds: 50_000_000)
  let draftFailAt = Date()
  let draftFailReceipt = GuardReceipt(checkedAt: draftFailAt, config: syncConfig,
                                      decision: SafetyDecision(.proxyDisconnected),
                                      termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(draftFailReceipt, to: syncFiles.receiptURL)
  syncController.refreshStatus()
  try await waitUntil("failing receipt during draft invalidates old passing report") {
    syncController.lastCheckReport?.checkedAt == draftFailAt
  }
  syncController.country = "SG"
  require(syncController.lastCheckReport?.passed == false && syncController.lastCheckReport?.observation == nil,
          "reverting draft back to saved country never resurrects a green report superseded by a failing guard receipt")

  // In-flight automatic probe started with nil report is discarded if a newer failing guard receipt arrives mid-flight.
  let nilRaceDir = root.appendingPathComponent("nil-auto-fail-race")
  try FileManager.default.createDirectory(at: nilRaceDir, withIntermediateDirectories: true)
  let nilRaceFiles = SafetyFiles(directory: nilRaceDir)
  try nilRaceFiles.save(syncConfig, to: nilRaceFiles.configURL)
  let nilRaceWorker = FixtureGuardWorker(files: nilRaceFiles)
  var nilAutoStarted: CheckedContinuation<Void, Never>?
  var nilAutoFinish: CheckedContinuation<NetworkObservation, Never>?
  let nilRaceController = ProtectionController(testFiles: nilRaceFiles, worker: nilRaceWorker, observeNetwork: { _ in
    await withCheckedContinuation { cont in
      nilAutoFinish = cont
      nilAutoStarted?.resume(); nilAutoStarted = nil
    }
  })
  try await waitUntil("nilRace initial status settled") { nilRaceController.activeCountry == "SG" && nilRaceController.lastCheckReport == nil }
  let nilAutoTask = Task { await nilRaceController.refreshDiagnosticIfStale() }
  await withCheckedContinuation { cont in
    if nilAutoFinish != nil { cont.resume() } else { nilAutoStarted = cont }
  }
  let midFlightFail = GuardReceipt(checkedAt: Date(), config: syncConfig,
                                   decision: SafetyDecision(.countryMismatch, expected: "SG", observed: "JP"),
                                   termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try nilRaceFiles.save(midFlightFail, to: nilRaceFiles.receiptURL)
  nilRaceController.refreshStatus()
  try await waitUntil("nilRace consumed mid-flight failing receipt") {
    nilRaceController.guardCheckedAt == midFlightFail.checkedAt && nilRaceController.lastDecision.reason == .countryMismatch
  }
  nilAutoFinish?.resume(returning: NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG"))
  await nilAutoTask.value
  require(nilRaceController.lastCheckReport == nil,
          "in-flight automatic probe is discarded after a newer failing guard receipt arrives even when prior report was nil")

  // Concurrent preflight failure cannot be overwritten by an earlier in-flight automatic probe.
  let raceDir = root.appendingPathComponent("auto-race-check")
  try FileManager.default.createDirectory(at: raceDir, withIntermediateDirectories: true)
  let raceFiles = SafetyFiles(directory: raceDir)
  try raceFiles.save(SafetyConfig(enabled: false, expectedCountry: "SG", proxyMode: .shadowrocket), to: raceFiles.configURL)
  let raceWorker = FixtureGuardWorker(files: raceFiles)
  var autoStarted: CheckedContinuation<Void, Never>?
  var autoFinish: CheckedContinuation<NetworkObservation, Never>?
  let raceController = ProtectionController(testFiles: raceFiles, worker: raceWorker, observeNetwork: { _ in
    await withCheckedContinuation { cont in
      autoFinish = cont
      autoStarted?.resume(); autoStarted = nil
    }
  })
  try await waitUntil("race controller initial status settled") { !raceController.enabled && raceController.activeCountry == "SG" }
  let autoTask = Task { await raceController.refreshDiagnosticIfStale() }
  await withCheckedContinuation { cont in
    if autoFinish != nil { cont.resume() } else { autoStarted = cont }
  }
  let preflightDecision = await raceController.preflight(target: .desktop)
  require(!preflightDecision.allowed && raceController.lastCheckReport?.origin == .operation
          && raceController.lastCheckReport?.observation == nil,
          "early-return preflight records an observation-less operation failure")
  autoFinish?.resume(returning: NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG"))
  await autoTask.value
  require(raceController.lastCheckReport?.origin == .operation && raceController.lastCheckReport?.passed == false,
          "stale in-flight automatic probe is discarded after a concurrent operation report")

  // Fresh observation-less operation report still allows subsequent automatic probe while preserving launch-refused state.
  let afterRaceDir = root.appendingPathComponent("nil-obs-refresh-check")
  try FileManager.default.createDirectory(at: afterRaceDir, withIntermediateDirectories: true)
  let afterRaceFiles = SafetyFiles(directory: afterRaceDir)
  try afterRaceFiles.save(SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .shadowrocket), to: afterRaceFiles.configURL)
  let afterRaceWorker = FixtureGuardWorker(files: afterRaceFiles)
  await afterRaceWorker.setRegistered(false)
  var afterRaceProbes = 0
  let afterRaceController = ProtectionController(testFiles: afterRaceFiles, worker: afterRaceWorker, observeNetwork: { _ in
    afterRaceProbes += 1
    return NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
  })
  try await waitUntil("afterRace controller initial status settled") { afterRaceController.activeCountry == "SG" }
  let afterRaceDecision = await afterRaceController.preflight(target: .desktop)
  require(!afterRaceDecision.allowed && afterRaceController.lastOperationRefused
          && afterRaceController.lastCheckReport?.observation == nil,
          "failed preflight without observation records launch-refused state")
  await afterRaceController.refreshDiagnosticIfStale()
  require(afterRaceProbes == 1 && afterRaceController.lastCheckReport?.origin == .automatic
          && afterRaceController.lastCheckReport?.observation?.country == "SG"
          && afterRaceController.lastOperationRefused,
          "automatic drawer probe does not clear launch-refused state while guard gate remains failing")

  // Changing saved config clears manual exit confirmation even within 3s.
  await syncController.checkNow()
  let preModeChangeAt = syncController.exitConfirmation!
  require(syncController.showsExitConfirmation(now: preModeChangeAt.addingTimeInterval(0.5)), "confirmation active before config change")
  syncController.mode = .auto
  let autoConfig = SafetyConfig(enabled: true, expectedCountry: "SG", proxyMode: .auto)
  let autoPassReceipt = GuardReceipt(checkedAt: Date(), config: autoConfig,
                                     decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                     termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try syncFiles.save(autoPassReceipt, to: syncFiles.receiptURL)
  await syncController.enable()
  require(!syncController.showsExitConfirmation(now: preModeChangeAt.addingTimeInterval(1.0)),
          "saving a changed config clears prior manual exit confirmation")

  // Directory watcher surfaces a newly written guard receipt within < 1.5s (without manual refreshStatus or waiting for the 5s timer).
  let watchDir = root.appendingPathComponent("guard-watch-check")
  try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
  let watchFiles = SafetyFiles(directory: watchDir)
  try watchFiles.save(syncConfig, to: watchFiles.configURL)
  let watchWorker = FixtureGuardWorker(files: watchFiles)
  let watchController = ProtectionController(testFiles: watchFiles, worker: watchWorker, observeNetwork: { _ in
    NetworkObservation(proxyConnected: true, tunOnline: true, country: "SG")
  })
  try await waitUntil("watch controller initial status settled") { watchController.activeCountry == "SG" && !watchController.guardOnline }
  let pushedReceipt = GuardReceipt(checkedAt: Date(), config: syncConfig,
                                   decision: SafetyDecision(.allowed, expected: "SG", observed: "SG"),
                                   termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try watchFiles.save(pushedReceipt, to: watchFiles.receiptURL)
  let watchDeadline = Date().addingTimeInterval(1.5)
  while !(watchController.guardOnline && watchController.guardCheckedAt == pushedReceipt.checkedAt) {
    require(Date() < watchDeadline, "directory watcher must pick up a newly written guard receipt well before the 5s timer")
    try await Task.sleep(nanoseconds: 25_000_000)
  }
  require(watchController.lastCheckReport?.origin == .guardReceipt
          && watchController.lastCheckReport?.observation?.country == "SG",
          "directory watcher syncs fresh guard receipt into diagnostic report automatically")

  // Delayed directory recreation still re-attaches the watcher and surfaces subsequent receipts within < 1.5s.
  try FileManager.default.removeItem(at: watchDir)
  try await Task.sleep(nanoseconds: 450_000_000)
  try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
  try watchFiles.save(syncConfig, to: watchFiles.configURL)
  let recreatedReceipt = GuardReceipt(checkedAt: Date(), config: syncConfig,
                                      decision: SafetyDecision(.countryMismatch, expected: "SG", observed: "JP"),
                                      termination: "not_needed", desktopScope: .subscription, desktopManaged: false)
  try watchFiles.save(recreatedReceipt, to: watchFiles.receiptURL)
  let recreateDeadline = Date().addingTimeInterval(1.5)
  while !(watchController.guardCheckedAt == recreatedReceipt.checkedAt && watchController.lastDecision.reason == .countryMismatch) {
    require(Date() < recreateDeadline, "directory watcher must re-attach after delayed directory recreation well before the 5s timer")
    try await Task.sleep(nanoseconds: 25_000_000)
  }

  // CLI-only identity change must not reset desktop usage cooldown or report desktop credential change.
  let cliOnlyStore = Store(demo: true)
  let cliNow = Date()
  cliOnlyStore.usageRefreshPolicy.began(profile: cliOnlyStore.current, now: cliNow)
  _ = cliOnlyStore.applyLocalAccountObservation(LocalAccountObservation(desktopAccountID: "acct-1", fingerprint: "fp-1",
                                                                        cliIdentityFingerprint: "cli-1", desktopFingerprint: "desk-1"))
  let desktopChangedAfterCLI = cliOnlyStore.applyLocalAccountObservation(LocalAccountObservation(desktopAccountID: "acct-1", fingerprint: "fp-2",
                                                                                                 cliIdentityFingerprint: "cli-2", desktopFingerprint: "desk-1"))
  require(!desktopChangedAfterCLI, "CLI-only identity change must not report desktop credential change")
  require(!cliOnlyStore.usageRefreshPolicy.shouldRequest(profile: cliOnlyStore.current, sampledAt: nil, resetsAt: [],
                                                         active: true, trigger: .periodic, now: cliNow.addingTimeInterval(15)),
          "CLI-only identity change must not bypass the 60s desktop usage cooldown")
  require(cliOnlyStore.usageRefreshPolicy.shouldRequest(profile: cliOnlyStore.current, sampledAt: nil, resetsAt: [],
                                                        active: true, trigger: .periodic, now: cliNow.addingTimeInterval(60)),
          "desktop usage cooldown expires cleanly at 60s")

  let store = Store(demo: true)
  let before = store.profiles[0].snapshot?.email
  require(store.cliStatus == .matched, "demo begins with explicit matching fixture")
  await store.switchTo("Business")
  require(store.current == "Business" && store.cliProfile == "Business" && store.cliStatus == .matched,
          "normal desktop switching makes the default terminal login follow the account")
  require(store.cliEmail == store.profiles[1].snapshot?.email && store.cliEmail != before, "the terminal now shows the target account")
  await store.switchTo("Personal")
  require(store.cliEmail == before && store.cliProfile == "Personal", "demo round trip returns to source fixture")
  let retainedCLI = store.cliProfile
  let retainedEmail = store.cliEmail
  store.desktopOnlyOffer = DesktopOnlySwitchOffer(source: "Personal", target: "Business", reason: "fixture legacy login")
  await store.confirmDesktopOnlySwitch()
  require(store.current == "Business" && store.cliProfile == "Business" && store.cliStatus == .matched, "the confirmed switch also makes the terminal follow the account")
  require(store.desktopOnlyOffer == nil && store.cliEmail != retainedEmail, "the confirmed switch clears the offer and shows the target account")
  await store.verifyDefaultCLI()
  require(store.cliStatus == .matched && store.cliProfile == "Business", "explicit verify confirms the followed login")
  store.desktopOnlyOffer = DesktopOnlySwitchOffer(source: "Personal", target: "Side Project", reason: "stale fixture")
  await store.confirmDesktopOnlySwitch()
  require(store.current == "Business" && store.cliProfile == "Business", "stale choice cannot switch")
  store.desktopOnlyOffer = DesktopOnlySwitchOffer(source: "Business", target: "Personal", reason: "blocked fixture")
  store.protection.disable()
  await store.confirmDesktopOnlySwitch()
  require(store.current == "Business" && store.cliProfile == "Business", "a confirmed switch still requires network and guard gate")
  store.cliProfile = "Personal"; store.cliStatus = .different
  require(store.canSyncDefaultCLI, "a passive mismatch offers the manual sync without changing login")
  await store.syncDefaultCLI()
  require(store.cliProfile == "Personal" && store.cliStatus == .different, "manual sync honors the CLI gate")
  await store.protection.enable()
  await store.syncDefaultCLI()
  require(store.current == "Business" && store.cliProfile == "Business" && !store.canSyncDefaultCLI,
          "manual sync fixes the default login without switching the desktop")
  store.cliStatus = .different; store.defaultCLISyncNeedsReview = true
  require(!store.canSyncDefaultCLI, "unconfirmed rollback suppresses the sync action")
  store.defaultCLISyncNeedsReview = false; store.cliStatus = .needsLogin; store.cliRecoverableForCurrent = false
  require(!store.canSyncDefaultCLI, "signed-out default without recoverable login does not show sync banner")
  store.cliRecoverableForCurrent = true
  require(store.canSyncDefaultCLI, "signed-out default with recoverable backup or isolated login offers one-click sync")
  store.cliRecoverableForCurrent = false; store.cliStatus = .matched
  store.protection.disable()
  require(store.followNotice(target: "Design", restoration: .needsLogin, previousTerminals: 2)
          == "桌面已切换；Design 还没有保存的终端登录，默认终端仍是上一个账号。请在终端里登录该账号。 还有 2 个终端进程在运行，未被关闭。",
          "switch notice names the account without a saved login and reports old terminals without closing them")
  require(AppLocalization.text("switch.followOldTerminals", language: "en", arguments: ["count": "2", "target": "Design"]).contains("were not closed"),
          "old-terminal notice is localized")
  require(store.followNotice(target: "Design", restoration: .verifiedLogin, previousTerminals: 0) == nil, "a clean follow shows no banner")
  await store.moveTerminal(to: "Business")
  require(store.cliProfile == "Business", "manual CLI synchronization is blocked while protection is off")
  await store.protection.enable()
  await store.moveTerminal(to: "Business")
  require(store.cliProfile == "Business" && store.cliStatus == .matched, "manual synchronization follows the CLI gate")
  let credentialsRoot = root.appendingPathComponent("isolated-default-cli")
  try FileManager.default.createDirectory(at: credentialsRoot, withIntermediateDirectories: true)
  let credentialsURL = credentialsRoot.appendingPathComponent(".credentials.json")
  let fakeOAuth = try CLIJSON.encode(["accessToken": "fixture-file-token", "refreshToken": "fixture-refresh"])
  try CLIPrivateFile.write(CLIJSON.replacing(nil, key: "claudeAiOauth", with: fakeOAuth), to: credentialsURL)
  var isolatedSecrets: [String: Data] = [:]
  let fileLogin = NativeCLIStorage(identity: credentialsRoot.appendingPathComponent("identity.json"), marker: credentialsRoot.appendingPathComponent("marker"), credentialFile: credentialsURL,
      secretReader: { isolatedSecrets[$0 + "/" + $1] }, secretWriter: { isolatedSecrets[$0 + "/" + $1] = $2 })
  require(try CLIJSON.field(fileLogin.readCredentials(), key: "claudeAiOauth") == fakeOAuth, "native adapter reads only fixture file credentials with injected Keychain")
  try fileLogin.writeBackup("Fixture", data: Data("{}".utf8))
  require(try fileLogin.readBackup("Fixture") == Data("{}".utf8), "file-sourced login backup uses isolated secret repository")
  let replacement = try CLIJSON.replacing(nil, key: "claudeAiOauth", with: CLIJSON.encode(["accessToken": "fixture-replacement"]))
  try fileLogin.writeCredentials(replacement)
  require(try CLIPrivateFile.read(credentialsURL) == replacement, "native adapter updates default file source without creating primary credentials")
  require(!isolatedSecrets.keys.contains { $0.hasPrefix(cliService + "/") }, "file path does not silently move login into another store")
  let identityFile = root.appendingPathComponent("isolated-identity.json")
  let markerFile = root.appendingPathComponent("isolated-marker")
  let fileAdapter = NativeCLIStorage(identity: identityFile, marker: markerFile)
  require(try fileAdapter.readIdentityDocument() == nil, "genuinely missing identity file")
  try fileAdapter.writeIdentityDocument(Data("{}".utf8)); try fileAdapter.writeMarker("fixture")
  require(try fileAdapter.readMarker() == "fixture", "marker adapter in temporary root")
  require((try FileManager.default.attributesOfItem(atPath: identityFile.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600, "identity document remains private")
  try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: identityFile.path)
  var denied = false
  do { _ = try fileAdapter.readIdentityDocument() } catch { denied = true }
  require(denied, "permission denial is not missing login")
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: identityFile.path)
  try fileAdapter.writeIdentityDocument(nil); try fileAdapter.writeMarker(nil)
  require(try fileAdapter.readIdentityDocument() == nil && fileAdapter.readMarker() == nil, "temporary files can be restored to absent")
  let desktopFixture = root.appendingPathComponent("desktop-fixture")
  try FileManager.default.createDirectory(at: desktopFixture, withIntermediateDirectories: true)
  let sourceConfig = desktopFixture.appendingPathComponent("config.json")
  let reader = DesktopTokenReader(secretProvider: { Data("fixture-secret".utf8) })
  require(try await reader.read(directory: desktopFixture) == nil, "missing desktop config is explicit absence")
  try JSONSerialization.data(withJSONObject: ["oauth:tokenCacheV2": "djEwSrospCyl4cv7QqCVRvA38J7NacG9Jc+5WvvH+TOD+ATgAMH/Y7vHThEbpksvJ59iP+LaVgiXDyT60Xm3TxOzEtrN2HFDwlxIST89w6N2i/CxzIVHueysMVH0E8mQuCZp"]).write(to: sourceConfig)
  require(try await reader.read(directory: desktopFixture) == "fixture-desktop-token", "retained Electron v10 format matches independent OpenSSL fixture")
  let mixedCache: [String: Any] = [
   "version": 2,
   "revoked": NSNull(),
   "org:user:profile": ["token": "fixture-mixed-token", "expiresAt": 4_102_444_800_000]
  ]
  require(try DesktopTokenReader.extractProfileToken(from: mixedCache, allowExpired: false, now: 1_700_000_000_000) == "fixture-mixed-token",
          "desktop token cache tolerates non-dictionary metadata and null entries alongside user:profile tokens")
  let nestedCache: [String: Any] = [
   "entries": [["scopes": ["user:profile", "user:inference"], "accessToken": "fixture-nested-token", "expiresAt": 4_102_444_800_000]]
  ]
  require(try DesktopTokenReader.extractProfileToken(from: nestedCache, allowExpired: false, now: 1_700_000_000_000) == "fixture-nested-token",
          "desktop token cache extracts nested or array-shaped user:profile entries")
  let edgeCache: [String: Any] = [
   "bool:user:profile": ["token": "bad-bool", "expiresAt": true],
   "nan:user:profile": ["token": "bad-nan", "expiresAt": Double.nan],
   "inf:user:profile": ["token": "bad-inf", "expiresAt": Double.infinity],
   "empty:user:profile": ["token": "", "expiresAt": 4_102_444_800_000],
   "expired:user:profile": ["token": "expired-token", "expiresAt": 1_600_000_000_000],
   "valid:user:profile": ["token": "valid-token", "accessToken": "alt-token", "expiresAt": 4_102_444_800_000],
   "deep": ["l2": ["l3": ["l4": ["l5": ["l6:user:profile": ["token": "too-deep", "expiresAt": 4_200_000_000_000]]]]]]
  ]
  require(try DesktopTokenReader.extractProfileToken(from: edgeCache, allowExpired: false, now: 1_700_000_000_000) == "valid-token",
          "desktop token cache rejects boolean/NaN/Infinity/empty/depth-5/expired entries and prefers token over accessToken")
  var scalarRejected = false
  do { _ = try DesktopTokenReader.extractProfileToken(from: "scalar-root", allowExpired: false, now: 1_700_000_000_000) } catch { scalarRejected = true }
  require(scalarRejected, "scalar tokenCacheV2 root is still rejected as incompatible")
  try JSONSerialization.data(withJSONObject: ["oauth:tokenCacheV2": "djEw"]).write(to: sourceConfig)
  var malformedRejected = false
  do { _ = try await reader.read(directory: desktopFixture) } catch { malformedRejected = true }
  require(malformedRejected, "empty ciphertext rejected before buffer access")
  try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sourceConfig.path)
  var desktopDenied = false
  do { _ = try await reader.read(directory: desktopFixture) } catch { desktopDenied = true }
  require(desktopDenied, "unreadable desktop data is not signed out")
  try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sourceConfig.path)
  let transferFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: transferFixture.1) }
  let transferStore = Store(demo: true)
  let transfer = SessionTransferController(store: transferStore, testEnvironment: transferFixture.0)
  func settled(_ controller: SessionTransferController) async throws {
   for _ in 0..<100 {
    await Task.yield()
    if !controller.isWorking { return }
    try await Task.sleep(nanoseconds: 5_000_000)
   }
   preconditionFailure("transfer fixture did not settle")
  }
  func chooseBusinessToPersonal(_ controller: SessionTransferController) async throws {
   await controller.refresh()
   controller.setSource("profile:Business"); try await settled(controller)
   controller.setTarget("profile:Personal"); try await settled(controller)
  }
  await transfer.refresh()
  require(transfer.sourceID == "profile:Personal" && transfer.targetID.isEmpty && !transfer.canCopy,
          "first entry starts at the current account and requires an explicit destination")
  try await chooseBusinessToPersonal(transfer)
  let originalSessionTitles = Dictionary(uniqueKeysWithValues: transfer.rows.map { ($0.id, $0.title) })
  require(transfer.rows.contains { $0.title == "设置面板排版整理" && $0.cwd == "/demo/atlas" }, "native controller exposes concrete session title/project")
  require(transfer.picked == ["local_ui.json", "local_api.json"] && transfer.updateExisting,
          "native default selects a safe addition and the same-session progress update")
  transfer.setUpdates(false); try await settled(transfer)
  require(transfer.picked == ["local_ui.json"], "add-only selection remains available as an explicit narrow choice")
  transfer.setPicked("local_ui.json", selected: true)
  await transfer.copySelected(); try await settled(transfer)
  require(transfer.lastOperation?.canUndo == true && transfer.confirmation == nil, "add-only native action uses actual temp engine without extra dialog")
  require(transfer.isShowingCopyResult && !transfer.canCopy && !transfer.canExport,
          "a completed copy is a result phase, not a zero-selection start form")
  require(transfer.visibleRows.count == originalSessionTitles.count
          && transfer.resultItem(for: transfer.visibleRows.first { $0.id == "local_ui.json" }!)?.kind == .add,
          "the same list keeps all source sessions and marks only the actual copied item")
  require(Dictionary(uniqueKeysWithValues: transfer.rows.map { ($0.id, $0.title) }) == originalSessionTitles,
          "copy completion retains every concrete source session, including now-synchronized rows")
  require(transfer.lastOperation?.items.first?.title == "设置面板排版整理" && transfer.lastOperation?.items.first?.cwd == "/demo/atlas",
          "completion data retains the copied session title and project without requiring backup presentation")
  let reopenedTransfer = SessionTransferController(store: transferStore, testEnvironment: transferFixture.0)
  try await chooseBusinessToPersonal(reopenedTransfer)
  require(reopenedTransfer.lastOperation?.items.first?.title == "设置面板排版整理" && reopenedTransfer.rows.count == originalSessionTitles.count,
          "reopening the copy page retains the receipt's concrete session and the full source list")
  require(!reopenedTransfer.isShowingCopyResult && reopenedTransfer.resultItem(for: reopenedTransfer.rows.first!) == nil,
          "a cold controller does not apply an unbound historical receipt to the current list")
  transfer.showBackup(); try await settled(transfer)
  require(transfer.backupItems.first?.title == "设置面板排版整理" && transfer.backupItems.first?.cwd == "/demo/atlas", "backup preview verifies actual temp files before showing concrete session metadata")
  transfer.dismissBackup()
  require(transfer.rows.first { $0.id == "local_ui.json" }?.selectable == false, "copied session is immediately deduplicated")
  transfer.requestUndo(); transfer.dismissConfirmation(); await transfer.confirmAction(); try await settled(transfer)
  require(transfer.lastOperation?.canUndo == false && transfer.rows.first { $0.id == "local_ui.json" }?.selectable == true, "native alert dismissal cannot consume pending undo")
  require(!transfer.isShowingCopyResult, "undo does not leave the list marked as successfully copied")
  transfer.setUpdates(true); try await settled(transfer)
  transfer.setPicked("local_api.json", selected: true)
  let targetIndex = transferFixture.0.endpoints.first { $0.id == "profile:Personal" }!.root.appendingPathComponent("claude-code-sessions/account-personal/org-personal/local_api.json")
  let progressBefore = try Data(contentsOf: targetIndex)
  await transfer.copySelected()
  let pendingTargetBytes = try Data(contentsOf: targetIndex)
  require(transfer.confirmation != nil && pendingTargetBytes == progressBefore, "covering update requires explicit confirmation before temp write")
  transfer.cancelConfirmation(); await transfer.confirmAction(); try await settled(transfer)
  require(try Data(contentsOf: targetIndex) == progressBefore, "cancelled confirmation cannot later commit")
  transfer.setPicked("local_api.json", selected: true); await transfer.copySelected()
  transfer.dismissConfirmation(); await transfer.confirmAction(); try await settled(transfer)
  let progressAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: targetIndex)) as! [String: Any]
  require(progressAfter["completedTurns"] as? Int == 28, "native confirmed update reaches same file engine")
  let unresolvedID = transfer.lastOperation!.id
  let receiptURL = transferFixture.0.backups.appendingPathComponent(unresolvedID + "/receipt.json")
  var unresolvedDocument = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
  unresolvedDocument["state"] = "recoveryRequired"
  try JSONSerialization.data(withJSONObject: unresolvedDocument).write(to: receiptURL)
  await transfer.refresh()
  require(transfer.lastOperation?.needsRecovery == true && !transfer.canCopy, "unresolved journal is shown and blocks another copy")
  transfer.requestKeepCurrent(); transfer.cancelConfirmation(); await transfer.confirmAction()
  let stillUnresolved = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as! [String: Any]
  require(stillUnresolved["state"] as? String == "recoveryRequired", "cancel keep-current leaves journal unresolved")
  let targetBeforePreserve = try Data(contentsOf: targetIndex)
  transfer.requestKeepCurrent(); transfer.dismissConfirmation(); await transfer.confirmAction(); try await settled(transfer)
  let targetAfterPreserve = try Data(contentsOf: targetIndex)
  require(transfer.lastOperation?.needsRecovery == false && transfer.statusMessage?.contains("未执行恢复") == true && targetAfterPreserve == targetBeforePreserve, "explicit keep-current ends only journal and reports no recovery")
  transfer.setTarget("api"); try await settled(transfer)
  require(transfer.targetSpaces.count == 2 && transfer.targetSpaceID.isEmpty && transfer.picked.isEmpty, "API multi-space never guesses or retains old selection")
  require(transfer.targetSpaces.allSatisfy { !$0.matchesProfile && $0.count == 0 && $0.title == nil },
          "empty API spaces remain available and do not inherit the desktop profile identity")
  var spacePreviewEnvironment = transferFixture.0
  spacePreviewEnvironment.savedIdentities = ["profile:Personal": CLIIdentity(accountID: "account-personal", organizationID: "org-personal", email: nil)]
  let cliNamesDocument = transferFixture.1.appendingPathComponent(".claude.json")
  try JSONSerialization.data(withJSONObject: ["oauthAccount": ["accountUuid": "account-personal",
    "organizationUuid": "org-personal", "displayName": "Demo User", "organizationName": "Demo Studio",
    "emailAddress": "fixture@example.invalid"]]).write(to: cliNamesDocument)
  spacePreviewEnvironment.cliMetadataDocument = cliNamesDocument
  let sessionsRoot = targetIndex.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  for path in ["account-personal/org-old", "account-other/org-personal"] {
   try FileManager.default.createDirectory(at: sessionsRoot.appendingPathComponent(path), withIntermediateDirectories: true)
  }
  try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: targetIndex.path)
  let spacePreview = SessionTransferController(store: transferStore, testEnvironment: spacePreviewEnvironment)
  await spacePreview.refresh()
  spacePreview.setTarget("profile:Personal"); try await settled(spacePreview)
  let exactSpace = spacePreview.targetSpaces.filter(\.matchesProfile)
  require(exactSpace.count == 1 && exactSpace.first?.title == "接口异常与重试处理" && exactSpace.first?.count == 4,
          "only a full account and organization match gets the profile label and the local index preview (including parked fork branch)")
  require(exactSpace.first?.profileName == "Personal" && exactSpace.first?.accountName == "Demo User"
          && exactSpace.first?.organizationName == "Demo Studio", "a named space shows the saved profile and matching local names")
  require(spacePreview.targetSpaces.first(where: { $0.space.organization == "org-old" })?.accountName == "Demo User"
          && spacePreview.targetSpaces.filter { !$0.matchesProfile }.allSatisfy { $0.organizationName == nil && $0.profileName == nil },
          "an account name may identify its group without reusing an organization or profile name for another space")
  require(spacePreview.targetSpaces.count == 3 && spacePreview.targetSpaceID == exactSpace.first?.id,
          "unique exact account+organization match auto-selects the profile's Code space so preview loads immediately")
  require(spacePreview.targetSpaces.filter { $0.space.account == "account-personal" }
            .allSatisfy { $0.accountEmail == "fixture@example.invalid" }
          && spacePreview.targetSpaces.filter { $0.space.account != "account-personal" }
            .allSatisfy { $0.accountEmail == nil },
          "email belongs to the matching account only, never another local account")
  var conflictingNames = spacePreviewEnvironment
  conflictingNames.savedIdentities["profile:Personal"] = CLIIdentity(accountID: "account-personal",
      organizationID: "org-personal", email: "other@example.invalid")
  let conflictedSpaces = await SessionTransferWorker().load(conflictingNames)
  require(conflictedSpaces.options["profile:Personal"]?.allSatisfy { $0.accountEmail == nil } == true,
          "conflicting known email values remain unknown rather than picking a plausible identity")
  let blockedFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: blockedFixture.1) }
  let blockedEnv = SessionTransferEnvironment(endpoints: blockedFixture.0.endpoints, activeEndpointIDs: ["profile:Personal"], transcripts: blockedFixture.0.transcripts, backups: blockedFixture.0.backups)
  let blockedTransfer = SessionTransferController(store: Store(demo: true), testEnvironment: blockedEnv, worker: SessionTransferWorker(runningProbe: { true }))
  try await chooseBusinessToPersonal(blockedTransfer); blockedTransfer.setPicked("local_ui.json", selected: true); await blockedTransfer.copySelected()
  blockedTransfer.dismissConfirmation(); await blockedTransfer.confirmAction()
  require(blockedTransfer.errorMessage?.contains("自行退出 Claude") == true && !FileManager.default.fileExists(atPath: blockedEnv.backups.path), "fake live-desktop gate prevents backup and target writes without querying real processes")
  let intentFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: intentFixture.1) }
  let intentController = SessionTransferController(store: Store(demo: true), testEnvironment: intentFixture.0,
   worker: SessionTransferWorker(runningProbe: { false }, beforePlan: { try? await Task.sleep(nanoseconds: 150_000_000) }))
  try await chooseBusinessToPersonal(intentController); intentController.setUpdates(false); try await settled(intentController)
  intentController.setPicked("local_ui.json", selected: true)
  let oldSourceID = intentController.sourceID, oldTargetID = intentController.targetID
  let inFlightCopy = Task { @MainActor in await intentController.copySelected() }
  for _ in 0..<50 { if intentController.isWorking { break }; await Task.yield() }
  intentController.setSource("api"); intentController.setTarget("api"); intentController.setUpdates(true)
  require(intentController.sourceID == oldSourceID && intentController.targetID == oldTargetID && !intentController.updateExisting, "in-flight planning freezes source target and update intent")
  await intentController.confirmAction()
  require(intentController.errorMessage?.contains("重新确认") == true && intentController.confirmation == nil, "busy confirmation reports failure and discards stale pending intent")
  await intentController.refresh()
  await inFlightCopy.value
  require(!FileManager.default.fileExists(atPath: intentFixture.0.backups.path) && intentController.statusMessage?.contains("重新复制") == true, "refreshed epoch discards the old asynchronous plan before any backup or write")
  let inactiveFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: inactiveFixture.1) }
  let inactiveEnv = SessionTransferEnvironment(endpoints: inactiveFixture.0.endpoints, activeEndpointIDs: ["api"], transcripts: inactiveFixture.0.transcripts, backups: inactiveFixture.0.backups)
  let inactiveController = SessionTransferController(store: Store(demo: true), testEnvironment: inactiveEnv,
   worker: SessionTransferWorker(runningProbe: { throw SafetyError("probe must not run for parked target") }))
  try await chooseBusinessToPersonal(inactiveController); inactiveController.setPicked("local_ui.json", selected: true); await inactiveController.copySelected()
  inactiveController.dismissConfirmation(); await inactiveController.confirmAction()
  require(inactiveController.lastOperation?.canUndo == true, "parked target does not query or stop a running desktop")
  let exportFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: exportFixture.1) }
  let exportController = SessionTransferController(store: Store(demo: true), testEnvironment: exportFixture.0, commandURL: URL(fileURLWithPath: "/usr/bin/true"))
  try await chooseBusinessToPersonal(exportController); exportController.setPicked("local_ui.json", selected: true)
  let directInstructions = await exportController.generateInstructions()
  require(directInstructions?.contains("plan --request") == true && exportController.handoffInformation == nil && exportController.confirmation == nil, "direct instruction generation returns text without presenting any modal")
  require(!FileManager.default.fileExists(atPath: exportFixture.0.backups.path) && exportController.picked == ["local_ui.json", "local_api.json"], "direct generation never starts import or consumes selected sessions")
  exportController.dismissConfirmation(); await exportController.exportInstructions()
  require(exportController.handoffInformation?.contains("plan --request") == true && exportController.handoffInformation?.contains("apply --request") == true, "handoff contains commands for the explicitly injected fixture helper without executing it")
  require(!FileManager.default.fileExists(atPath: exportFixture.0.backups.path) && exportController.picked.contains("local_ui.json"), "export never starts copy or consumes selection")
  exportController.dismissHandoff(); require(exportController.handoffInformation == nil, "closing handoff is presentation only")
  let requestFolder = exportFixture.1.appendingPathComponent("session-transfer-requests")
  let exported = try FileManager.default.contentsOfDirectory(at: requestFolder, includingPropertiesForKeys: nil)
  let request = try SessionTransferRequest.load(from: exported[0]); _ = try request.checkedPlan()
  require(request.selected == ["local_api.json", "local_chain.json", "local_ui.json"] && request.updateExisting == true
          && request.forkResolutions?["local_chain.json"] == .keepTarget,
          "local request preserves the exact selected additions, updates, and fork resolutions")
  let missingHelperController = SessionTransferController(store: Store(demo: true), testEnvironment: exportFixture.0, commandURL: exportFixture.1.appendingPathComponent("missing-helper"))
  try await chooseBusinessToPersonal(missingHelperController)
  let missingInstructions = await missingHelperController.generateInstructions()
  require(missingInstructions == nil && missingHelperController.errorMessage?.contains("未找到备用复制工具") == true && missingHelperController.handoffInformation == nil, "failed direct generation returns no clipboard text and no preview")
  require(!missingHelperController.isWorking && missingHelperController.picked == ["local_ui.json", "local_api.json"], "failure resets processing and preserves the user's selection")
  for scenario in ["recovery", "conflict"] {
   let fixture = try SessionTransferDemo.environment(scenario: scenario)
   defer { try? FileManager.default.removeItem(at: fixture.1) }
   let controller = SessionTransferController(store: Store(demo: true), testEnvironment: fixture.0)
   try await chooseBusinessToPersonal(controller); require(controller.lastOperation?.needsRecovery == true, "native QA scenario has a real isolated unresolved journal")
   controller.requestRecovery(); controller.dismissConfirmation(); await controller.confirmAction()
   if scenario == "recovery" {
    require(controller.lastOperation?.state == .restored, "native recoverable fixture reaches restored with actual temp engine")
   } else {
    require(controller.errorMessage?.contains("新进展") == true && controller.lastOperation?.needsRecovery == true, "native conflict fixture remains locked and reports preserved external progress")
    controller.requestKeepCurrent(); controller.cancelConfirmation()
    require(controller.lastOperation?.needsRecovery == true, "cancel exception cannot unlock recovery")
    controller.requestKeepCurrent(); controller.dismissConfirmation(); await controller.confirmAction()
    require(controller.lastOperation?.state == .preserved, "explicit exception closes journal without claiming recovery")
   }
  }
  let returnStore = Store(demo: true); returnStore.current = "Business"
  var returnedFromCopy = 0; returnStore.onShowAccounts = { returnedFromCopy += 1 }
  let returnController = CopyWindow.controller(for: returnStore)
  returnController.setSource("profile:Business"); try await settled(returnController)
  returnController.setTarget("profile:Personal"); try await settled(returnController)
  await returnController.copySelected(); returnController.dismissConfirmation(); await returnController.confirmAction(); try await settled(returnController)
  require(returnController.lastOperation?.items.contains { $0.title == "设置面板排版整理" } == true,
          "the real copy-window controller retains the concrete copied session")
  let returnRoot = returnController.lastOperation!.backupURL.deletingLastPathComponent().deletingLastPathComponent()
  require(returnRoot.lastPathComponent.hasPrefix("claude-transfer-demo-"), "return-window fixture remains under its generated demo root")
  defer { try? FileManager.default.removeItem(at: returnRoot) }
  CopyWindow.returnToAccounts(returnStore)
  require(returnedFromCopy == 1 && returnStore.current == "Business",
          "returning from the actual copy-window path invokes navigation without switching the desktop account")
  let returnedController = CopyWindow.controller(for: returnStore)
  await returnedController.refresh()
  require(returnedController === returnController && returnedController.rows.count == 4
          && returnedController.lastOperation?.items.contains { $0.title == "设置面板排版整理" } == true,
          "returning and revisiting keeps the full source list and the persisted completion item")
  require(returnedController.isShowingCopyResult && returnedController.visibleRows.count == 4,
          "returning to the same copy window preserves its completed single-list snapshot")
  let resultFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: resultFixture.1) }
  let resultTargetIndex = resultFixture.0.endpoints[1].root.appendingPathComponent("claude-code-sessions/account-personal/org-personal/local_api.json")
  var resultTarget = try JSONSerialization.jsonObject(with: Data(contentsOf: resultTargetIndex)) as! [String: Any]
  resultTarget["title"] = "目标中的自定义会话名"
  try JSONSerialization.data(withJSONObject: resultTarget).write(to: resultTargetIndex)
  let resultStore = Store(demo: true); resultStore.current = "Business"
  let resultController = SessionTransferController(store: resultStore, testEnvironment: resultFixture.0)
  try await chooseBusinessToPersonal(resultController)
  resultController.setUpdates(true); try await settled(resultController)
  resultController.query = "设置"
  await resultController.copySelected(); await resultController.confirmAction(); try await settled(resultController)
  require(resultController.isShowingCopyResult && resultController.query.isEmpty && resultController.visibleRows.count == 4,
          "completion clears the old search and shows one full snapshot rather than hiding selected sessions")
  let copiedUpdateRow = resultController.visibleRows.first { $0.id == "local_api.json" }!
  require(resultController.resultItem(for: copiedUpdateRow)?.title == "目标中的自定义会话名"
          && resultController.resultItem(for: copiedUpdateRow)?.kind == .update,
          "completed rows expose the actual retained destination title and update result")
  require(resultController.resultItem(for: resultController.visibleRows.first { $0.id == "local_deploy.json" }!) == nil,
          "a skipped target-ahead session cannot be labelled as copied")
  resultController.query = "自定义会话名"
  require(resultController.visibleRows.map(\.id) == ["local_api.json"],
          "result search finds the displayed destination title as well as the original source title")
  resultController.query = ""
  let extraSource = resultFixture.0.endpoints[0].root.appendingPathComponent("claude-code-sessions/account-business/org-team/local_later.json")
  try JSONSerialization.data(withJSONObject: ["sessionId":"logical-later", "cliSessionId":"cli-later", "title":"复制完成后新增的会话", "cwd":"/demo/atlas", "completedTurns":1, "lastActivityAt":Date().timeIntervalSince1970 * 1000]).write(to: extraSource)
  try Data("FICTIONAL TRANSCRIPT ONLY\n".utf8).write(to: resultFixture.0.transcripts.appendingPathComponent("demo-project/cli-later.jsonl"))
  await resultController.refresh()
  require(resultController.rows.count == 5 && resultController.visibleRows.count == 4 && resultController.isShowingCopyResult,
          "a quiet refresh keeps the finished operation stable while new live sessions wait for another copy")
  resultController.beginAnotherCopy(); try await settled(resultController)
  require(!resultController.isShowingCopyResult && resultController.visibleRows.count == 5
          && resultController.picked == ["local_later.json"] && resultController.query.isEmpty,
          "continue-copy explicitly returns to preparation with fresh missing sessions only")
  resultController.setTarget("api"); try await settled(resultController)
  require(!resultController.isShowingCopyResult && resultController.resultItem(for: copiedUpdateRow) == nil,
          "changing the destination cannot reuse old result badges")
  let filteredUpdatesFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: filteredUpdatesFixture.1) }
  let filteredUpdates = SessionTransferController(store: Store(demo: true), testEnvironment: filteredUpdatesFixture.0)
  try await chooseBusinessToPersonal(filteredUpdates)
  filteredUpdates.setUpdates(false); try await settled(filteredUpdates)
  filteredUpdates.query = "设置"
  filteredUpdates.setUpdates(true); try await settled(filteredUpdates)
  require(filteredUpdates.picked == ["local_ui.json"],
          "enabling updates under a project/session filter does not add hidden update candidates")
  filteredUpdates.query = ""; await filteredUpdates.refresh()
  require(filteredUpdates.picked == ["local_ui.json"],
          "clearing search does not silently select updates that were outside the explicit action")
  filteredUpdates.setUpdates(false); try await settled(filteredUpdates)
  filteredUpdates.query = "接口"
  filteredUpdates.setUpdates(true); try await settled(filteredUpdates)
  require(filteredUpdates.picked == ["local_ui.json", "local_api.json"],
          "enabling visible updates adds matching rows while retaining previously selected hidden rows")
  let observedScope = SessionTransferEnvironment(endpoints: filteredUpdatesFixture.0.endpoints,
   activeEndpointIDs: ["profile:Business"], transcripts: filteredUpdatesFixture.0.transcripts, backups: filteredUpdatesFixture.0.backups)
  let staleAccountStore = Store(demo: true)
  let observedDirection = SessionTransferController(store: staleAccountStore, testEnvironment: observedScope)
  await observedDirection.refresh()
  require(staleAccountStore.current == "Personal" && observedDirection.sourceID == "profile:Business"
          && observedDirection.currentEndpointID == "profile:Business",
          "default source follows the freshly bound active directory even before the main account observer catches up")
  let directionFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: directionFixture.1) }
  let directionStore = Store(demo: true); directionStore.current = "Business"
  let direction = SessionTransferController(store: directionStore, testEnvironment: directionFixture.0)
  await direction.refresh()
  require(direction.sourceID == direction.currentEndpointID && direction.targetID.isEmpty,
          "a copy-out flow starts at its current source, never an arbitrary parked account")
  direction.setTarget("profile:Personal"); try await settled(direction)
  let priorSourceSpace = direction.sourceSpaceID, priorTargetSpace = direction.targetSpaceID
  direction.swapDirection(); try await settled(direction)
  require(direction.sourceID == "profile:Personal" && direction.targetID == "profile:Business"
          && direction.sourceSpaceID == priorTargetSpace && direction.targetSpaceID == priorSourceSpace,
          "swapping direction carries the matching explicit spaces, not a stale old scope")
  await direction.refresh()
  require(direction.sourceID == "profile:Personal" && direction.targetID == "profile:Business",
          "refresh preserves a user's explicit reverse direction")
  let navigationStore = Store(demo: true); let previousAccount = navigationStore.current
  var returned = 0; navigationStore.onShowAccounts = { returned += 1 }
  navigationStore.returnToAccounts()
  require(returned == 1 && navigationStore.current == previousAccount, "return navigation calls panel callback without switching accounts")
  let selectionFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: selectionFixture.1) }
  let selection = SessionTransferController(store: Store(demo: true), testEnvironment: selectionFixture.0)
  try await chooseBusinessToPersonal(selection)
  require(selection.visibleRows.count == 4 && selection.visibleRows.filter(\.selectable).count == 2, "four visible sessions include one safe addition and one safe update")
  require(selection.picked == ["local_ui.json", "local_api.json"], "first valid load defaults to every safe addition and progress update")
  selection.selectAllVisible()
  require(selection.picked.isEmpty, "select-all on initially selected eligible rows clears them")
  selection.selectAllVisible()
  require(selection.picked == ["local_ui.json", "local_api.json"], "select-all never unlocks existing or conflicting sessions")
  selection.setPicked("local_ui.json", selected: false); await selection.refresh()
  require(selection.picked == ["local_api.json"], "normal refresh never silently reselects a user's deselected new session")
  selection.setSource(selection.sourceID); selection.setTarget(selection.targetID)
  selection.setSourceSpace(selection.sourceSpaceID); selection.setTargetSpace(selection.targetSpaceID)
  require(selection.picked == ["local_api.json"] && !selection.isWorking, "reselecting unchanged scope cannot reset explicit user deselection")
  selection.setUpdates(true); try await settled(selection)
  require(selection.picked == ["local_api.json"], "returning to safe updates does not reselect a deselected new session")
  selection.setPicked("local_api.json", selected: false); await selection.refresh()
  require(selection.picked.isEmpty, "ordinary refresh preserves a manually deselected update")
  selection.setPicked("local_ui.json", selected: true)
  selection.selectAllVisible()
  require(selection.picked == ["local_ui.json", "local_api.json"], "mixed selection becomes all eligible, without selecting ahead or conflicting rows")
  selection.query = "接口"
  selection.selectAllVisible()
  require(selection.picked == ["local_ui.json"], "filtered select-all clears only its visible eligible rows and retains hidden selection")
  selection.selectAllVisible()
  require(selection.picked == ["local_ui.json", "local_api.json"], "filtered select-all adds its visible eligible rows to existing hidden selection")
  selection.query = "no-such-session"
  selection.selectAllVisible()
  require(selection.picked == ["local_ui.json", "local_api.json"], "empty result select-all changes nothing")
  selection.setUpdates(false); try await settled(selection)
  require(selection.picked == ["local_ui.json"], "turning updates off removes only update selections")
  selection.setTarget("api"); try await settled(selection)
  require(selection.picked.isEmpty, "changing destination clears selection instead of copying an old scope")
  selection.query = ""
  selection.setUpdates(false); try await settled(selection)
  selection.setTargetSpace(selection.targetSpaces[0].id); try await settled(selection)
  require(selection.picked.count == 4 && selection.rows.allSatisfy { $0.kind == .add }, "new explicitly chosen API space defaults to missing sessions after resolving that scope")
  let datedFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: datedFixture.1) }
  let datedRoot = datedFixture.0.endpoints[0].root.appendingPathComponent("claude-code-sessions/account-business/org-team")
  try JSONSerialization.data(withJSONObject: ["sessionId": "logical-old", "cliSessionId": "cli-ui", "title": "120 天前的旧记录", "cwd": "/demo/old", "completedTurns": 4, "lastActivityAt": Date().addingTimeInterval(-120 * 86400).timeIntervalSince1970 * 1000]).write(to: datedRoot.appendingPathComponent("local_old.json"))
  let datedSelection = SessionTransferController(store: Store(demo: true), testEnvironment: datedFixture.0)
  try await chooseBusinessToPersonal(datedSelection)
  require(datedSelection.cutoffMode == .auto && datedSelection.inferredNewSinceDate != nil
          && datedSelection.picked == ["local_ui.json", "local_api.json"],
          "auto cutoff infers target's earliest active session and excludes older additions while keeping updates")
  require(datedSelection.rows.first(where: { $0.id == "local_old.json" })?.skippedByCutoff == true
          && datedSelection.hiddenOlderAdditionsCount == 1,
          "older additions appear explicitly as cutoff-skipped rows with reason")
  datedSelection.setNewSessionAge(90); try await settled(datedSelection)
  require(datedSelection.rows.first(where: { $0.id == "local_old.json" })?.skippedByCutoff == true
          && datedSelection.picked == ["local_ui.json", "local_api.json"],
          "90-day cutoff still excludes a 120-day addition without removing safe updates")
  datedSelection.setNewSessionAge(7); try await settled(datedSelection)
  require(datedSelection.rows.first(where: { $0.id == "local_old.json" })?.skippedByCutoff == true
          && !datedSelection.picked.contains("local_old.json"),
          "a short new-session window skips older additions explicitly without hiding existing updates")
  require(datedSelection.hiddenOlderAdditionsCount == 1, "the list reports how many older additions the date window skips")
  datedSelection.setPicked("local_api.json", selected: false)
  datedSelection.setNewSessionAge(90); try await settled(datedSelection)
  require(datedSelection.picked == ["local_ui.json"], "changing date scope preserves a manual update deselection")
  datedSelection.setNewSessionAge(nil); try await settled(datedSelection)
  require(datedSelection.picked == ["local_ui.json"], "returning to all dates does not reselect a cancelled update")
  require(datedSelection.rows.first(where: { $0.id == "local_old.json" })?.kind == .add
          && datedSelection.hiddenOlderAdditionsCount == 0,
          "clearing cutoff to all dates unlocks older additions")

  // Built-in wait-for-quit, Switcher profile lock, settle countdown, automatic verification, and cancel
  let waitFixture = try SessionTransferDemo.environment()
  defer { try? FileManager.default.removeItem(at: waitFixture.1) }
  let waitEnv = SessionTransferEnvironment(endpoints: waitFixture.0.endpoints, activeEndpointIDs: ["profile:Personal"],
      transcripts: waitFixture.0.transcripts, backups: waitFixture.0.backups)
  final class RunningBox: @unchecked Sendable { var running = true }
  let runningBox = RunningBox()
  let waitStore = Store(demo: true)
  let waitController = SessionTransferController(store: waitStore, testEnvironment: waitEnv,
      worker: SessionTransferWorker(runningProbe: { runningBox.running }),
      waitPollNanoseconds: 10_000_000, settleSeconds: 2, reopenSeconds: 3)
  try await chooseBusinessToPersonal(waitController)
  require(waitController.targetIsActive && waitController.desktopRunning, "active target reports running Claude Desktop")
  require(waitController.forkResolutions["local_chain.json"] == .keepTarget, "fork defaults to later branch")
  waitController.setForkResolution("local_chain.json", .takeSource)
  require(waitController.forkResolutions["local_chain.json"] == .takeSource, "user can override individual fork resolution")
  await waitController.copySelected()
  require(waitController.confirmation?.canWaitForQuit == true && waitController.confirmation?.parkedCount == 1,
          "active running target offers wait-for-quit and reports parked fork branch")
  waitController.waitForQuitAndSync()
  require(waitController.isWaitingForQuit && waitStore.busy != nil, "waiting for quit locks Switcher profile switching")
  waitController.cancelWaiting()
  require(!waitController.isWaitingForQuit && waitStore.busy == nil && !FileManager.default.fileExists(atPath: waitEnv.backups.path),
          "cancelling wait unlocks Switcher immediately with zero writes")
  await waitController.copySelected()
  waitController.waitForQuitAndSync()
  try await Task.sleep(nanoseconds: 30_000_000)
  // Simulate Claude Desktop touching target index metadata on exit (same scope, new before-hash).
  let flushedTargetFile = waitEnv.endpoints.first { $0.id == "profile:Personal" }!.root
      .appendingPathComponent("claude-code-sessions/account-personal/org-personal/local_chain.json")
  var flushedObj = try JSONSerialization.jsonObject(with: Data(contentsOf: flushedTargetFile)) as! [String: Any]
  flushedObj["lastWindowFlush"] = 1
  try JSONSerialization.data(withJSONObject: flushedObj, options: [.sortedKeys]).write(to: flushedTargetFile)
  runningBox.running = false
  try await waitUntil("wait-for-quit re-plans after quit flush, writes, and verifies") {
      !waitController.isWaitingForQuit && !waitController.isWorking && waitController.isShowingCopyResult
  }
  require(waitStore.busy == nil && waitController.lastVerification?.passed == true
          && waitController.lastOperation?.parkedCount == 1 && waitController.reopenCountdown > 0,
          "post-quit sync re-plans around quit-flush hash changes, writes with backup, passes verification, and starts reopen countdown")
  waitController.requestUndo(); waitController.dismissConfirmation(); await waitController.confirmAction(); try await settled(waitController)
  require(waitController.lastOperation?.state == .undone, "one-click undo cleanly reverts both overwritten and parked fork files")
  let continuationFixture = try SessionTransferDemo.environment(scenario: "continuation")
  defer { try? FileManager.default.removeItem(at: continuationFixture.1) }
  let continuing = SessionTransferController(store: Store(demo: true), testEnvironment: continuationFixture.0)
  try await chooseBusinessToPersonal(continuing)
  let chainRow = continuing.rows.first { $0.id == "local_chain.json" }
  require(chainRow?.kind == .update && chainRow?.continuation == true && chainRow?.selectable == true,
          "a verified segment continuation is offered as its own selectable kind")
  require(continuing.picked == ["local_ui.json", "local_api.json"], "segment continuation is never selected by default")
  let chainIndex = continuationFixture.0.endpoints.first { $0.id == "profile:Personal" }!.root.appendingPathComponent("claude-code-sessions/account-personal/org-personal/local_chain.json")
  let chainBefore = try Data(contentsOf: chainIndex)
  continuing.setPicked("local_chain.json", selected: true); await continuing.copySelected()
  let chainPending = try Data(contentsOf: chainIndex)
  require(continuing.confirmation?.continuationCount == 1 && continuing.confirmation?.items.first?.continuation == true
          && continuing.confirmation?.items.first?.id == "local_chain.json" && chainPending == chainBefore,
          "continuation is listed first in the confirmation and nothing is written before confirming")
  continuing.dismissConfirmation(); await continuing.confirmAction(); try await settled(continuing)
  let chainAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: chainIndex)) as! [String: Any]
  require(chainAfter["cliSessionId"] as? String == "cli-chain" && chainAfter["completedTurns"] as? Int == 130
          && continuing.lastOperation?.canUndo == true, "confirmed continuation reaches the same backed-up engine and stays undoable")
  var usageProfile = Profile(name: "missing", snapshot: nil, signedIn: true)
  require(usageProfile.usageState == .notRequested, "missing usage data is not automatically loading")
  usageProfile.blockUsageRefresh("fixture gate denied")
  require(usageProfile.usageState == .blocked && usageProfile.snapshot == nil, "blocked request ends in explicit blocked state without a fake spinner")
  usageProfile.beginUsageRefresh()
  require(usageProfile.usageState == .loading && usageProfile.error == nil, "loading begins only when a request is actually scheduled")
  usageProfile.finishUsageRefresh(.failure(SafetyError("fixture timeout")))
  require(usageProfile.usageState == .failed && usageProfile.error == "fixture timeout", "request failure cannot remain loading")
  let freshSnapshot = Snapshot(fetchedAt: Date())
  usageProfile.finishUsageRefresh(.success(freshSnapshot))
  require(usageProfile.usageState == .loaded && usageProfile.live, "successful live request is explicitly distinguished from cache")
  usageProfile.blockUsageRefresh("fixture protection unavailable")
  require(usageProfile.snapshot != nil && !usageProfile.live && usageProfile.usageState == .blocked, "blocked refresh retains cache but does not claim live data")
  usageProfile.beginUsageRefresh(); usageProfile.finishUsageRefresh(nil)
  require(!usageProfile.signedIn && usageProfile.usageState == .notRequested, "confirmed absence of login terminates loading")
  let languageStore = Store(demo: true)
  let usageClock = Date(timeIntervalSince1970: 1_700_000_000)
  let futureReset = usageClock.addingTimeInterval(3660)
  do {
   var quotaSample = languageStore.profiles[0].snapshot!
   quotaSample.fetchedAt = usageClock
   quotaSample.session = nil
   quotaSample.weekly = Window(used: 39, resetsAt: futureReset)
   let weeklyOnly = QuotaPresentation(snapshot: quotaSample, state: .loaded, language: "zh", now: usageClock)
   require(weeklyOnly.windows.count == 1 && weeklyOnly.windows.first?.0 == "usage.weekly"
           && left(weeklyOnly.windows.first?.1) == 61 && weeklyOnly.caption == nil,
           "weekly-only allowance shows remaining percent without a fabricated five-hour reading")
   quotaSample.session = Window(used: 30, resetsAt: usageClock)
   let partial = QuotaPresentation(snapshot: quotaSample, state: .loaded, language: "zh", now: usageClock)
   require(!partial.historical && recordedReset(usageClock, language: "zh", now: usageClock) == "待刷新",
           "a single expired window does not invalidate another current allowance")
   quotaSample.weekly?.resetsAt = usageClock
   let past = QuotaPresentation(snapshot: quotaSample, state: .cached, language: "zh", now: usageClock)
   require(past.historical
           && past.caption == ago(usageClock, language: "zh", now: usageClock)
           && past.windows.count == 2,
           "two past windows keep the last percentages with an age-only historical caption")
   require(past.titleForWindow("usage.weekly", expired: true, language: "zh") == "每周"
           && partial.titleForWindow("usage.weekly", expired: false, language: "zh") == "本周剩余",
           "only current quota carries a current-week label")
   quotaSample.weekly?.resetsAt = futureReset
   quotaSample.fetchedAt = usageClock.addingTimeInterval(-600)
   let old = QuotaPresentation(snapshot: quotaSample, state: .cached, language: "en", now: usageClock)
   require(old.historical && old.caption?.contains("10m ago") == true,
           "the data age uses this account's own sampling time independent of a future reset")
   quotaSample.fetchedAt = .distantPast
   require(QuotaPresentation(snapshot: quotaSample, state: .cached, language: "zh", now: usageClock).caption
           == appText("usage.oldUnknown", language: "zh"), "placeholder dates cannot appear as real data ages")
   quotaSample.fetchedAt = usageClock
   for unavailable in [ProfileUsageState.failed, .blocked, .loginRequired] {
    require(QuotaPresentation(snapshot: quotaSample, state: unavailable, language: "en", now: usageClock).historical,
            "a failed or blocked refresh cannot imply a live reading")
   }
  }
  require(countdown(futureReset, language: "zh", now: usageClock)
          != countdown(futureReset, language: "zh", now: usageClock.addingTimeInterval(60)),
          "a minute display tick changes a future reset countdown without fetching another usage sample")
  require(ago(usageClock.addingTimeInterval(-119), language: "en", now: usageClock)
          != ago(usageClock.addingTimeInterval(-119), language: "en", now: usageClock.addingTimeInterval(60)),
          "cache age advances on the display clock independently of data refresh")
  for language in ["zh", "en"] {
   let pendingReset = appText("format.resetPassed", language: language)
   require(countdown(usageClock.addingTimeInterval(-1), language: language, now: usageClock) == pendingReset
           && weeklyReset(usageClock.addingTimeInterval(-1), language: language, now: usageClock) == pendingReset
           && weekdayTime(usageClock.addingTimeInterval(-1), language: language, now: usageClock) == pendingReset,
           "expired five-hour and weekly deadlines do not masquerade as future reset dates")
  }
  require(countdown(nil, language: "zh", now: usageClock) == appText("format.resetUnknown", language: "zh"),
          "a missing server reset time is not invented by the display clock")
  let apiCacheStore = Store(demo: true)
  let originalUsageRead = Date(timeIntervalSince1970: 1_700_000_000)
  apiCacheStore.lastRefresh = originalUsageRead
  let usageSnapshotEncoder = JSONEncoder()
  usageSnapshotEncoder.outputFormatting = [.sortedKeys]
  let originalUsageSnapshots = try apiCacheStore.profiles.map { try usageSnapshotEncoder.encode($0.snapshot) }
  let originalUsageIdentity = apiCacheStore.current
  let usageName = apiCacheStore.profiles[0].name
  apiCacheStore.acceptSubscriptionUsageResult(.failure(SafetyError("fixture usage failure")), for: usageName, contextUnchanged: true)
  require(apiCacheStore.lastRefresh == originalUsageRead, "a failed subscription usage query never fabricates a data refresh timestamp")
  require(try apiCacheStore.profiles.map { try usageSnapshotEncoder.encode($0.snapshot) } == originalUsageSnapshots,
          "failed queries preserve usage percentages and server reset timestamps")
  require(apiCacheStore.profiles[0].usageState == .failed && apiCacheStore.current == originalUsageIdentity,
          "failed usage reads retain the original account identity and an explicit failure state")
  var updatedUsage = apiCacheStore.profiles[0].snapshot!
  updatedUsage.fetchedAt = originalUsageRead.addingTimeInterval(3600)
  apiCacheStore.acceptSubscriptionUsageResult(.success(updatedUsage), for: usageName, contextUnchanged: true)
  require(apiCacheStore.lastRefresh == updatedUsage.fetchedAt && apiCacheStore.profiles[0].usageState == .loaded,
          "successful subscription usage reads advance the data timestamp regardless of desktop billing mode")
  var unrelatedUsage = updatedUsage
  unrelatedUsage.fetchedAt = updatedUsage.fetchedAt.addingTimeInterval(3600)
  apiCacheStore.acceptSubscriptionUsageResult(.success(unrelatedUsage), for: usageName, contextUnchanged: false)
  require(apiCacheStore.lastRefresh == updatedUsage.fetchedAt && apiCacheStore.profiles[0].snapshot?.fetchedAt == updatedUsage.fetchedAt,
          "a profile change during the query rejects the old response without replacing cache or update time")
  let languageController = SessionTransferController(store: languageStore, testEnvironment: selectionFixture.0)
  let officialHome = root.appendingPathComponent("official-usage-home")
  let officialCommand = officialHome.appendingPathComponent(".local/bin/claude")
  try FileManager.default.createDirectory(at: officialCommand.deletingLastPathComponent(), withIntermediateDirectories: true)
  let nativeSampleDate = Date(timeIntervalSince1970: 1_700_000_000)
  func nativeUsageDocument(_ account: String, cached: Bool) throws -> Data {
   var value: [String: Any] = ["oauthAccount": ["accountUuid": account, "organizationUuid": "demo-org-Personal", "emailAddress": "fixture@example.test"]]
   if cached {
    value["cachedUsageUtilization"] = ["accountUuid": account, "fetchedAtMs": nativeSampleDate.timeIntervalSince1970 * 1000,
       "utilization": ["five_hour": ["utilization": 31, "resets_at": NSNull()], "seven_day": ["utilization": 42, "resets_at": NSNull()]]]
   }
   return try CLIJSON.encode(value)
  }
  let nativeDocument = officialHome.appendingPathComponent(".claude.json")
  try nativeUsageDocument("demo-account-Personal", cached: false).write(to: nativeDocument)
  let nativeReply = String(decoding: try nativeUsageDocument("demo-account-Personal", cached: true), as: UTF8.self)
  let nativeProgram = "#!/bin/sh\n[ \"$1\" = -p ] && [ \"$2\" = /usage ] || exit 4\n[ -z \"$ANTHROPIC_API_KEY$ANTHROPIC_BASE_URL\" ] || exit 5\nprintf 'run\\n' >> \"$HOME/usage-calls\"\ncat > \"$HOME/.claude.json\" <<'FIXTURE_NATIVE_USAGE'\n" + nativeReply + "\nFIXTURE_NATIVE_USAGE\n"
  try nativeProgram.write(to: officialCommand, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: officialCommand.path)
  require(try await OfficialCLIUsageReader.read(home: officialHome, manual: false, now: nativeSampleDate, environment: [:]) == nil
          && !FileManager.default.fileExists(atPath: officialHome.appendingPathComponent("usage-calls").path),
          "automatic usage reads only native cache and never start a CLI or authentication prompt")
  let officialSample = try await OfficialCLIUsageReader.read(home: officialHome, manual: true, now: nativeSampleDate,
      environment: ["PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "fixture-not-for-this-helper", "ANTHROPIC_BASE_URL": "http://fixture.invalid"])
  require(officialSample?.identity.accountID == "demo-account-Personal" && officialSample?.session?.used == 31,
          "manual usage uses only the fake native CLI and clears unrelated provider credentials from its child environment")
  _ = try await OfficialCLIUsageReader.read(home: officialHome, manual: true, now: nativeSampleDate.addingTimeInterval(5), environment: [:])
  let nativeCalls = try String(contentsOf: officialHome.appendingPathComponent("usage-calls"), encoding: .utf8)
  require(nativeCalls == "run\n", "a recent native sample prevents redundant manual CLI queries")
  let oldSample = try await OfficialCLIUsageReader.read(home: officialHome, manual: true, now: nativeSampleDate.addingTimeInterval(61), environment: ["PATH": "/usr/bin:/bin"])
  require(oldSample?.fetchedAt == nativeSampleDate, "command completion never turns an unchanged native cache into a fresh sample")
  var previousAccountCache = try CLIJSON.object(nativeUsageDocument("demo-account-Personal", cached: true))
  var wrongCache = previousAccountCache["cachedUsageUtilization"] as! [String: Any]
  wrongCache["accountUuid"] = "demo-account-previous"
  previousAccountCache["cachedUsageUtilization"] = wrongCache
  try CLIJSON.encode(previousAccountCache).write(to: nativeDocument)
  let beforeSwitchRefreshCalls = try String(contentsOf: officialHome.appendingPathComponent("usage-calls"), encoding: .utf8)
  let switchedUsage = try await OfficialCLIUsageReader.read(home: officialHome, manual: true, now: nativeSampleDate.addingTimeInterval(62), environment: ["PATH": "/usr/bin:/bin"])
  let afterSwitchRefreshCalls = try String(contentsOf: officialHome.appendingPathComponent("usage-calls"), encoding: .utf8)
  require(switchedUsage?.identity.accountID == "demo-account-Personal" && afterSwitchRefreshCalls == beforeSwitchRefreshCalls + "run\n",
          "an explicit post-switch refresh bypasses another account's cached quota and asks the native CLI once")
  let mappedStore = Store(demo: true)
  mappedStore.profiles[0].snapshot?.fetchedAt = nativeSampleDate.addingTimeInterval(-60)
  let otherSampleBefore = try usageSnapshotEncoder.encode(mappedStore.profiles[1].snapshot)
  mappedStore.applyOfficialUsage(officialSample)
  require(mappedStore.profiles[0].snapshot?.session?.used == 31 && mappedStore.lastRefresh == nativeSampleDate,
          "official usage updates only the uniquely UUID-and-organization-matched saved profile")
  let otherSampleAfter = try usageSnapshotEncoder.encode(mappedStore.profiles[1].snapshot)
  require(mappedStore.profiles[1].snapshot?.session?.used == 86 && otherSampleAfter == otherSampleBefore,
          "inactive saved accounts are not switched or queried for a quota refresh")
  let latestSnapshot = try usageSnapshotEncoder.encode(mappedStore.profiles[0].snapshot)
  var ambiguous = mappedStore.profiles[0]
  ambiguous = Profile(name: "Another organization", snapshot: ambiguous.snapshot, signedIn: true)
  mappedStore.profiles.append(ambiguous)
  mappedStore.applyOfficialUsage(officialSample)
  let afterAmbiguousSample = try usageSnapshotEncoder.encode(mappedStore.profiles[0].snapshot)
  require(mappedStore.usageNotice != nil && afterAmbiguousSample == latestSnapshot,
          "ambiguous account mappings never overwrite a card using email or a guessed profile")
  func emptyAccountStore() -> Store {
   let store = Store(demo: true)
   for i in store.profiles.indices { store.profiles[i].snapshot = nil; store.profiles[i].usageState = .notRequested }
   store.lastRefresh = nil
   return store
  }
  let emptyParkedFolder = root.appendingPathComponent("first-install-empty-parked")
  try FileManager.default.createDirectory(at: emptyParkedFolder, withIntermediateDirectories: true)
  require(!profileHasLocalData(directory: emptyParkedFolder, cached: nil),
          "an empty first-run Business slot is not presented as a detected signed-in account")
  guard let bootstrapSample = officialSample else { throw SafetyError("fixture sample missing") }
  let coldStore = emptyAccountStore()
  let coldGuard = coldStore.protection.lastDecision
  require(coldStore.needsActiveAccountBootstrap, "an explicit open can detect that first-install desktop information still needs initialization")
  var bootstrapSteps: [String] = []
  try await coldStore.refreshAccountAndUsage(allowInteraction: false, observeDesktop: { name, interaction in
   require(name == "Personal" && !interaction, "cold automatic refresh observes only the active desktop without requesting authorization UI")
   bootstrapSteps.append("desktop")
   return CLIProfileIdentity(name: name, identity: bootstrapSample.identity)
  }, readUsage: {
   bootstrapSteps.append("usage")
   require(coldStore.active?.snapshot?.identity.samePrincipal(as: bootstrapSample.identity) == true,
           "first-install desktop identity is established before reading quota")
   return bootstrapSample
  })
  require(bootstrapSteps == ["desktop", "usage"] && coldStore.active?.snapshot?.session?.used == 31
          && coldStore.lastRefresh == nativeSampleDate && coldStore.active?.snapshot?.email == bootstrapSample.identity.email,
          "first install with no switcher cache displays verified desktop identity and matched native quota")
  require(!coldStore.needsActiveAccountBootstrap, "showing an initialized desktop does not schedule first-open quota initialization again")
  require(coldStore.profiles.dropFirst().allSatisfy { $0.snapshot == nil } && coldStore.protection.lastDecision == coldGuard,
          "bootstrap never invents inactive account records or changes guard state")
  coldStore.cliStatus = .reported; coldStore.cliProfile = nil
  coldStore.cliObservedIdentity = bootstrapSample.identity; coldStore.cliStatusCheckedAt = nativeSampleDate
  var newlyMappedStatus = CLIStatusPresentation()
  newlyMappedStatus.identity = bootstrapSample.identity; newlyMappedStatus.profile = coldStore.current
  newlyMappedStatus.metadataOnly = true
  await coldStore.updateCLIStatus { newlyMappedStatus }
  require(coldStore.cliStatus == .reported && coldStore.cliProfile == coldStore.current
          && coldStore.cliStatusCheckedAt == nativeSampleDate,
          "first desktop mapping does not erase the official CLI report or manufacture a new verification time")
  coldStore.cliStatus = .reported; coldStore.cliProfile = nil
  var newlyDiscoveredMismatch = newlyMappedStatus
  newlyDiscoveredMismatch.profile = nil; newlyDiscoveredMismatch.status = .different
  await coldStore.updateCLIStatus { newlyDiscoveredMismatch }
  require(coldStore.cliStatus == .different,
          "a newly established desktop mismatch supersedes a previous standalone logged-in report")
  let mismatchedColdStore = emptyAccountStore()
  let differentDesktop = CLIIdentity(accountID: "fixture-other-desktop", organizationID: "fixture-other-org", email: "desktop-only@example.test")
  try await mismatchedColdStore.refreshAccountAndUsage(allowInteraction: true, observeDesktop: { name, _ in
   CLIProfileIdentity(name: name, identity: differentDesktop)
  }, readUsage: { bootstrapSample })
  require(mismatchedColdStore.active?.snapshot?.identity.samePrincipal(as: differentDesktop) == true
          && mismatchedColdStore.active?.snapshot?.session == nil && mismatchedColdStore.lastRefresh == nil
          && mismatchedColdStore.usageNotice != nil,
          "a first-install desktop/CLI mismatch retains desktop identity and never attaches the CLI's quota to it")
  let deniedColdStore = emptyAccountStore()
  var deniedUsageReads = 0
  var deniedIdentityRejected = false
  do {
   try await deniedColdStore.refreshAccountAndUsage(allowInteraction: false, observeDesktop: { _, _ in
    throw SafetyError("fixture authorization unavailable")
   }, readUsage: { deniedUsageReads += 1; return bootstrapSample })
  } catch { deniedIdentityRejected = true }
  require(deniedIdentityRejected && deniedUsageReads == 0 && deniedColdStore.active?.snapshot == nil,
          "unavailable desktop authorization does not fall back to the CLI identity or query quota first")
  let partialColdStore = emptyAccountStore()
  var partialRejected = false
  do {
   try await partialColdStore.refreshAccountAndUsage(allowInteraction: true, observeDesktop: { name, _ in
    CLIProfileIdentity(name: name, identity: CLIIdentity(accountID: bootstrapSample.identity.accountID, organizationID: nil, email: bootstrapSample.identity.email))
   }, readUsage: { bootstrapSample })
  } catch { partialRejected = true }
  require(partialRejected && partialColdStore.active?.snapshot == nil, "matching account/email without a desktop organization is not complete identity proof")
  let changedColdStore = emptyAccountStore()
  var changedBootstrapRejected = false
  do {
   try await changedColdStore.refreshAccountAndUsage(allowInteraction: true, observeDesktop: { name, _ in
    changedColdStore.current = "Business"
    return CLIProfileIdentity(name: name, identity: bootstrapSample.identity)
   }, readUsage: { bootstrapSample })
  } catch { changedBootstrapRejected = true }
  require(changedBootstrapRejected && changedColdStore.profiles.allSatisfy { $0.snapshot == nil },
          "account changed during first-install identity read cannot commit stale metadata")
  let metadataOnlyStore = emptyAccountStore()
  try await metadataOnlyStore.refreshAccountAndUsage(allowInteraction: false, observeDesktop: { name, _ in
   CLIProfileIdentity(name: name, identity: bootstrapSample.identity)
  }, readUsage: { nil })
  require(metadataOnlyStore.active?.snapshot?.email != nil && metadataOnlyStore.lastRefresh == nil
          && metadataOnlyStore.active?.snapshot?.session == nil,
          "confirmed desktop identity can be shown without fabricating quota or sample time")
  let previousSampleTime = coldStore.active?.snapshot?.fetchedAt
  try coldStore.applyVerifiedDesktopIdentity(name: "Personal", identity: bootstrapSample.identity, tokenDigest: "fixture-token-next", plan: "Max 5x")
  require(coldStore.active?.snapshot?.session?.used == 31 && coldStore.active?.snapshot?.fetchedAt == previousSampleTime,
          "refreshing the same desktop identity retains the actual quota sample timestamp")
  require(coldStore.active?.snapshot?.plan == "Max 5x", "verified desktop plan metadata is retained without another quota endpoint")
  try coldStore.applyVerifiedDesktopIdentity(name: "Personal", identity: differentDesktop, tokenDigest: "fixture-token-other")
  require(coldStore.active?.snapshot?.session == nil && coldStore.active?.snapshot?.weekly == nil,
          "a changed desktop principal never inherits the previous account's quota")
  require(languageStore.appLanguage == "zh" && languageController.language == "zh", "demo language is isolated and starts in Chinese")
  let languageProfile = languageStore.current
  let languageAccounts = languageStore.profiles.map(\.name)
  let languageCLIStatus = languageStore.cliStatus
  let languageGuardDecision = languageStore.protection.lastDecision
  languageStore.protection.country = "JP"
  languageController.query = "fixture search query"
  var languageChanges = 0
  languageStore.onLanguageChange = { languageChanges += 1 }
  languageStore.setAppLanguage("en")
  require(languageStore.appLanguage == "en" && languageController.language == "en", "application language propagates to an already-open import controller")
  languageStore.setAppLanguage("en")
  languageStore.setAppLanguage("invalid")
  require(languageStore.appLanguage == "en" && languageController.language == "en" && languageChanges == 1, "invalid or repeated language cannot replace preference or publish an extra change")
  languageStore.setAppLanguage("zh")
  require(languageController.language == "zh" && languageChanges == 2, "an existing import window follows language changes in both directions")
  require(languageStore.current == languageProfile && languageStore.profiles.map(\.name) == languageAccounts
          && languageStore.cliStatus == languageCLIStatus && languageStore.protection.lastDecision == languageGuardDecision,
          "language selection does not change account, CLI observation or guard decision")
  require(languageStore.protection.country == "JP" && languageStore.protection.activeCountry == "SG"
          && languageStore.protection.hasUnsavedChanges && languageController.query == "fixture search query",
          "language changes retain unsaved protection input and the open import window's search")
  let languageSuite = "dev.claudeswitcher.fixture.language." + UUID().uuidString
  let languageDefaults = UserDefaults(suiteName: languageSuite)!
  defer { languageDefaults.removePersistentDomain(forName: languageSuite) }
  require(Store.loadApplicationLanguage(from: languageDefaults) == "zh", "a new isolated preference store starts in Chinese")
  languageDefaults.removeObject(forKey: "applicationLanguage")
  languageDefaults.set("en", forKey: "importInterfaceLanguage")
  require(Store.loadApplicationLanguage(from: languageDefaults) == "en"
          && languageDefaults.string(forKey: "applicationLanguage") == "en"
          && languageDefaults.object(forKey: "importInterfaceLanguage") == nil,
          "legacy import preference migrates in isolated defaults without constructing a live Store")
  let reopenedDefaults = UserDefaults(suiteName: languageSuite)!
  require(Store.loadApplicationLanguage(from: reopenedDefaults) == "en", "the persisted application preference survives a new defaults instance")
  languageDefaults.set("zh", forKey: "applicationLanguage")
  languageDefaults.set("en", forKey: "importInterfaceLanguage")
  require(Store.loadApplicationLanguage(from: languageDefaults) == "zh", "application preference takes precedence over the legacy import key")
  languageDefaults.set("unsupported", forKey: "applicationLanguage")
  require(Store.loadApplicationLanguage(from: languageDefaults) == "zh", "unsupported persisted language has a supported display fallback")
  let languageDecision = SafetyDecision(.countryMismatch, expected: "SG", observed: "JP")
  let englishDecision = AppLocalization.decision(languageDecision, language: "en")
  require(englishDecision.contains("SG") && englishDecision.contains("JP") && !languageDecision.allowed
          && englishDecision.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) == nil,
          "translated safety details retain observed and target countries without changing the verdict")
  let localizedReasons: [SafetyReason] = [.allowed, .disabled, .invalidConfig, .proxyDisconnected, .tunMissing,
   .countryUnknown, .countryMismatch, .guardUnavailable, .staleReceipt, .terminationFailed, .routesDisagree, .unsupportedMode]
  for reason in localizedReasons {
   let originalDecision = SafetyDecision(reason, expected: "SG", observed: "JP")
   let translatedDecision = AppLocalization.decision(originalDecision, language: "en")
   require(!translatedDecision.hasPrefix("decision.") && !translatedDecision.contains("{")
           && translatedDecision.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) == nil
           && originalDecision.allowed == (reason == .allowed),
           "every safety outcome has a complete English presentation with the original allow/block verdict")
  }
  let rawDiagnostic = "/fixture/客户甲 --receipt fixture-receipt-123"
  require(AppLocalization.message(rawDiagnostic, language: "en") == rawDiagnostic, "unknown diagnostics and user paths are never auto-translated")
  let localizedFailure = AppLocalization.message("打开 Claude 失败：" + rawDiagnostic, language: "en")
  require(!localizedFailure.hasPrefix("打开 Claude 失败：") && localizedFailure.hasSuffix(rawDiagnostic),
          "known application error prefixes translate without modifying the raw diagnostic suffix")
  let copyCommand = "'/fixture/工具 with spaces' apply --request '/fixture/会话-request.json' --expect 'fixture-hash'"
  let undoCommand = "'/fixture/工具 with spaces' undo --request '/fixture/会话-request.json' --receipt 'fixture-receipt-123'"
  let sourceSummary = "来源：工作甲 → 目标：个人乙，共 2 项，仅新增。"
  let localizedInstructions = SessionTransferLocalization.instructions(sourceSummary + "\n" + copyCommand + "\n" + undoCommand, language: "en")
  require(localizedInstructions.components(separatedBy: "\n").contains(copyCommand)
          && localizedInstructions.components(separatedBy: "\n").contains(undoCommand),
          "instruction localization preserves executable commands, quoted paths, fingerprints and real receipt arguments verbatim")
  require(localizedInstructions.contains("工作甲") && localizedInstructions.contains("个人乙"),
          "instruction localization retains source and target user names")
  let englishMenu = NSMenu()
  ApplicationMenus.addEditMenu(to: englishMenu, language: "en")
  require(englishMenu.items.first?.title == "Edit"
          && englishMenu.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "v" })?.action == #selector(NSText.paste(_:)),
          "English edit menu retains standard paste keyboard behavior")
  let probeHome = root.appendingPathComponent("cli-report-home")
  let probeExecutable = probeHome.appendingPathComponent(".local/bin/claude")
  try FileManager.default.createDirectory(at: probeExecutable.deletingLastPathComponent(), withIntermediateDirectories: true)
  func setProbe(_ value: [String: Any], code: Int) throws {
   let json = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
   let script = "#!/bin/sh\nprintf '%s' " + SessionTransferRequest.shellQuote(json) + "\nexit \(code)\n"
   try script.write(to: probeExecutable, atomically: true, encoding: .utf8)
   try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probeExecutable.path)
  }
  try setProbe(["loggedIn": true, "authMethod": "claude.ai", "configDirectory": probeHome.appendingPathComponent(".claude").path, "email": "fake@example.test", "orgId": "fixture-org"], code: 0)
  let reported = try await CLIStatusReader.read(home: probeHome)
  require(reported.loggedIn && reported.usesConfigurationDirectory(probeHome.appendingPathComponent(".claude")), "readonly status worker invokes only an executable in the fake home and parses the report")
  try setProbe(["loggedIn": false, "authMethod": "none", "configDirectory": probeHome.appendingPathComponent(".claude").path], code: 1)
  let signedOutReport = try await CLIStatusReader.read(home: probeHome)
  require(!signedOutReport.loggedIn, "explicit logged-out report is distinguished from unsupported storage")
  try setProbe(["loggedIn": true, "authMethod": "claude.ai", "configDirectory": probeHome.appendingPathComponent(".claude").path], code: 1)
  var inconsistentReportRejected = false
  do { _ = try await CLIStatusReader.read(home: probeHome) } catch { inconsistentReportRejected = true }
  require(inconsistentReportRejected, "status exit code and reported login must agree")
  let absentProtectionFiles = SafetyFiles(directory: root.appendingPathComponent("absent-protection"))
  let absentProtectionWorker = FixtureGuardWorker(files: absentProtectionFiles)
  try await absentProtectionWorker.disable()
  try FileManager.default.removeItem(at: absentProtectionFiles.directory)
  let absentProtection = ProtectionController(testFiles: absentProtectionFiles, worker: absentProtectionWorker)
  let absentDecision = await absentProtection.preflight()
  require(absentDecision.reason == .disabled, "first-time missing configuration with no registered guard is not misreported as malformed")
  let quietStore = Store(demo: true)
  let priorEmail = quietStore.cliEmail, priorCheckedAt = quietStore.cliStatusCheckedAt
  let quietProbe = FixtureCLIProbe()
  let quietRefresh = Task { @MainActor in
   await quietStore.updateCLIStatus { await quietProbe.run() }
  }
  await quietProbe.waitUntilStarted()
  require(quietStore.cliStatusRefreshing && quietStore.cliStatus == .matched, "background refresh retains the last completed conclusion while evaluating")
  require(quietStore.cliEmail == priorEmail && quietStore.cliStatusCheckedAt == priorCheckedAt, "intermediate evaluation cannot replace identity or completion time")
  quietProbe.complete(CLIStatusPresentation(status: .different, profile: "Business", email: "new@example.test", detail: "fixture completed"))
  await quietRefresh.value
  require(!quietStore.cliStatusRefreshing && quietStore.cliStatus == .different && quietStore.cliEmail == "new@example.test", "completed result publishes the new conclusion and identity together")
  await quietStore.updateCLIStatus { CLIStatusPresentation(status: .unverified, detail: "fixture failed") }
  require(quietStore.cliStatus == .unverified && quietStore.cliProfile == nil, "failed or unknown completion cannot retain a green match")
  let profileProbe = FixtureCLIProbe()
  let changedContext = Task { @MainActor in
   await quietStore.updateCLIStatus { await profileProbe.run() }
  }
  await profileProbe.waitUntilStarted(); quietStore.current = "Business"
  profileProbe.complete(CLIStatusPresentation(status: .matched, profile: "Personal", email: "old@example.test"))
  await changedContext.value
  require(quietStore.cliStatus == .unverified && quietStore.cliEmail == nil && quietStore.cliStatusCheckedAt == nil, "a changed desktop profile rejects an in-flight old match")
  let scopeProbe = FixtureCLIProbe()
  let invalidatedContext = Task { @MainActor in
   await quietStore.updateCLIStatus { await scopeProbe.run() }
  }
  await scopeProbe.waitUntilStarted(); quietStore.invalidateCLIStatus()
  scopeProbe.complete(CLIStatusPresentation(status: .matched, profile: "Business"))
  await invalidatedContext.value
  require(quietStore.cliStatus == .unverified && quietStore.cliStatusCheckedAt == nil, "a scope/context invalidation rejects an in-flight old result even if the profile name stayed the same")
  await quietStore.updateCLIStatus { CLIStatusPresentation(status: .unverified, email: "api-cli@example.test", standaloneVerified: true) }
  require(quietStore.cliStandaloneVerified && quietStore.cliStatus != .matched, "verified standalone CLI identity is distinct from a desktop match")
  quietStore.invalidateCLIStatus()
  require(!quietStore.cliStandaloneVerified && quietStore.cliEmail == nil, "context invalidation clears standalone verification as well as identity")
  await quietStore.updateCLIStatus {
   CLIStatusPresentation(status: .unverified, profile: "Personal", email: "saved@example.test", metadataOnly: true)
  }
  require(quietStore.cliStatusCheckedAt == nil && quietStore.cliStatusDetail == nil && quietStore.cliEmail == "saved@example.test", "saved metadata is shown without claiming a completed or failed check")
  await quietStore.updateCLIStatus {
   CLIStatusPresentation(status: .unverified, email: "saved@example.test", detail: "fixture status query failed")
  }
  require(quietStore.cliStatusCheckedAt != nil && quietStore.cliStatusDetail == "fixture status query failed", "real failed check retains its result even when a saved email exists")
  let newLoginStore = Store(demo: true)
  newLoginStore.cliStatus = .needsLogin
  let newLoginIdentity = newLoginStore.active!.snapshot!.identity
  let lateLoginProbe = FixtureCLIProbe()
  let lateLoginCheck = Task { @MainActor in
   await newLoginStore.updateCLIStatus { await lateLoginProbe.run() }
  }
  await lateLoginProbe.waitUntilStarted()
  newLoginStore.publishLinkedDefaultCLIReport(newLoginIdentity, profile: newLoginStore.current)
  let newLoginCheckTime = newLoginStore.cliStatusCheckedAt
  lateLoginProbe.complete(CLIStatusPresentation(status: .needsLogin))
  await lateLoginCheck.value
  require(newLoginStore.cliStatus == .reported && newLoginStore.cliStatusCheckedAt == newLoginCheckTime
          && newLoginStore.cliObservedIdentity?.samePrincipal(as: newLoginIdentity) == true,
          "a late signed-out result preserves the newer native report for the same desktop account")
  let proofStore = Store(demo: true)
  let proofIdentity = proofStore.profiles[0].snapshot!.identity
  await proofStore.updateCLIStatus {
   CLIStatusPresentation(status:.unverified,profile:"Personal",email:"fixture@example.test",identity:proofIdentity,metadataOnly:true)
  }
  proofStore.presentCLIRestoration(.verifiedLogin,target:"Personal",identity:proofIdentity)
  require(proofStore.cliStatus == .matched && proofStore.cliStatusCheckedAt != nil,"a verified and read-back transaction directly publishes the match without another credential query")
  let proofTime = proofStore.cliStatusCheckedAt
  await proofStore.updateCLIStatus {
   CLIStatusPresentation(status:.unverified,profile:"Personal",email:"fixture@example.test",identity:proofIdentity,metadataOnly:true)
  }
  require(proofStore.cliStatus == .matched && proofStore.cliStatusCheckedAt == proofTime,"same-identity automatic metadata reads retain the completed match and its original time")
  await proofStore.updateCLIStatus {
   CLIStatusPresentation(status:.reported,profile:"Personal",email:"fixture@example.test",identity:proofIdentity)
  }
  require(proofStore.cliStatus == .matched && proofStore.cliStatusCheckedAt == proofTime,"a weaker matching local report does not replace an online transaction proof")
  let changedProofIdentity = CLIIdentity(accountID:"fixture-external",organizationID:"fixture-external-org",email:"fixture@example.test")
  await proofStore.updateCLIStatus {
   CLIStatusPresentation(status:.unverified,profile:"Business",email:"fixture@example.test",identity:changedProofIdentity,metadataOnly:true)
  }
  require(proofStore.cliStatus == .unverified && proofStore.cliStatusCheckedAt == nil,"another saved account or organization invalidates the old match even when the email is identical")
  proofStore.presentCLIRestoration(.verifiedLogin,target:"Personal",identity:proofIdentity)
  require(proofStore.cliStatus != .matched,"a changed local identity prevents publication of a stale transaction result")
  await proofStore.updateCLIStatus {
   CLIStatusPresentation(status:.unverified,profile:"Personal",email:"fixture@example.test",identity:proofIdentity,metadataOnly:true)
  }
  proofStore.presentCLIRestoration(.storedLogin,target:"Personal",identity:proofIdentity)
  require(proofStore.cliStatus == .unverified && proofStore.cliStatusCheckedAt == nil,"restoring trusted but expired credentials does not claim a fresh online verification")
  let gatedIdentityStore = Store(demo:true)
  var profileRequestCount = 0
  gatedIdentityStore.protection.lastDecision = SafetyDecision(.countryUnknown)
  var identityGateBlocked = false
  do { _ = try await gatedIdentityStore.checkedCLIIdentity("fixture-token",fetch:{_ in profileRequestCount += 1; return proofIdentity}) }
  catch { identityGateBlocked = true }
  require(identityGateBlocked && profileRequestCount == 0,"an unknown route after authorization prevents sending the authenticated identity request")
  gatedIdentityStore.protection.lastDecision = SafetyDecision(.allowed,expected:"SG",observed:"SG")
  _ = try await gatedIdentityStore.checkedCLIIdentity("fixture-token",fetch:{_ in profileRequestCount += 1; return proofIdentity})
  require(profileRequestCount == 1,"a successful fresh route check allows exactly the requested identity fetch")
  let observedRoot = root.appendingPathComponent("local-account-observation")
  try FileManager.default.createDirectory(at: observedRoot, withIntermediateDirectories: true)
  let observedDesktop = observedRoot.appendingPathComponent("desktop.json"), observedCLI = observedRoot.appendingPathComponent("cli.json")
  try Data(#"{"lastKnownAccountUuid":"fictional-desktop","oauth:tokenCacheV2":"fictional-cipher","theme":"dark"}"#.utf8).write(to: observedDesktop)
  try Data(#"{"oauthAccount":{"accountUuid":"fictional-cli","organizationUuid":"fictional-org"},"cachedUsageUtilization":{"fetchedAtMs":1}}"#.utf8).write(to: observedCLI)
  let observationBefore = LocalAccountObservation.read(desktop: observedDesktop, cli: observedCLI, profile: "Personal", scope: .subscription)
  try Data(#"{"oauthAccount":{"accountUuid":"fictional-cli","organizationUuid":"fictional-org"},"cachedUsageUtilization":{"fetchedAtMs":2}}"#.utf8).write(to: observedCLI)
  require(observationBefore == LocalAccountObservation.read(desktop: observedDesktop, cli: observedCLI, profile: "Personal", scope: .subscription),
          "quota-cache writes alone do not trigger identity-change network requests")
  try Data(#"{"lastKnownAccountUuid":"fictional-other","oauth:tokenCacheV2":"fictional-cipher","theme":"light"}"#.utf8).write(to: observedDesktop)
  require(observationBefore != LocalAccountObservation.read(desktop: observedDesktop, cli: observedCLI, profile: "Personal", scope: .subscription),
          "a desktop login changed in place is detected without relying on the profile marker")
  let externalLoginStore = Store(demo: true)
  let ownIdentity = externalLoginStore.active!.snapshot!.identity
  let unchangedLocal = LocalAccountObservation(desktopAccountID: ownIdentity.accountID, fingerprint: "fixture-original")
  require(!externalLoginStore.applyLocalAccountObservation(unchangedLocal) && externalLoginStore.active?.snapshot != nil,
          "the first identical local observation retains known account details")
  let externalChange = LocalAccountObservation(desktopAccountID: "fixture-external-login", fingerprint: "fixture-changed")
  require(externalLoginStore.applyLocalAccountObservation(externalChange) && externalLoginStore.active?.snapshot == nil
          && externalLoginStore.cliStatus == .unverified, "external desktop login changes immediately invalidate the old current identity and CLI match")
  require(externalLoginStore.profiles[1].snapshot?.weekly?.used == 74, "external current-account detection leaves other accounts' historical data intact")
  let wakeCenter = NotificationCenter()
  let wakeEvents = NSLock()
  final class WakeCount: @unchecked Sendable { var value = 0 }
  let wakeCount = WakeCount()
  let wakeObserver = DesktopLifecycleObservation(center: wakeCenter) { note in
   if note.name == NSWorkspace.didWakeNotification { wakeEvents.lock(); wakeCount.value += 1; wakeEvents.unlock() }
  }
  wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
  withExtendedLifetime(wakeObserver) { require(wakeCount.value == 1, "system wake reaches the same coalesced account refresh path") }
  let passiveStore = Store(demo: true), passiveTime = Date()
  passiveStore.lastRefresh = passiveTime
  for _ in 0..<3 { passiveStore.panelWillOpen() }
  require(passiveStore.lastRefresh == passiveTime && !passiveStore.cliStatusRefreshing && passiveStore.cliStatus == .matched, "opening a panel is passive and never starts a full CLI refresh")
  let weeklyOnlySnap = Snapshot(session: nil, weekly: Window(used: 18, resetsAt: nil), fetchedAt: Date())
  let sessionAndWeeklySnap = Snapshot(session: Window(used: 28, resetsAt: nil), weekly: Window(used: 18, resetsAt: nil), fetchedAt: Date())
  let modelWeeklyOnlySnap = Snapshot(session: nil, weekly: nil, weeklyOpus: Window(used: 40, resetsAt: nil), fetchedAt: Date())
  let emptySnap = Snapshot(fetchedAt: Date())
  require(AppDelegate.menuBarTitle(scope: .subscription, current: "Personal", snapshot: sessionAndWeeklySnap) == " P · 72%",
          "menu bar prefers 5-hour remaining percentage when present")
  require(AppDelegate.menuBarTitle(scope: .subscription, current: "Personal", snapshot: weeklyOnlySnap) == " P · 82%",
          "menu bar falls back to weekly remaining percentage for accounts without a 5-hour limit")
  require(AppDelegate.menuBarTitle(scope: .subscription, current: "Personal", snapshot: modelWeeklyOnlySnap) == " P · 60%",
          "menu bar falls back to model weekly limit when 5-hour and overall weekly are absent")
  require(AppDelegate.menuBarTitle(scope: .subscription, current: "Personal", snapshot: emptySnap) == " P",
          "menu bar omits percentage when no usage windows exist")
  require(AppDelegate.menuBarTitle(scope: .api, current: "Personal", snapshot: weeklyOnlySnap) == " API",
          "menu bar shows API in API mode regardless of subscription snapshot")
  require(Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: "d1", currentLocalAccount: "acct-a", currentTokenDigest: "d1"),
          "same token digest and matching account UUID passes desktop check")
  require(Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: "d1", currentLocalAccount: "acct-a", currentTokenDigest: "d2"),
          "same-account OAuth token refresh by newly launched Claude Desktop does not abort CLI sync")
  require(!Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: "d1", currentLocalAccount: "acct-b", currentTokenDigest: "d2"),
          "different lastKnownAccountUuid rejects CLI sync even when token exists")
  require(!Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: "d1", currentLocalAccount: nil, currentTokenDigest: "d2"),
          "rotated token without on-disk lastKnownAccountUuid fails closed")
  require(!Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: "d1", currentLocalAccount: "acct-a", currentTokenDigest: nil),
          "signed-out desktop token fails closed even when lastKnownAccountUuid remains")
  require(!Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: "d1", currentLocalAccount: "acct-b", currentTokenDigest: "d1"),
          "mismatched lastKnownAccountUuid fails closed even if token digest matches")
  require(Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: nil, currentLocalAccount: "ACCT-A", currentTokenDigest: "d2"),
          "case-normalized lastKnownAccountUuid passes when snapshot digest was absent")
  require(!Store.isSameDesktopAccount(targetAccountID: "acct-a", initialDigest: nil, currentLocalAccount: nil, currentTokenDigest: "d2"),
          "missing both cached digest and lastKnownAccountUuid fails closed")
  checks += try await nativeUsageOutputChecks()
  checks += try await accountUsageQueryChecks()
  checks += try await unifiedControlsChecks()
  checks += try await currentCLIRecoveryChecks()
  checks += try await refreshClosureChecks()
  checks += try await applicationUpdateChecks()
  print("PASS: \(checks) controller/store checks; temporary files and fixture worker only. No live credential/service actions.")
 }
}
