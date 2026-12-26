import AppKit
import SwiftUI
import CryptoKit
import ServiceManagement
import Security
import Combine
import OSLog
import SwitcherCore

// Top-level initialization runs before desktop setup, while declaration-only test builds stay lazy.
private let cliRouteEntry: Void = CLILaunchRoute.runIfRequested()

// Claude Switcher — menu bar app that swaps Claude Desktop's data folder between accounts
// and shows live plan usage for each one.
//
// Active profile lives at ~/Library/Application Support/Claude (a real dir).
// Inactive profiles are parked at ~/Library/Application Support/Claude-Profiles/<name>.
// Switching = quit Claude, rename dirs (instant, same volume), relaunch.
// Current subscription usage refreshes silently; inactive profiles retain dated samples.

let bundleID = "com.anthropic.claudefordesktop"
let fm = FileManager.default
let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
let liveDir = support.appendingPathComponent("Claude")
let parkDir = support.appendingPathComponent("Claude-Profiles")
let currentFile = parkDir.appendingPathComponent(".current")
let legacyCacheDir = parkDir.appendingPathComponent(".cache")
// The upstream app also writes its own .cache, without the identity fields
// Preview needs for terminal matching. Never write back to that shared cache.
let cacheDir = support.appendingPathComponent("ClaudeSwitcher/usage-cache", isDirectory: true)
let defaultProfiles = ["Personal", "Business"]
let demoMode = CommandLine.arguments.contains("--demo") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewMode") as? Bool == true
let demoPopover = demoMode && (CommandLine.arguments.contains("--demo-popover")
    || Bundle.main.object(forInfoDictionaryKey: "CSPreviewPopover") as? Bool == true)

// MARK: - Data

struct Window: Codable { var used: Double; var resetsAt: Date? }

struct Snapshot: Codable {
    var email: String?
    var accountID: String?
    var organizationID: String?
    var identityTokenDigest: String?
    var name: String?
    var plan: String?
    var session: Window?
    var weekly: Window?
    var weeklyOpus: Window?
    var weeklySonnet: Window?
    var weeklyFable: Window?
    var extraEnabled: Bool?
    var fetchedAt: Date
    var identity: CLIIdentity { CLIIdentity(accountID: accountID, organizationID: organizationID, email: email) }
    /// Primary usage window for the menu bar: 5-hour limit first, falling back to weekly limits
    /// for accounts/plans without a 5-hour window (matching the card's metric priority).
    var primaryUsageWindow: Window? {
        session ?? weekly ?? weeklyFable ?? weeklySonnet ?? weeklyOpus
    }
}

enum ProfileUsageState: Equatable, Sendable { case notRequested, loading, cached, loaded, blocked, loginRequired, failed }

struct Profile: Identifiable {
    var id: String { name }
    let name: String
    var snapshot: Snapshot?
    var signedIn: Bool
    var error: String?
    var usageState: ProfileUsageState = .notRequested
    var live: Bool { usageState == .loaded && error == nil && snapshot.map { Date().timeIntervalSince($0.fetchedAt) < 600 } == true }
    mutating func beginUsageRefresh() { usageState = .loading; error = nil }
    mutating func blockUsageRefresh(_ reason: String) {
        usageState = .blocked
        if snapshot == nil { error = reason }
    }
    mutating func finishUsageRefresh(_ result: Result<Snapshot, Error>?) {
        switch result {
        case nil: signedIn = false; error = nil; usageState = .notRequested
        case .success(let value)?: snapshot = value; signedIn = true; error = nil; usageState = .loaded
        case .failure(let value)?:
            error = value.localizedDescription
            usageState = (value as? AccountUsageQuery.Failure) == .loginRequired ? .loginRequired : .failed
        }
    }
}

func currentProfile() -> String {
    (try? String(contentsOf: currentFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? defaultProfiles[0]
}

func confirmedCurrentProfile() throws -> String { try ProfileTransaction.currentName(at: currentFile) }

func profileDir(_ name: String) -> URL {
    name == currentProfile() ? liveDir : parkDir.appendingPathComponent(name)
}

func allProfileNames() -> [String] {
    let cur = currentProfile()
    let parked = ((try? fm.contentsOfDirectory(atPath: parkDir.path)) ?? [])
        .filter { !$0.hasPrefix(".") }
    var names = [cur] + parked.filter { $0 != cur }
    // stable order: defaults first, then alphabetical
    names.sort { a, b in
        let ia = defaultProfiles.firstIndex(of: a) ?? 99, ib = defaultProfiles.firstIndex(of: b) ?? 99
        return ia != ib ? ia < ib : a < b
    }
    return names
}

// MARK: - Token decryption (Electron safeStorage: "v10" + AES-128-CBC, PBKDF2-SHA1 "saltysalt")

let desktopTokenReader = DesktopTokenReader()

func err(_ s: String) -> NSError { NSError(domain: "switcher", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

func token(for directory: URL, allowExpired: Bool = false, allowInteraction: Bool = false) async throws -> String? {
    try await desktopTokenReader.read(directory: directory, allowExpired: allowExpired, allowInteraction: allowInteraction)
}

func parseDate(_ s: Any?) -> Date? {
    guard var s = s as? String else { return nil }
    if let dot = s.firstIndex(of: "."), let tz = s[dot...].firstIndex(where: { $0 == "+" || $0 == "Z" || $0 == "-" }) {
        s.removeSubrange(dot..<tz)
    }
    return ISO8601DateFormatter().date(from: s)
}

func window(_ o: Any?) -> Window? {
    guard let d = o as? [String: Any], let u = d["utilization"] as? Double else { return nil }
    return Window(used: u, resetsAt: parseDate(d["resets_at"]))
}

func getJSON(_ path: String, _ tok: String) async throws -> [String: Any] {
    var r = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/\(path)")!)
    r.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
    r.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    r.setValue("claude-switcher/1.0", forHTTPHeaderField: "User-Agent")
    r.timeoutInterval = 15
    let (data, resp) = try await URLSession.shared.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw ProfileHTTPFailure(code: code) }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
}

func planName(_ org: [String: Any]?) -> String? {
    let tier = (org?["rate_limit_tier"] as? String ?? "").lowercased()
    let type = (org?["organization_type"] as? String ?? "").lowercased()
    if tier.contains("20x") { return "Max 20x" }
    if tier.contains("5x") { return "Max 5x" }
    if type.contains("enterprise") { return "Enterprise" }
    if type.contains("team") { return "Team" }
    if type.contains("max") { return "Max" }
    if type.contains("pro") { return "Pro" }
    return type.isEmpty ? nil : type.capitalized
}

func loadCache(_ name: String, directory: URL = cacheDir, legacy: URL = legacyCacheDir) -> Snapshot? {
    guard ProfileTransaction.validName(name) else { return nil }
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    for root in [directory, legacy] {
        if let data = try? Data(contentsOf: root.appendingPathComponent("\(name).json")),
           let sample = try? dec.decode(Snapshot.self, from: data) { return sample }
    }
    return nil
}

func saveCache(_ name: String, _ s: Snapshot, directory: URL = cacheDir) {
    guard ProfileTransaction.validName(name) else { return }
    try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let output = directory.appendingPathComponent("\(name).json")
    try? enc.encode(s).write(to: output, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
}

func desktopTokenDigest(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    @Published var profiles: [Profile] = []
    @Published var current = "Personal"
    @Published var claudeRunning = false
    @Published var busy: String?
    @Published var lastRefresh: Date?
    @Published var banner: String?
    @Published var usageNotice: String?
    @Published var linkedUsageDetails: String?
    @Published var openAtLogin = false
    @Published var applicationUpdateNotice: String?
    @Published var updating = false
    lazy var cliConnection = makeCLIConnection()
    @Published var cliProfile: String?     // profile the terminal `claude` is logged in as
    @Published var cliEmail: String?
    @Published var cliStatus: CLILoginStatus = .unverified
    @Published var cliStatusDetail: String?
    @Published var cliStandaloneVerified = false
    @Published var cliStatusRefreshing = false
    @Published var cliStatusCheckedAt: Date?
    @Published var cliObservedIdentity: CLIIdentity?
    var cliStatusGeneration = 0
    @Published var cliExpectedEnd: Date?
    @Published var cliUsesYearLogin = false
    lazy var yearLogins: CLIYearLogin.Store = isDemo ? .none : .keychain
    @Published var yearAuthorization: YearAuthorization?
    @Published var yearLoginNotice: YearLoginNotice?
    @Published var showYearLoginSheet = false
    /// The account and organization the server last named for the desktop login on disk at that moment.
    var confirmedDesktop: (identity: CLIIdentity, revision: String)?
    /// The server's answers that could not be saved, by the file they belong in.
    var unsavedOrganizations: [URL: String] = [:]
    lazy var recheckTerminal: () async -> Void = { [weak self] in await self?.refreshAfterYearLoginChange() }
    @Published var cliShimNeedsUpgrade = false
    var verifiedRoute: CLIBinding?
    @Published var cliRecoveryChecking = false
    var cliScopeObservation: AnyCancellable?
    @Published var desktopOnlyOffer: DesktopOnlySwitchOffer?
    @Published private(set) var appLanguage = AppLocalization.defaultLanguage
    func setAppLanguage(_ value: String) {
        guard AppLocalization.isSupported(value), value != appLanguage else { return }
        appLanguage = value
        applicationUpdateNotice = nil
        if !isDemo { UserDefaults.standard.set(value, forKey: "applicationLanguage") }
        onLanguageChange?()
    }
    var onChange: (() -> Void)?
    var onLanguageChange: (() -> Void)?
    var onShowAccounts: (() -> Void)?
    var onPresentCopyWindow: (() -> Void)?
    func returnToAccounts() { onShowAccounts?() }
    let protection: ProtectionController
    let isDemo: Bool
    /// Demo accounts whose safety files live in a test's own folder, so writing them is harmless.
    let usesFixtureFiles: Bool
    var sessionMigrationEnabled: Bool { true }
    @Published var refreshing = false
    private var desktopObservation: DesktopLifecycleObservation?
    private var accountRefreshTimer: Timer?
    var localAccountObservation: LocalAccountObservation?
    var terminalSignIn = TerminalSignInFollowUp()
    var terminalSignInContinuing = false
    var usageRefreshPolicy = UsageRefreshPolicy()
    var desktopManualUsagePolicy = UsageRefreshPolicy()
    var automaticRefreshInProgress = false
    @Published var statusRefreshInProgress = false
    var usageCatchUpPending = false
    var lastRefreshDiagnostics: RefreshDiagnostics?
    var panelIsVisible: () -> Bool = { false }
    var currentCLIRecoveryRunning = false
    var currentCLIRecoveryDidRunNative = false
    var currentCLIRecoveryOutcome: CLICurrentRecoveryOutcome?
    var currentCLIRecoveryMessage: String?
    var currentCLIBackupPending: CLIProfileIdentity?
    @Published var cliBackupNotice: (target: CLIProfileIdentity, message: String)?
    /// Target whose terminal login did not follow the desktop; retry from the banner.
    @Published var cliFollowPending: String?
    /// True when default CLI is logged out but the current profile has a recoverable backup or isolated login.
    @Published var cliRecoverableForCurrent = false
    /// Profiles whose saved CLI refresh credentials were rejected as invalid/revoked this session.
    var cliRecoveryExhaustedProfiles: Set<String> = []
    /// An external account change observed by reloadList re-routes once the profile list is rebuilt.
    var routeAfterReload = false
    /// Non-nil when the last `updateCLIRoute()` failed validation/preparation and wrote `INVALID`.
    @Published var cliRouteError: String?
    /// True while a desktop profile switch is in flight so concurrent actions cannot republish the outgoing route.
    var cliRouteSuspendedForSwitch = false
    var lastCLIRouteLogSignature: String?
    /// Whether the PATH routing shim (`~/.local/share/claude-switcher-route/bin/claude`) is installed.
    @Published var cliShimInstalled = false
    var lastSkillRefresh: Date?
    @Published var cliSharePreferences: CLIRoute.SharePreferences = .personal
    @Published var showCLISharingSheet = false
    @Published var defaultCLISyncNeedsReview = false
    var currentCLIBackupAttemptAt: Date?
    var currentCLIRenewalPolicy = CLIRenewalPolicy()
    var currentCLIInspectionAt: Date?
    var currentCLIObservedLogin: (name: String, identity: CLIIdentity, version: String)?
    // Native CLI authorization is an opt-in capability; diagnostics and fake
    // tests never change the user's installed-app preference.
    var allowBackgroundCLIRenewal = false

    /// Fake accounts for README screenshots — touches no files, keychain or network.
    init(demo: Bool, demoScope: DesktopProtectionScope? = nil, fixtureFiles: SafetyFiles? = nil) {
        isDemo = true
        usesFixtureFiles = fixtureFiles != nil
        protection = ProtectionController(demo: true, testFiles: fixtureFiles, demoScope: demoScope)
        appLanguage = AppLocalization.normalized(Bundle.main.object(forInfoDictionaryKey: "CSPreviewLanguage") as? String ?? "zh")
        let now = Date()
        func snap(_ email: String, _ plan: String, _ s: Double, _ sh: Double, _ w: Double, _ wh: Double) -> Snapshot {
            Snapshot(email: email, name: nil, plan: plan,
                     session: Window(used: s, resetsAt: now.addingTimeInterval(sh * 3600)),
                     weekly: Window(used: w, resetsAt: now.addingTimeInterval(wh * 3600)),
                     weeklyOpus: nil, extraEnabled: false, fetchedAt: now)
        }
        current = "Personal"
        cliProfile = "Personal"
        cliEmail = "ada@lovelace.dev"
        claudeRunning = true
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewDesktopStopped") as? Bool == true {
            claudeRunning = false
        }
        lastRefresh = now
        profiles = [
            Profile(name: "Personal", snapshot: snap("ada@lovelace.dev", "Max 5x", 28, 3.3, 61, 50), signedIn: true),
            Profile(name: "Business", snapshot: snap("ada@analytical.co", "Team", 86, 1.2, 74, 98), signedIn: true),
            Profile(name: "Side Project", snapshot: nil, signedIn: false),
        ]
        // Reproduce weekly-only, signed-out and expired cards together without real accounts.
        let mixedUsage = CommandLine.arguments.contains("--demo-mixed-usage")
        if mixedUsage {
            var weekly = snap("studio.personal@example.invalid", "Max 20x", 0, 1, 39, 110)
            weekly.session = nil
            weekly.fetchedAt = now.addingTimeInterval(-120)
            var old = snap("design.studio@example.invalid", "Max 20x", 30, -101, 10, -30)
            old.fetchedAt = now.addingTimeInterval(-104 * 3600)
            profiles = [
                Profile(name: "Personal", snapshot: weekly, signedIn: true),
                Profile(name: "Business", snapshot: nil, signedIn: false),
                Profile(name: "Design", snapshot: old, signedIn: true)
            ]
            cliEmail = weekly.email
            lastRefresh = now.addingTimeInterval(-120)
        }
        for index in profiles.indices {
            profiles[index].usageState = profiles[index].snapshot == nil ? .notRequested : .loaded
            profiles[index].snapshot?.accountID = "demo-account-" + profiles[index].name
            profiles[index].snapshot?.organizationID = "demo-org-" + profiles[index].name
        }
        if mixedUsage { profiles[2].usageState = .cached }
        if CommandLine.arguments.contains("--demo-partial-reset") {
            profiles[0].snapshot?.session?.resetsAt = now.addingTimeInterval(-90)
        }
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewUsageExpired") as? Bool == true {
            for index in profiles.indices where profiles[index].snapshot != nil {
                profiles[index].snapshot?.fetchedAt = now.addingTimeInterval(-48 * 3600)
                profiles[index].snapshot?.session?.resetsAt = now.addingTimeInterval(-24 * 3600)
                profiles[index].snapshot?.weekly?.resetsAt = now.addingTimeInterval(-3600)
                profiles[index].usageState = .cached
            }
            lastRefresh = nil
        }
        cliStatus = .matched
        cliStatusCheckedAt = now
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewCLIUnverified") as? Bool == true {
            cliStatus = .unverified; cliStatusCheckedAt = nil
        }
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewCLIRefreshing") as? Bool == true {
            cliStatusRefreshing = true
        }
        cliStatusDetail = "演示：默认保存登录与桌面一致，不表示已运行的 CLI 会话。"
        if cliStatus == .unverified { cliStatusDetail = nil }
        if protection.desktopScope != .subscription {
            cliStatus = .unverified; cliStandaloneVerified = true; cliProfile = nil
            cliStatusDetail = nil
        }
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewCLIReported") as? Bool == true {
            cliStatus = .reported; cliStandaloneVerified = false
            cliStatusDetail = "官方 CLI 报告已登录；尚未验证在线有效性。"
            cliStatusCheckedAt = Date()
        }
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewCLIRefreshNeeded") as? Bool == true {
            cliStatus = .refreshNeeded; cliStandaloneVerified = false
            cliStatusDetail = "保存凭据待 CLI 刷新；不代表终端已退出登录。"
            cliStatusCheckedAt = Date()
        }
        if Bundle.main.object(forInfoDictionaryKey: "CSPreviewCLIMetadata") as? Bool == true {
            cliStatus = .unverified; cliStandaloneVerified = false
            cliStatusDetail = nil; cliStatusCheckedAt = nil
        }
        if CommandLine.arguments.contains("--demo-follow") { cliShimInstalled = true }
        if CommandLine.arguments.contains("--demo-signed-out") {
            cliStatus = .needsLogin; cliProfile = nil; cliEmail = nil; cliStatusDetail = nil
        }
        if CommandLine.arguments.contains("--demo-timeout") {
            cliStatus = .unverified; cliStatusDetail = "登录状态暂未确认，请稍后重试。"
        }
        if CommandLine.arguments.contains("--demo-expiring") {
            cliExpectedEnd = now.addingTimeInterval(2 * 86400)
        }
        if CommandLine.arguments.contains("--demo-en") { appLanguage = "en" }
        // Model an externally changed terminal login only when explicitly requested for QA.
        if CommandLine.arguments.contains("--demo-cli-mismatch") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewCLIMismatch") as? Bool == true {
            cliProfile = "Business"
            cliEmail = profiles.first { $0.name == cliProfile }?.snapshot?.email
            cliStatus = .different
        }
        if CommandLine.arguments.contains("--demo-many") || Bundle.main.object(forInfoDictionaryKey: "CSPreviewManyAccounts") as? Bool == true {
            profiles += (1...9).map { number in
                Profile(name: "演示账号 \(number) · 较长名称", snapshot: snap("demo\(number)@example.com", "Max", 20, 2, 35, 72), signedIn: true)
            }
        }
        if let state = Bundle.main.object(forInfoDictionaryKey: "CSPreviewUsageState") as? String,
           let index = profiles.firstIndex(where: { $0.name == "Business" }) {
            profiles[index].snapshot = nil
            profiles[index].usageState = state == "loading" ? .loading : state == "failed" ? .failed : state == "blocked" ? .blocked : .notRequested
            profiles[index].error = state == "blocked" ? "演示：保护检查未通过，尚未获取用量。" : state == "failed" ? "演示：用量请求失败。" : nil
        }
        observeCLIStatusScope()
    }

    func toggleOpenAtLogin() {
        if isDemo { openAtLogin.toggle(); return }
        do {
            if openAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { banner = "Open at login failed: \(error.localizedDescription)" }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    nonisolated static func loadApplicationLanguage(from defaults: UserDefaults) -> String {
        if let savedLanguage = defaults.string(forKey: "applicationLanguage") {
            return AppLocalization.normalized(savedLanguage)
        }
        let legacyLanguage = defaults.string(forKey: "importInterfaceLanguage")
        let language = AppLocalization.normalized(legacyLanguage ?? AppLocalization.defaultLanguage)
        defaults.set(language, forKey: "applicationLanguage")
        if legacyLanguage != nil { defaults.removeObject(forKey: "importInterfaceLanguage") }
        return language
    }

    init() {
        isDemo = false
        usesFixtureFiles = false
        protection = ProtectionController()
        protection.automaticProtectionBlocked = { [weak self] in self?.busy != nil }
        observeCLIStatusScope()
        appLanguage = Self.loadApplicationLanguage(from: .standard)
        allowBackgroundCLIRenewal = UserDefaults.standard.bool(forKey: "allowBackgroundCLIRenewal")
        openAtLogin = SMAppService.mainApp.status == .enabled
        try? fm.createDirectory(at: parkDir, withIntermediateDirectories: true)
        terminalSignIn = TerminalSignInFollowUp(offered: Set(UserDefaults.standard.stringArray(forKey: Self.terminalSignInOfferedKey) ?? []))
        if !fm.fileExists(atPath: currentFile.path) {
            try? defaultProfiles[0].write(to: currentFile, atomically: true, encoding: .utf8)
        }
        for p in defaultProfiles where p != currentProfile() {
            try? fm.createDirectory(at: parkDir.appendingPathComponent(p), withIntermediateDirectories: true)
        }
        reloadList()
        reloadCLIRoutingPreferences()
        updateCLIRoute()
        if let savedPending = UserDefaults.standard.string(forKey: Self.cliFollowPendingKey) {
            // Directory routing has no pending follow; clear any value left by an older version.
            UserDefaults.standard.removeObject(forKey: Self.cliFollowPendingKey)
            _ = savedPending
        }
        desktopObservation = DesktopLifecycleObservation(center: NSWorkspace.shared.notificationCenter) { [weak self] note in
            MainActor.assumeIsolated {
                if note.name == NSWorkspace.didWakeNotification {
                    Task { @MainActor in await self?.automaticRefresh(forceCLICheck: true, trigger: .wake) }
                    return
                }
                guard let application = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      application.bundleIdentifier == bundleID else { return }
                self?.reloadList(); self?.protection.refreshStatus()
                Task { @MainActor in await self?.automaticRefresh(forceCLICheck: true) }
            }
        }
        // One lightweight local observation per tick; the policy separately gates network requests.
        accountRefreshTimer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.automaticRefresh() }
        }
        RunLoop.main.add(accountRefreshTimer!, forMode: .common)
        Task { await automaticRefresh() }
    }

    deinit { accountRefreshTimer?.invalidate() }

    var active: Profile? { profiles.first { $0.name == current } }

    /// Keep completed status visible. Opening catches up stale data without prompting.
    func panelWillOpen() {
        reloadList()
        protection.refreshScope()
        protection.refreshStatus()
        Task {
            if automaticRefreshInProgress {
                await refreshCLI(verify: false)
            } else {
                await automaticRefresh(forceCLICheck: true, trigger: .panel)
            }
        }
    }


    func reloadList() {
        guard !isDemo else { return }
        let observedProfile = currentProfile()
        if current != observedProfile {
            current = observedProfile
            if cliFollowPending != nil && cliFollowPending != observedProfile { setCLIFollowPending(nil) }
            resetCurrentCLIRecoveryObservation(); invalidateCLIStatus()
            routeAfterReload = true
        }
        claudeRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        profiles = allProfileNames().map { n in
            if var existing = profiles.first(where: { $0.name == n }) {
                existing.signedIn = profileHasLocalData(directory: profileDir(n), cached: existing.snapshot)
                return existing
            }
            let snapshot = loadCache(n)
            return Profile(name: n, snapshot: snapshot, signedIn: profileHasLocalData(directory: profileDir(n), cached: snapshot),
                           usageState: snapshot == nil ? .notRequested : .cached)
        }
        if routeAfterReload { routeAfterReload = false; updateCLIRoute() }
        onChange?()
    }

    /// Accept only a result still bound to the profile observed when this round
    /// started. Failed reads retain the original quota sample and update time.
    func acceptSubscriptionUsageResult(_ result: Result<Snapshot, Error>?, for name: String,
                                       contextUnchanged: Bool) {
        guard let index = profiles.firstIndex(where: { $0.name == name }) else { return }
        guard contextUnchanged else {
            profiles[index].finishUsageRefresh(.failure(err("查询期间账号档案已变化，未采纳旧用量结果。")))
            return
        }
        profiles[index].finishUsageRefresh(result)
        if case .success(let snapshot)? = result {
            if !isDemo { saveCache(name, snapshot) }
            lastRefresh = snapshot.fetchedAt
        }
    }

    func refresh(allowInteraction: Bool = false) async {
        if !allowInteraction { await automaticRefresh(); return }
        guard !isDemo, !updating, !refreshing, busy == nil, !statusRefreshInProgress else { return }
        if allowInteraction && !usageRefreshPolicy.permitsExplicitRequest(profile: current, now: Date()) {
            usageNotice = "额度查询受限，将按服务器指定时间重试。";return
        }
        refreshing = true
        defer { refreshing = false }
        if allowInteraction { usageRefreshPolicy.began(profile: current, now: Date()) }
        reloadList()
        protection.refreshScope()
        await refreshCLI(verify: false)
        usageNotice = nil
        for index in profiles.indices {
            profiles[index].usageState = profiles[index].snapshot == nil ? .notRequested : .cached
            profiles[index].error = nil
        }
        // Desktop identity verification can require an explicit route check.
        // Quota only consumes the CLI’s existing local sample.
        if allowInteraction {
            let decision = await protection.preflight(target: .subscriptionUsage)
            guard decision.allowed else {
                usageNotice = decision.message
                for index in profiles.indices { profiles[index].blockUsageRefresh(decision.message) }
                onChange?(); return
            }
        }
        do {
            try await refreshAccountAndUsage(allowInteraction: allowInteraction)
        } catch { usageNotice = error.localizedDescription }
        if allowInteraction { await refreshCLI(verify: false) }
        onChange?()
    }

    /// UUID/organization matching, never display email alone, selects the card.
    /// Inactive or ambiguous identities remain honest historical caches.
    func applyOfficialUsage(_ sample: OfficialCLIUsageCache?) {
        guard let sample else {
            usageNotice = "官方 CLI 尚无可读用量缓存，请在 Claude Code 中查看 /usage 后重试。"; return
        }
        let matches = profiles.indices.filter { index in
            CLIReportedStatus.sameAccountRecord(profiles[index].snapshot?.identity, sample.identity) == true
        }
        guard matches.count == 1, let index = matches.first,
              var snapshot = profiles[index].snapshot, snapshot.identity.samePrincipal(as: sample.identity) else {
            usageNotice = "官方 CLI 账号未能唯一匹配保存档案，未改写任何账号额度。"; return
        }
        guard sample.fetchedAt >= snapshot.fetchedAt else {
            usageNotice = "官方 CLI 缓存较旧，保留已保存的较新用量。"; return
        }
        snapshot.session = sample.session.map { Window(used: $0.used, resetsAt: $0.resetsAt) }
        snapshot.weekly = sample.weekly.map { Window(used: $0.used, resetsAt: $0.resetsAt) }
        snapshot.weeklyOpus = sample.weeklyOpus.map { Window(used: $0.used, resetsAt: $0.resetsAt) }
        snapshot.weeklySonnet = sample.weeklySonnet.map { Window(used: $0.used, resetsAt: $0.resetsAt) }
        snapshot.weeklyFable = sample.weeklyFable.map { Window(used: $0.used, resetsAt: $0.resetsAt) }
        snapshot.fetchedAt = sample.fetchedAt
        acceptSubscriptionUsageResult(.success(snapshot), for: profiles[index].name, contextUnchanged: true)
    }

    func addProfile(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard ProfileTransaction.validName(name),
              !profiles.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            banner = "账号名称为空、重复或包含不支持的字符。"; return
        }
        if isDemo { profiles.append(Profile(name: name, snapshot: nil, signedIn: false)); return }
        try? fm.createDirectory(at: parkDir.appendingPathComponent(name), withIntermediateDirectories: true)
        reloadList()
        Task { await refresh() }
    }

    func openProtectedClaude() async {
        guard busy == nil, !statusRefreshInProgress else { return }
        banner = nil
        busy = "检查网络与地区…"
        defer { busy = nil }
        let decision = await protection.preflight()
        guard decision.allowed else { banner = decision.message; return }
        if !isDemo {
            do { try await launchProtectedDesktop(files: protection.files); protection.refreshStatus() }
            catch {
                banner = "打开 Claude 失败：" + error.localizedDescription
                reloadAfterOperation(); return
            }
        }
        reloadAfterOperation()
        // An explicit first open should initialize account information as well.
        // Showing an already-known desktop does not start another usage query.
        if !isDemo && needsActiveAccountBootstrap {
            busy = nil
            await refresh(allowInteraction: true)
        }
    }

    func switchTo(_ target: String) async {
        guard !accountSwitchLocked else { return }
        desktopOnlyOffer = nil
        banner = nil
        if isDemo {
            await switchDesktopOnly(from: current, to: target)
            return
        }
        guard let cur = try? confirmedCurrentProfile() else {
            banner = "当前档案标记缺失、不可读或无效；未修改登录和目录，请先确认原工具的档案状态。"; return
        }
        guard ProfileTransaction.validName(cur), ProfileTransaction.validName(target) else {
            banner = "档案标记或目标名称无效，未修改登录和目录。"; return
        }
        if target == cur { await openProtectedClaude(); return }
        await switchDesktopOnly(from: cur, to: target)
        if current == target { observeSwitchedDesktop() }
        await automaticRefresh()
    }

    private func reloadAfterOperation() { if !isDemo { reloadList() } }


}

func quitClaude() async -> Bool {
    let running = { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }
    let applications = running()
    guard !applications.isEmpty else { return true }
    let lifecycleLog = Logger(subsystem: "dev.claudeswitcher", category: "desktop-lifecycle")
    lifecycleLog.notice("Account switch requested Claude Desktop to quit")
    applications.forEach { $0.terminate() }
    for _ in 0..<60 where !running().isEmpty { try? await Task.sleep(nanoseconds: 250_000_000) }
    let closed = running().isEmpty
    let result = closed ? "closed" : "still_running"
    lifecycleLog.notice("Account switch close result: \(result, privacy: .public)")
    return closed
}

@discardableResult
func launchClaude() async throws -> NSRunningApplication {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
        throw err("未找到 Claude 桌面客户端，请先安装。")
    }
    return try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
}

// MARK: - Terminal (Claude Code CLI) login
//
// The CLI keeps its login in the keychain item "Claude Code-credentials" (key `claudeAiOauth`,
// next to MCP server logins under `mcpOAuth`, which stay shared) and the account details in
// ~/.claude.json `oauthAccount`. Parked logins go in our own keychain item, one per profile.
// Native Security APIs update existing entries; only the owned OAuth field is swapped.

let cliService = "Claude Code-credentials"
let switcherService = "Claude Switcher"
let cliCurrentFile = parkDir.appendingPathComponent(".cli-current")
let claudeJSON = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude.json")

func readKeychain(service: String, account: String, allowInteraction: Bool = false) throws -> [String: Any]? {
    guard let data = try KeychainReadAccess.read(service: service, account: account,
                                                  allowInteraction: allowInteraction) else { return nil }
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw err("钥匙串凭据格式异常，未修改登录。")
    }
    return json
}

func writeKeychain(service: String, account: String, json: [String: Any], ifUnchangedSince expected: Data? = nil, expectAbsent: Bool = false) throws {
    let data = try JSONSerialization.data(withJSONObject: json)
    if let expected {
        guard let existing = try KeychainReadAccess.read(service: service, account: account, allowInteraction: false),
              try CLIJSON.encode(CLIJSON.object(existing)) == CLIJSON.encode(CLIJSON.object(expected)) else {
            throw err("钥匙串登录在写入前已由其他程序更新，未覆盖。")
        }
    }
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service, kSecAttrAccount as String: account]
    var status = expectAbsent ? errSecItemNotFound : SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound && expected == nil {
        var newItem = query; newItem[kSecValueData as String] = data
        status = SecItemAdd(newItem as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw err("无法保存钥匙串登录（状态 \(status)）。") }
}

// Code session enumeration and copying live in SwitcherCore/ThreadRepository.swift.

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    private var popoverDismissal: PopoverDismissalController?
    var store: Store!
    var previewWindow: NSWindow?
    var previewContentHeight: CGFloat?
    var previewNote: NSTextField?
    var previewButton: NSButton?
    private var titleModeObservation: AnyCancellable?
    private var activeObservation: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated {
            store = demoMode ? Store(demo: true) : Store()
            ApplicationUpdater.shared.installHandler = { [weak self] file, release, checksum, build in
                guard let store = self?.store else { throw SafetyError("界面未就绪，未开始安装。") }
                try await ApplicationInstall.request(file: file, release: release, checksum: checksum, currentBuild: build, store: store)
            }
            Task { await ApplicationInstall.acknowledgePending(store: self.store) }
            ApplicationUpdatePresentation.shared.onWillPresent = { [weak self] in self?.popover.close() }
            if !demoMode { ApplicationUpdater.shared.startAutomaticChecks() }
            store.onChange = { [weak self] in self?.updateTitle() }
            titleModeObservation = store.protection.$desktopScope.removeDuplicates().dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateTitle() } }
            store.onLanguageChange = { [weak self] in self?.updateLanguage() }
            activeObservation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                object: NSApp, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let connection = self?.store?.cliConnection, connection.phase == .waitingForLogin else { return }
                    Task { await connection.confirmLogin() }
                }
            }
            store.onShowAccounts = { [weak self] in self?.showPanel() }
            store.onPresentCopyWindow = { [weak self] in self?.popover.close() }
            store.panelIsVisible = { [weak self] in self?.popover.isShown == true }
            popover.behavior = .transient
            popover.animates = true
            popover.appearance = NSAppearance(named: .darkAqua)
            let host = NSHostingController(rootView: MenuBarPanel(store: store))
            // Let the popover track the SwiftUI size; otherwise it's positioned at its initial
            // (too small) size and the grown content spills up past the menu bar.
            host.sizingOptions = [.preferredContentSize]
            popover.contentViewController = host
            item.button?.target = self
            item.button?.action = #selector(toggle)
            popoverDismissal = PopoverDismissalController()
            popoverDismissal?.attach(to: popover, anchor: item.button)
            updateTitle()
            rebuildMainMenu()
            let transferPreview = demoMode && Bundle.main.object(forInfoDictionaryKey: "CSPreviewTransfer") as? Bool == true
            if transferPreview {
                item.isVisible = false
                DispatchQueue.main.async {
                    CopyWindow.show(self.store)
                }
            }
            if demoMode && !demoPopover {
                let initialViewportHeight = max(1, (NSScreen.main?.visibleFrame.height ?? 800) * 0.75)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: initialViewportHeight),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                window.title = appText("demo.windowTitle", language: store.appLanguage)
                window.isReleasedWhenClosed = false
                let contentRect = window.contentRect(forFrameRect: window.frame)
                let decorationHeight = window.frame.height - contentRect.height
                let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
                let maxContentHeight = max(1, visibleFrame.height - decorationHeight)
                window.contentViewController = NSHostingController(rootView: DemoPanel(
                    store: store,
                    initialViewportHeight: initialViewportHeight,
                    maxContentHeight: maxContentHeight
                ) { [weak self] height in
                    self?.resizePreviewWindow(to: height)
                })
                window.appearance = NSAppearance(named: .darkAqua)
                window.center()
                previewWindow = window
                if !transferPreview { DispatchQueue.main.async { self.toggle() } }
            }
            if demoPopover {
                item.isVisible = false
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 104),
                                      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.title = appText("demo.popoverTitle", language: store.appLanguage)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 104))
                let note = NSTextField(labelWithString: appText("demo.note", language: store.appLanguage))
                note.font = .systemFont(ofSize: 11)
                note.textColor = .secondaryLabelColor
                note.alignment = .center
                note.frame = NSRect(x: 12, y: 66, width: 276, height: 18)
                content.addSubview(note)
                previewNote = note
                let button = NSButton(title: appText("demo.openPopover", language: store.appLanguage), target: self, action: #selector(openPreviewPopover(_:)))
                button.bezelStyle = .rounded
                button.font = .systemFont(ofSize: 13, weight: .medium)
                button.frame = NSRect(x: 60, y: 20, width: 180, height: 32)
                content.addSubview(button)
                previewButton = button
                popoverDismissal?.attach(to: popover, anchor: button)
                window.contentView = content
                window.center()
                if let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame {
                    window.setFrameTopLeftPoint(NSPoint(x: visibleFrame.midX - window.frame.width / 2,
                                                       y: visibleFrame.maxY - 12))
                }
                previewWindow = window
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                DispatchQueue.main.async { self.openPreviewPopover(button) }
            }
        }
    }

    @MainActor func rebuildMainMenu() {
        let applicationMenu = NSMenu()
        let rootItem = NSMenuItem()
        applicationMenu.addItem(rootItem)
        let commands = NSMenu()
        commands.addItem(withTitle: appText("menu.open", language: store.appLanguage),
                         action: #selector(showPanel), keyEquivalent: "o").target = self
        if !demoMode || CommandLine.arguments.contains("--demo-updates") {
            commands.addItem(withTitle: appText("settings.checkForUpdates", language: store.appLanguage),
                             action: #selector(showApplicationUpdates), keyEquivalent: "").target = self
        }
        commands.addItem(.separator())
        commands.addItem(withTitle: appText("menu.quit", language: store.appLanguage),
                         action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        rootItem.submenu = commands
        ApplicationMenus.addEditMenu(to: applicationMenu, language: store.appLanguage)
        NSApp.mainMenu = applicationMenu
    }

    @MainActor func updateLanguage() {
        rebuildMainMenu()
        if demoMode {
            previewWindow?.title = appText(demoPopover ? "demo.popoverTitle" : "demo.windowTitle", language: store.appLanguage)
            previewNote?.stringValue = appText("demo.note", language: store.appLanguage)
            previewButton?.title = appText("demo.openPopover", language: store.appLanguage)
        }
        CopyWindow.updateTitle(store: store, language: store.appLanguage)
    }

    @MainActor func resizePreviewWindow(to contentHeight: CGFloat) {
        guard let window = previewWindow, contentHeight.isFinite, contentHeight > 0 else { return }
        if let previous = previewContentHeight, abs(previous - contentHeight) < 0.5 { return }
        previewContentHeight = contentHeight

        let oldFrame = window.frame
        let contentRect = window.contentRect(forFrameRect: oldFrame)
        let decorationHeight = oldFrame.height - contentRect.height
        let decorationWidth = oldFrame.width - contentRect.width
        let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame ?? oldFrame
        let height = min(contentHeight + decorationHeight, visibleFrame.height)
        var frame = NSRect(x: oldFrame.minX, y: oldFrame.maxY - height,
                           width: 500 + decorationWidth, height: height)
        frame.origin.y = min(max(frame.origin.y, visibleFrame.minY), visibleFrame.maxY - frame.height)
        guard abs(oldFrame.height - frame.height) > 0.5
                || abs(oldFrame.width - frame.width) > 0.5
                || abs(oldFrame.minX - frame.minX) > 0.5
                || abs(oldFrame.minY - frame.minY) > 0.5 else { return }
        window.setFrame(frame, display: true, animate: false)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if store?.busy != nil || store?.protection.working == true || store?.cliConnection.isBusy == true || (store.map { CopyWindow.isWorking(for: $0) } ?? false) {
                store?.banner = "操作正在进行，完成后即可退出界面。"
                return .terminateCancel
            }
            if let store, store.yearAuthorization != nil {
                Task { @MainActor in
                    await store.stopYearAuthorization()
                    sender.reply(toApplicationShouldTerminate: true)
                }
                return .terminateLater
            }
            return .terminateNow
        }
    }

    static func menuBarTitle(scope: DesktopProtectionScope, current: String, snapshot: Snapshot?) -> String {
        let initial = current.prefix(1).uppercased()
        guard scope == .subscription else {
            return scope == .api ? " API" : " \(initial)"
        }
        let remaining = left(snapshot?.primaryUsageWindow)
        return remaining.map { " \(initial) · \(pct($0))%" } ?? " \(initial)"
    }

    @MainActor func updateTitle() {
        guard let b = item.button else { return }
        let scope = store.protection.desktopScope
        b.title = Self.menuBarTitle(scope: scope, current: store.current, snapshot: store.active?.snapshot)
        b.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Claude Switcher")
        b.imagePosition = .imageLeading
        // The menu-bar title already conveys the state. Avoid a redundant
        // AppKit help tag that can remain onscreen after the panel closes.
        b.toolTip = nil
        b.setAccessibilityLabel(scope == .api ? "Claude Switcher, API" : "Claude Switcher, \(store.current)")
    }

    @objc func toggle() {
        MainActor.assumeIsolated {
            if let previewWindow {
                previewWindow.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            if popover.isShown { popover.close(); return }
            guard let b = item.button else { return }
            store.panelWillOpen()
            if let v = popover.contentViewController?.view {
                v.layoutSubtreeIfNeeded()
                popover.contentSize = v.fittingSize
            }
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc func openPreviewPopover(_ sender: NSButton) {
        MainActor.assumeIsolated {
            guard demoPopover else { return }
            if popover.isShown { popover.close() }
            store.panelWillOpen()
            if let v = popover.contentViewController?.view {
                v.layoutSubtreeIfNeeded()
                popover.contentSize = v.fittingSize
            }
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc func showPanel() {
        if !popover.isShown { toggle() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }

    @MainActor @objc func showApplicationUpdates() {
        store.checkApplicationUpdates()
    }
}

if CommandLine.arguments.contains("--stop-protection") || CommandLine.arguments.contains("--protection-status") {
    let files = SafetyFiles(directory: support.appendingPathComponent("ClaudeSwitcher"))
    let service = GuardService(files: files, helper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ClaudeGuard"))
    if CommandLine.arguments.contains("--stop-protection") {
        do { try service.disable(); print("Protection stopped. Account data retained."); exit(0) }
        catch { print(error.localizedDescription); exit(1) }
    }
    let config = try? files.loadConfig()
    let report: [String: Any] = ["enabled": config?.enabled ?? false, "targetCountry": config?.expectedCountry ?? "unknown",
                               "registered": service.registered, "freshReceipt": config.map { files.loadReceipt()?.isFresh(for: $0) == true } ?? false]
    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) { print(text) }
    exit(0)
}

let app = NSApplication.shared
// `ClaudeSwitcher --snapshot out.png [--demo]` renders the panel to a PNG and exits.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot") {
    guard i + 1 < CommandLine.arguments.count, !CommandLine.arguments[i + 1].hasPrefix("--") else {
        print("Usage: ClaudeSwitcher --snapshot output.png --demo"); exit(2)
    }
    let out = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    MainActor.assumeIsolated {
        guard demoMode else { print("Snapshots require --demo; real accounts are not used for QA."); exit(2) }
        let store = Store(demo: true)
        Task { @MainActor in
            if CommandLine.arguments.contains("--demo-waiting"), let identity = store.active?.snapshot?.identity {
                await store.cliConnection.reSignInIsolated(for: .init(profile: store.current, identity: identity))
            }
            if CommandLine.arguments.contains("--demo-verified-exit") {
                await store.protection.checkNow()
                if CommandLine.arguments.contains("--demo-settled") {
                    try? await Task.sleep(nanoseconds: 3_200_000_000)
                }
            }
            let view: AnyView
            if CommandLine.arguments.contains("--demo-sharing") {
                view = AnyView(CLISharingSheet(store: store).environment(\.appLanguage, store.appLanguage))
            } else if CommandLine.arguments.contains("--copy") {
                view = AnyView(CopyThreadsView(store: store).frame(width: 680, height: 580))
            } else {
                let width: CGFloat = CommandLine.arguments.contains("--demo-compact") ? 420 : 500
                view = AnyView(Panel(store: store, width: width).environment(\.appLanguage, store.appLanguage))
            }
            // ImageRenderer replaces native AppKit menus, pickers and scroll views with placeholders.
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .active))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = host.appearance
            window.alphaValue = 0
            window.contentView = host
            window.orderFront(nil)
            try? await Task.sleep(nanoseconds: 180_000_000)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
            host.cacheDisplay(in: host.bounds, to: image)
            window.orderOut(nil)
            guard let data = image.representation(using: .png, properties: [:]) else { exit(1) }
            do { try data.write(to: out); exit(0) }
            catch { print("演示图片写入失败：" + error.localizedDescription); exit(1) }
        }
    }
    app.run()
}
// `ClaudeSwitcher --register-login` adds the app to Login Items and exits (used by `build.sh install`).
if CommandLine.arguments.contains("--register-login") {
    do { try SMAppService.mainApp.register(); exit(0) } catch { print("register failed: \(error)"); exit(1) }
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(demoMode ? .regular : .accessory)
app.run()
