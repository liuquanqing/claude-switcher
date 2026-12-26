import Foundation
import SwitcherCore

@MainActor func accountUsageQueryChecks() async throws -> Int {
    var checks = 0
    func require(_ condition: Bool, _ message: String) { precondition(condition, message); checks += 1 }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-query-fixture-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let identity = CLIIdentity(accountID: "fake-B", organizationID: "fake-org", email: "b@example.invalid")
    let binding = CLIBinding(identity: identity, choice: .isolated, directory: try CLIBinding.directory(for: .isolated, identity: identity, home: root))
    try FileManager.default.createDirectory(at: binding.directory, withIntermediateDirectories: true)
    let document = binding.directory.appendingPathComponent(".claude.json")
    let defaultLogin = root.appendingPathComponent(".claude.json")
    let preserved = Data("fictional default A login metadata".utf8)
    try preserved.write(to: defaultLogin)
    let history = binding.directory.appendingPathComponent("history.jsonl")
    try Data("fictional history".utf8).write(to: history)
    func write(_ account: String = "fake-B", at date: Date = Date().addingTimeInterval(-3600)) throws {
        let value: [String: Any] = ["oauthAccount": ["accountUuid": account, "organizationUuid": "fake-org"],
            "cachedUsageUtilization": ["accountUuid": account, "fetchedAtMs": date.timeIntervalSince1970 * 1000,
            "utilization": ["five_hour": NSNull(), "seven_day": ["utilization": 22]]]]
        try JSONSerialization.data(withJSONObject: value).write(to: document)
    }
    try write()
    let proxy = try UsageQueryProxy.system("HTTPSEnable : 1\nHTTPSProxy : 127.0.0.1\nHTTPSPort : 9876")
    require(proxy.port == 9876, "system proxy selects explicit loopback endpoint")
    for text in ["", "HTTPSEnable : 0\nHTTPSProxy : 127.0.0.1\nHTTPSPort : 9876", "HTTPSEnable : 1\nHTTPSProxy : example.invalid\nHTTPSPort : 9876"] {
        do { _ = try UsageQueryProxy.system(text); preconditionFailure("unsafe endpoint accepted") } catch { checks += 1 }
    }
    var probes = 0, queries = 0, authChecks = 0
    let report = String(decoding: try CLIJSON.encode(["loggedIn": true, "authMethod": "claude.ai",
        "configDirectory": binding.directory.path, "accountId": "fake-B", "orgId": "fake-org"]), as: UTF8.self)
    let executable = URL(fileURLWithPath: "/fixture/claude")
    let success: AccountUsageQuery.Runner = { path, args, env in
        require(path.path == "/usr/bin/sandbox-exec" && args[1] == proxy.sandbox, "every helper is network constrained")
        require(env["NO_PROXY"] == "" && env["HTTPS_PROXY"] == proxy.url && env["ANTHROPIC_API_KEY"] == nil,
                "ambient bypass and third-party auth cannot select another route")
        require(env["CLAUDE_CONFIG_DIR"] == binding.directory.path, "B is queried in B's existing directory")
        require(env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == nil, "usage requests are not silently disabled by a cache-only environment")
        if args[2] == "/usr/bin/curl" { probes += 1; return .init(status: 0, text: "loc=SG\n", timedOut: false) }
        if args.contains("auth") { authChecks += 1; return .init(status: 0, text: report, timedOut: false) }
        queries += 1; try write(at: Date()); return .init(status: 0, text: "fictional usage", timedOut: false)
    }
    let result = try await AccountUsageQuery.query(home: root, binding: binding, proxy: proxy, country: "SG", executable: executable,
        inherited: ["ANTHROPIC_API_KEY":"fake-key", "NO_PROXY":"*", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1"], run: success)
    require(probes == 3 && authChecks == 1 && queries == 1 && result.session == nil && result.weekly?.used == 22, "verified route and login permit one query; weekly-only plans remain supported")
    require(try Data(contentsOf: defaultLogin) == preserved, "noncurrent query preserves default A")
    require(try String(contentsOf: history, encoding: .utf8) == "fictional history", "history is retained")
    _ = try await AccountUsageQuery.query(home: root, binding: binding, proxy: proxy, country: "SG", executable: executable,
        run: { _,_,_ in preconditionFailure("fresh sample should not spawn a child") })
    checks += 1
    for failure in ["wrongCountry", "noCountry", "timeout", "staleSample", "identityChanged"] {
        try write();var startedCLI = false
        do {
            _ = try await AccountUsageQuery.query(home: root, binding: binding, proxy: proxy, country: "SG", executable: executable, run: { _,args,_ in
                if args[2] == "/usr/bin/curl" {
                    return .init(status: 0, text: failure == "wrongCountry" ? "loc=JP\n" : failure == "noCountry" ? "" : "loc=SG\n", timedOut: failure == "timeout")
                }
                startedCLI = true
                if args.contains("auth") { return .init(status: 0, text: report, timedOut: false) }
                if failure == "identityChanged" { try write("fake-C", at: Date()) }
                return .init(status: 0, text: "", timedOut: false)
            })
            preconditionFailure("unsafe or stale result accepted")
        } catch { checks += 1 }
        if ["wrongCountry", "noCountry", "timeout"].contains(failure) { require(!startedCLI, "failed route never starts authenticated query") }
    }
    let signedOutReport = String(decoding: try CLIJSON.encode(["loggedIn": false, "authMethod": "none",
        "configDirectory": binding.directory.path]), as: UTF8.self)
    for (stillSignedIn, expectedFailure) in [(true, AccountUsageQuery.Failure.noReading), (false, .loginRequired)] {
        try write()
        var nativeChecks = 0
        do {
            _ = try await AccountUsageQuery.query(home: root, binding: binding, proxy: proxy, country: "SG",
                executable: executable, run: { _, args, _ in
                    if args[2] == "/usr/bin/curl" { return .init(status: 0, text: "loc=SG", timedOut: false) }
                    if args.contains("auth") {
                        nativeChecks += 1
                        if nativeChecks == 1 || stillSignedIn { return .init(status: 0, text: report, timedOut: false) }
                        return .init(status: 1, text: signedOutReport, timedOut: false)
                    }
                    return .init(status: 0, text: "Login expired. Please run /login.", timedOut: false)
                })
            preconditionFailure("an old usage error provides no reading")
        } catch {
            require(error as? AccountUsageQuery.Failure == expectedFailure && nativeChecks == 2,
                    "only fresh official confirmation adopts the old helper's login-required signal")
        }
    }
    let batch = Store(demo: true)
    let initial = Date().addingTimeInterval(-7200)
    func profile(_ name: String, _ identity: CLIIdentity) -> Profile {
        Profile(name: name, snapshot: Snapshot(accountID: identity.accountID, organizationID: identity.organizationID,
            weekly: Window(used: 10, resetsAt: nil), fetchedAt: initial), signedIn: true)
    }
    let a = CLIIdentity(accountID: "fake-A", organizationID: "fake-org", email: nil)
    let c = CLIIdentity(accountID: "fake-C", organizationID: "fake-org", email: nil)
    let d = CLIIdentity(accountID: "fake-D", organizationID: "fake-org", email: nil)
    batch.profiles = [profile("A", a), profile("B", identity), profile("C", c), profile("D", d),
                      Profile(name: "Empty", snapshot: nil, signedIn: false)]
    let repository = CLIBindingRepository(file: root.appendingPathComponent("fixture-bindings.json"), home: root)
    let aBinding = CLIBinding(identity: a, choice: .defaultLogin, directory: try CLIBinding.directory(for: .defaultLogin, identity: a, home: root))
    let dBinding = CLIBinding(identity: d, choice: .isolated, directory: try CLIBinding.directory(for: .isolated, identity: d, home: root))
    try FileManager.default.createDirectory(at: dBinding.directory, withIntermediateDirectories: true)
    try repository.save(binding)
    try CLIJSON.encode(["oauthAccount": ["accountUuid": "fake-A", "organizationUuid": "fake-org"]]).write(to: defaultLogin)
    let cacheDate = Date().addingTimeInterval(-4)
    try CLIJSON.encode(["oauthAccount": ["accountUuid": "fake-D", "organizationUuid": "fake-org"],
        "cachedUsageUtilization": ["accountUuid": "fake-D", "fetchedAtMs": cacheDate.timeIntervalSince1970 * 1000,
        "utilization": ["seven_day_sonnet": ["utilization": 31]]]])
        .write(to: AccountUsageQuery.document(for: dBinding, home: root))
    try write()
    var requested: [CLIBinding] = []
    let freshDate = Date()
    await batch.refreshLinkedAccountUsage(repository: repository, prepare: {
        require(batch.profiles[3].snapshot?.weeklySonnet?.used == 31, "matching owned cache is adopted before any route work")
        return PreparedAccountUsageQuery(canContinue: { true }, read: { target, _ in
            requested.append(target)
            if target == aBinding { throw AccountUsageQuery.Failure.loginRequired }
            return try OfficialCLIUsageOutput.read("Current week (Fable): 35% used", identity: target.identity, observedAt: freshDate)!
        })
    })
    require(requested == [aBinding, binding], "only stale bound accounts query sequentially; a failure does not stop B")
    require(batch.profiles[0].snapshot?.weekly?.used == 10 && batch.profiles[0].snapshot?.fetchedAt == initial,
            "a failed account retains its original allowance and time")
    require(batch.profiles[0].usageState == .loginRequired && batch.profiles[0].signedIn,
            "CLI signed-out status is shown separately from desktop sign-in and stale quota")
    require(batch.profiles[1].snapshot?.weeklyFable?.used == 35 && batch.profiles[1].snapshot?.weekly == nil,
            "B's model allowance is not passed off as a total weekly allowance")
    require(batch.usageNotice == nil && batch.linkedUsageDetails?.contains("C：") == true
            && batch.linkedUsageDetails?.contains("Empty") == false && batch.lastRefresh == freshDate,
            "a partial refresh preserves its successful time, reports the unlinked account and ignores empty slots")
    await batch.refreshLinkedAccountUsage(repository: repository, prepare: {
        preconditionFailure("no request during cooldown or for fresh local cache")
    })
    require(batch.profiles[1].snapshot?.weeklyFable?.used == 35, "repeated clicks in cooldown retain the newest sample")
    batch.clearStaleCLIUsageLoginNotice(profile: "A", identity: c)
    require(batch.profiles[0].usageState == .loginRequired, "a different identity cannot clear another account's notice")
    batch.clearStaleCLIUsageLoginNotice(profile: "A", identity: a)
    require(batch.profiles[0].usageState == .cached && batch.profiles[0].error == nil
            && batch.profiles[0].snapshot?.fetchedAt == initial,
            "fresh verified login clears the older login notice while retaining the actual sample")
    let blocked = Store(demo: true)
    blocked.profiles = [profile("A", a), profile("D", d)]
    await blocked.refreshLinkedAccountUsage(repository: repository, prepare: {
        throw SafetyError("fixture route failure")
    })
    require(blocked.profiles[0].snapshot?.fetchedAt == initial && blocked.profiles[1].snapshot?.weeklySonnet?.used == 31,
            "route failure blocks network reads but does not discard usable local cache")
    let routeFiles = SafetyFiles(directory: root.appendingPathComponent("desktop-safety"))
    let desktop = Store(demo: true, fixtureFiles: routeFiles)
    require(desktop.cliRouteFile.path.hasPrefix(root.path), "this check writes routes only into its own folder")
    let parked = root.resolvingSymlinksInPath().appendingPathComponent("parked-desktop")
    try FileManager.default.createDirectory(at: parked, withIntermediateDirectories: true)
    let parkedConfig = parked.appendingPathComponent("config.json")
    let parkedMode = parked.appendingPathComponent("claude_desktop_config.json")
    try CLIJSON.encode(["oauth:tokenCacheV2": "fixture-encrypted-data", "lastKnownAccountUuid": "fixture-saved"])
        .write(to: parkedConfig)
    let storedContext = try DesktopUsageContext.read(profile: "Saved", directory: parked)
    require(storedContext.profile == "Saved" && storedContext.account == "fixture-saved",
            "saved desktop configuration provides a subscription identity independent of a CLI installation")
    try CLIJSON.encode(["deploymentMode": "3p"]).write(to: parkedMode)
    do {
        _ = try DesktopUsageContext.read(profile: "Saved", directory: parked)
        preconditionFailure("an API configuration with an old OAuth record must not be used")
    } catch { checks += 1 }
    await desktop.updateCLIStatus { .init(status: .needsLogin) }
    let owner = desktop.active!.snapshot!.identity
    await desktop.updateCLIStatus { .init(status: .unverified, identity: owner, metadataOnly: true) }
    require(desktop.cliStatus == .needsLogin, "a local account record cannot erase a fresh official signed-out report")
    var revision = "one"
    var events: [String] = []
    var responseOwner = owner.accountID!, responseOrganization = owner.organizationID!
    var revokeBeforeCommit = false
    let access = "fixture-desktop-credential"
    var prepared = DesktopUsageOperations(context: {
        .init(profile: desktop.current, account: owner.accountID, loginRevision: revision)
    }, authorizeRoute: {
        events.append("route")
    }, readAccess: {
        events.append("readAccess")
        return access
    }, get: { endpoint, presented in
        require(presented == access, "the verified desktop token is used only by the prepared request")
        events.append(endpoint.rawValue)
        if endpoint == .profile {
            return try CLIJSON.encode(["account": ["uuid": responseOwner], "organization": ["uuid": responseOrganization]])
        }
        if revokeBeforeCommit { revision = "two" }
        return try CLIJSON.encode(["seven_day_fable": ["utilization": 38]])
    })
    func newSignIn() {
        desktop.updateTerminalSignIn {
            $0.observeDesktop(account: nil, signedIn: false)
            $0.observeDesktop(account: owner.accountID, signedIn: true)
        }
    }
    newSignIn()
    require(desktop.terminalSignIn.awaitsDesktopIdentity, "a new sign-in waits for the desktop's own identity")
    let desktopTime = try await desktop.refreshCurrentDesktopUsage(operations: prepared)
    require(desktop.terminalSignIn.pending != nil && !desktop.terminalSignIn.awaitsDesktopIdentity,
            "the desktop's verified identity releases the terminal sign-in")
    require(desktop.confirmedDesktop?.identity.samePrincipal(as: owner) == true, "the server's answer names the desktop's organization")
    desktop.confirmedDesktop = nil
    newSignIn()
    require(events == ["route", "readAccess", "profile", "usage"] && desktop.cliStatus == .needsLogin
            && desktop.active?.snapshot?.weeklyFable?.used == 38 && desktop.lastRefresh == desktopTime,
            "desktop-only login updates the active quota without changing independent CLI status")
    events = []
    desktop.profiles[0].snapshot?.identityTokenDigest = nil
    responseOwner = "wrong-fixture-account"
    do {
        _ = try await desktop.refreshCurrentDesktopUsage(operations: prepared)
        preconditionFailure("quota must not be sent for a mismatched desktop login")
    } catch { require(events == ["route", "readAccess", "profile"] && desktop.lastRefresh == desktopTime, "identity mismatch retains last sample") }
    require(desktop.terminalSignIn.awaitsDesktopIdentity, "a mismatched desktop identity never releases the terminal sign-in")
    require(desktop.confirmedDesktop == nil, "and never confirms the saved organization")
    responseOwner = owner.accountID!
    // The same account signed in again with another organization.
    events = []; responseOrganization = "another-fixture-organization"
    let keptIdentity = desktop.active?.snapshot?.identity
    // A launch reads this file, even when the app has quit since. An ordinary login is left as it was.
    func years(_ created: Date) -> CLIYearLogin.Store {
        .init(info: { _ in .init(createdAt: created) }, token: { _ in nil }, save: { _, _, _ in }, remove: { _ in })
    }
    func routeAfterChange() async throws -> String {
        try FileManager.default.createDirectory(at: routeFiles.directory, withIntermediateDirectories: true)
        try CLIPrivateFile.write(Data("a verified route".utf8), to: desktop.cliRouteFile)
        desktop.cliUsesYearLogin = false
        _ = try? await desktop.refreshCurrentDesktopUsage(operations: prepared)
        return try String(contentsOf: desktop.cliRouteFile, encoding: .utf8)
    }
    require(try await routeAfterChange() == "a verified route", "an ordinary login keeps its route")
    desktop.yearLogins = years(Date().addingTimeInterval(-366 * 86400))
    require(try await routeAfterChange() == "a verified route", "an expired one-year login is out of use, so nothing is stopped")
    desktop.yearLogins = .init(info: { _ in throw SafetyError("locked") }, token: { _ in nil }, save: { _, _, _ in }, remove: { _ in })
    require(try await routeAfterChange() == CLIRoute.invalidRouteSentinel, "a keychain that cannot be read stops the route")
    let apiDesktop = Store(demo: true, demoScope: .api, fixtureFiles: routeFiles)
    apiDesktop.yearLogins = years(Date())
    try CLIPrivateFile.write(Data("the API route".utf8), to: apiDesktop.cliRouteFile)
    do {
        _ = try await apiDesktop.refreshDesktopUsage(for: apiDesktop.current, operations: prepared)
        preconditionFailure("another organization's quota must not be mixed in")
    } catch { require(error.localizedDescription == Store.organizationChanged.localizedDescription
                      && (try? String(contentsOf: apiDesktop.cliRouteFile, encoding: .utf8)) == "the API route", "an API desktop keeps its own route") }
    desktop.yearLogins = years(Date())
    require(try await routeAfterChange() == CLIRoute.invalidRouteSentinel,
            "a one-year login's route is gone at once, even if no status check has reported it yet")
    events = []
    desktop.cliUsesYearLogin = true
    do {
        _ = try await desktop.refreshCurrentDesktopUsage(operations: prepared)
        preconditionFailure("another organization's quota must not be mixed in")
    } catch { require(error.localizedDescription == Store.organizationChanged.localizedDescription && events == ["route", "readAccess", "profile"]
                      && desktop.lastRefresh == desktopTime && desktop.active?.snapshot?.identity == keptIdentity,
                      "a changed organization is named and the old quota stays") }
    require(desktop.confirmedDesktop?.identity.organizationID == responseOrganization && !desktop.cliUsesYearLogin && desktop.cliStatusCheckedAt == nil,
            "and the terminal's earlier confirmation no longer counts")
    // The app starts again, or another account is confirmed in between. Only the server can clear this.
    func staysOff(_ store: Store) -> Bool {
        do { _ = try store.yearLoginStatus(CLIBinding(identity: owner, choice: .isolated, directory: root.appendingPathComponent("year-terminal"))) }
        catch { return error.localizedDescription == Store.organizationChanged.localizedDescription }
        return false
    }
    let restarted = Store(demo: true, fixtureFiles: routeFiles)
    restarted.yearLogins = years(Date())
    require(restarted.confirmedDesktop == nil && staysOff(restarted), "a restart does not bring the old organization back")
    try restarted.recordDesktopOrganization(CLIIdentity(accountID: "a-colleague", organizationID: owner.organizationID, email: nil))
    require(staysOff(restarted), "confirming another account of the saved organization does not either")
    func restart() -> Store {
        let store = Store(demo: true, fixtureFiles: routeFiles)
        store.yearLogins = years(Date())
        return store
    }
    let ownRecord = desktop.desktopOrganizationFile(owner)!
    let record = try Data(contentsOf: ownRecord)
    for damaged in ["", "not an organization"] {
        try Data(damaged.utf8).write(to: ownRecord)
        try restarted.recordDesktopOrganization(CLIIdentity(accountID: "yet-another", organizationID: damaged + "x", email: nil))
        require(staysOff(restart()), "a damaged record waits for this account's own answer, not for another's")
    }
    // Restored from a backup: readable by others, still naming the saved organization, and the answer cannot be written.
    try Data(owner.organizationID!.lowercased().utf8).write(to: ownRecord)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ownRecord.path)
    let unwritable = restart(), elsewhere = CLIIdentity(accountID: owner.accountID, organizationID: "elsewhere", email: nil)
    require(!staysOff(unwritable), "a restored record is still read")
    try unwritable.recordDesktopOrganization(elsewhere)
    require(staysOff(unwritable) && staysOff(restart()), "and replaced by the next answer")
    // Two copies of Switcher: each has already heard an answer, and the other one hears the next.
    let first = restart(), second = restart()
    // Either may save a setting later, which publishes the route it confirmed earlier.
    let confirmedRoute = CLIBinding(identity: owner, choice: .isolated, directory: root.appendingPathComponent("year-terminal"))
    first.verifiedRoute = confirmedRoute; second.verifiedRoute = confirmedRoute
    for (hearing, other, organization, off) in [(first, second, owner, false), (second, first, elsewhere, true),
                                               (first, second, owner, false), (first, second, elsewhere, true), (second, first, owner, false)] {
        try hearing.recordDesktopOrganization(organization)
        for store in [hearing, other] {
            require(staysOff(store) == off && store.mayPublish(confirmedRoute) != off, "the latest saved answer counts in every running copy")
        }
    }
    try first.recordDesktopOrganization(elsewhere)
    second.yearLogins = .none
    require(second.mayPublish(confirmedRoute), "an ordinary login is published as before")
    second.verifiedRoute = nil
    require(!second.mayPublish(confirmedRoute), "and never without a confirmation")
    let records = ownRecord.deletingLastPathComponent()
    try Data(owner.organizationID!.lowercased().utf8).write(to: ownRecord)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: records.path)
    let readOnly = restart()
    do { try readOnly.recordDesktopOrganization(elsewhere); preconditionFailure("the fixture folder cannot be written") }
    catch { require(staysOff(readOnly), "an answer that could not be saved still counts") }
    // An ordinary account never notices: its quota is read as before.
    let ordinary = Store(demo: true, fixtureFiles: routeFiles)
    try Data("old".utf8).write(to: ownRecord)
    responseOrganization = owner.organizationID!
    ordinary.profiles[0].snapshot?.identityTokenDigest = nil
    _ = try await ordinary.refreshCurrentDesktopUsage(operations: prepared)
    require(ordinary.active?.snapshot?.weeklyFable?.used == 38 && (try? String(contentsOf: ownRecord, encoding: .utf8)) == "old",
            "the quota does not depend on this record")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: records.path)
    try record.write(to: ownRecord)
    // Back in the saved organization: the terminal is checked at once, even when the quota is refused.
    responseOrganization = owner.organizationID!
    var rechecked: [Bool] = []
    desktop.recheckTerminal = { rechecked.append(staysOff(desktop)) }
    let answered = prepared
    let quotaRefused = DesktopUsageOperations(context: answered.context, authorizeRoute: answered.authorizeRoute,
        readAccess: answered.readAccess, get: { endpoint, access in
            guard endpoint == .profile else { throw DesktopUsageHTTPFailure(status: 429, retryAfter: nil) }
            return try await answered.get(endpoint, access)
        })
    _ = try? await desktop.refreshCurrentDesktopUsage(operations: quotaRefused)
    require(rechecked == [false] && !staysOff(restart()), "returning to the saved organization lets the terminal start again")
    _ = try? await desktop.refreshCurrentDesktopUsage(operations: quotaRefused)
    require(rechecked.count == 1, "an unchanged organization needs no extra check")
    desktop.yearLogins = .none
    revokeBeforeCommit = true
    do {
        _ = try await desktop.refreshCurrentDesktopUsage(operations: prepared)
        preconditionFailure("a changed desktop login must discard an in-flight sample")
    } catch { require(desktop.lastRefresh == desktopTime, "a switched login cannot adopt the sample") }
    events = []
    prepared = .init(context: prepared.context, authorizeRoute: { throw SafetyError("wrong fixture region") },
                     readAccess: prepared.readAccess, get: prepared.get)
    do {
        _ = try await desktop.refreshCurrentDesktopUsage(operations: prepared)
        preconditionFailure("bad route must not query desktop usage")
    } catch { require(events.isEmpty, "bad route stops before credential access or HTTP calls") }
    // Only a complete query saves an identity, so a failed one can never publish a terminal route.
    revokeBeforeCommit = false
    desktop.profiles[0].snapshot = nil
    prepared = .init(context: prepared.context, authorizeRoute: {}, readAccess: prepared.readAccess, get: { endpoint, _ in
        guard endpoint == .profile else { throw DesktopUsageHTTPFailure(status: 429, retryAfter: nil) }
        return try CLIJSON.encode(["account": ["uuid": owner.accountID!], "organization": ["uuid": owner.organizationID!]])
    })
    do {
        _ = try await desktop.refreshCurrentDesktopUsage(operations: prepared)
        preconditionFailure("a rate-limited quota request is still a failure")
    } catch { require(desktop.active?.snapshot == nil, "a rate-limited first query saves no identity") }
    do {
        _ = try DesktopUsageHTTP.body("HTTP/2 429\r\nRetry-After: 120\r\n\r\n{}", now: desktopTime)
        preconditionFailure("429 cannot be considered usage")
    } catch let failure as DesktopUsageHTTPFailure {
        require(failure.retryAfter == desktopTime.addingTimeInterval(120), "desktop requests honor Retry-After")
    }
    let pipe = try await BoundedCLICommand.run(home: root, executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
        inherited: [:], timeoutSeconds: 3, graceSeconds: 1, input: Data("fixture-pipe-data".utf8))
    require(pipe.status == 0 && pipe.text == "fixture-pipe-data", "anonymous pipe supplies input and delivers EOF without a file")
    return checks
}
