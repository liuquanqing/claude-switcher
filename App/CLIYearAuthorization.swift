import AppKit
import SwiftUI
import SwitcherCore

/// The account is fixed when the authorization starts. The desktop may move on meanwhile.
struct YearAuthorization {
    let identity: CLIIdentity
    let name: String
    let task: Task<Void, Never>
}

struct YearLoginNotice: Equatable {
    var identity: CLIIdentity?
    var name: String?
    let text: String
}

@MainActor extension Store {
    static let yearLoginManagementPage = URL(string: "https://claude.ai/settings/claude-code")!

    /// Starts the official one-year authorization for the current desktop account. Nothing is saved
    /// unless the official CLI hands back a complete token for a page locked to this organization.
    func authorizeYearLogin() {
        guard !isDemo, yearAuthorization == nil else { return }
        yearLoginNotice = nil
        guard followsInPanel, !terminalChangeLocked, protection.desktopScope == .subscription,
              let identity = active?.snapshot?.identity, desktopMatchesCLI(identity) else {
            yearLoginNotice = .init(text: "当前账号或状态还没有确认，请稍后重试。")
            return
        }
        let profile = current
        beginYearAuthorization(identity) { [self] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let proxy = try await checkedCLIProxy()
            try Task.checkCancellation()
            guard desktopMatchesCLI(identity), cliConfiguration().allowsSubscriptionMutation else {
                throw SafetyError("当前账号或状态还没有确认，请稍后重试。")
            }
            // The page is locked to this organization, so it must be the one the desktop uses right now.
            try await confirmDesktopOrganization(identity) { [self] in _ = try await refreshCurrentDesktopUsage() }
            try CLILaunchRoute.confirmDesktop(identity, profile: profile, home: home)
            let environment = proxy.cliEnvironment(CLITerminalLaunch.environment(
                home: home, directory: home.appendingPathComponent(".claude"), inherited: ProcessInfo.processInfo.environment))
            return try await CLIYearSignIn.run(executable: CLITerminalLaunch.executable(home: home),
                environment: environment, identity: identity, track: BoundedCLICommand.track) { page in
                await MainActor.run { NSWorkspace.shared.open(page) }
            }
        }
    }

    static let organizationChanged = SafetyError("桌面现在用的是这个账号的另一个组织。请在桌面切回原来的组织，再刷新额度。")

    /// The organization the server last named for this account's desktop login, one small file per account
    /// so a damaged one concerns nobody else. It is on disk because an answer stands until the server gives
    /// another: a restart, a switch away and back, or the desktop renewing its own login proves nothing.
    func desktopOrganizationFile(_ identity: CLIIdentity) -> URL? {
        guard cliRoutingEnabled || usesFixtureFiles, let account = identity.accountID?.lowercased() else { return nil }
        return protection.files.directory.appendingPathComponent("desktop-organizations", isDirectory: true)
            .appendingPathComponent(desktopTokenDigest(account))
    }

    func desktopNamesAnotherOrganization(than identity: CLIIdentity) -> Bool {
        guard let file = desktopOrganizationFile(identity) else { return false }
        // An answer that could not be written down still counts. Otherwise the file does, because another
        // copy of Switcher may have heard something newer.
        if let unsaved = unsavedOrganizations[file], unsaved != identity.organizationID?.lowercased() { return true }
        do {
            guard let data = try CLIPrivateFile.readDocument(file) else { return false }
            return String(data: data, encoding: .utf8) != identity.organizationID?.lowercased()
        } catch { return true } // Unreadable: wait for the server's next answer.
    }

    func recordDesktopOrganization(_ identity: CLIIdentity) throws {
        guard identity.isComplete, let organization = identity.organizationID?.lowercased(),
              let file = desktopOrganizationFile(identity) else { return }
        unsavedOrganizations[file] = organization
        let known = try CLIPrivateFile.readDocument(file), next = Data(organization.utf8)
        guard known != next else { unsavedOrganizations[file] = nil; return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try CLIPrivateFile.writeDocument(next, to: file, ifUnchangedSince: known)
        unsavedOrganizations[file] = nil
    }

    /// An expired one-year login is out of use, like none at all. An unreadable keychain counts as one.
    func mayUseYearLogin(_ identity: CLIIdentity) -> Bool {
        do { return try yearLogins.info(identity)?.isUsable() == true } catch { return true }
    }

    /// A saved identity may name an organization the desktop has since left under the same account, and
    /// the desktop's own files need not say so. Only the server's answer for the login on disk counts.
    func confirmDesktopOrganization(_ identity: CLIIdentity, refresh: () async throws -> Void) async throws {
        func confirmed() -> Bool {
            guard let confirmedDesktop, let revision = desktopLoginRevision else { return false }
            return confirmedDesktop.revision == revision && confirmedDesktop.identity.samePrincipal(as: identity)
        }
        // The identity is settled before the quota is read, so a refused quota does not matter here.
        if !confirmed() { try? await refresh() }
        try Task.checkCancellation()
        if desktopNamesAnotherOrganization(than: identity) { throw Self.organizationChanged }
        guard confirmed() else { throw SafetyError("还没有确认桌面现在用的是哪个组织，请刷新额度后重试。") }
    }

    /// Everything after `obtain` belongs to the account it started with, whatever the desktop shows by then.
    func beginYearAuthorization(_ identity: CLIIdentity, obtain: @escaping @MainActor () async throws -> String) {
        guard yearAuthorization == nil else { return }
        yearLoginNotice = nil
        let name = identity.email ?? current
        yearAuthorization = YearAuthorization(identity: identity, name: name, task: Task {
            // Saving and leaving the waiting state happen together, so Cancel never follows a save.
            defer { yearAuthorization = nil }
            do {
                let token = try await obtain()
                try Task.checkCancellation()
                try yearLogins.save(identity, token, .init(createdAt: Date()))
                if !isDemo {
                    // Another copy of Switcher may have changed it since this one started.
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    cliShimInstalled = CLIRouteShim.isInstalled(home: home)
                    cliShimNeedsUpgrade = CLIRouteShim.needsUpgrade(home: home)
                }
                yearLoginNotice = .init(identity: identity, name: name, text: cliShimInstalled && !cliShimNeedsUpgrade
                    ? "授权完成。新开的 claude 会自动使用。"
                    : "授权完成。从 Switcher 打开的终端会自动使用。要让直接输入的 claude 也用上，请在设置里启用或更新终端跟随。")
                Task { await refreshAfterYearLoginChange() }
            } catch is CancellationError {
            } catch {
                // A step that cannot stop midway may fail after Cancel. That is no news to the user.
                if !Task.isCancelled { yearLoginNotice = .init(identity: identity, name: name, text: error.localizedDescription) }
            }
        })
    }

    func cancelYearAuthorization() { yearAuthorization?.task.cancel() }

    /// Before quitting: let the helper stop and its folder go away, without holding the app for long.
    func stopYearAuthorization() async {
        cancelYearAuthorization()
        for _ in 0..<80 where yearAuthorization != nil { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// Only this Mac's copy. Revoking the token itself happens on the official page.
    func removeYearLogin(_ identity: CLIIdentity) async {
        guard yearAuthorization == nil, identity.isComplete else { return }
        do {
            try yearLogins.remove(identity)
            yearLoginNotice = .init(identity: identity, text: "已从这台 Mac 移除。要彻底作废，请到官网撤销。")
            invalidateCLIStatus()
            await refreshAfterYearLoginChange()
        } catch { yearLoginNotice = .init(identity: identity, text: error.localizedDescription) }
    }

    func refreshAfterYearLoginChange() async {
        // A read already in flight began before the change and would be the last word otherwise.
        for _ in 0..<40 where cliStatusRefreshing { try? await Task.sleep(nanoseconds: 250_000_000) }
        await refreshCLI()
    }

    /// The official status names no account for this login, so ownership comes from the keychain key.
    func yearLoginStatus(_ binding: CLIBinding) throws -> CLIStatusPresentation? {
        guard let info = try yearLogins.info(binding.identity), info.isUsable() else { return nil }
        // Another account's text in this folder blocks the launch. The regular check reports and repairs it.
        switch CLIRoute.ObservedMetadata.read(from: AccountUsageQuery.document(for: binding, home: routeBindings.home)) {
        case .missing: break
        case .identity(let saved) where saved.samePrincipal(as: binding.identity): break
        case .identity, .unreadable: return nil
        }
        // A launch would be refused in these cases, so they must not look signed in.
        if desktopNamesAnotherOrganization(than: binding.identity) { throw Self.organizationChanged }
        guard let settings = try? CLILaunchRoute.accountSettings(choice: binding.choice, directory: binding.directory, home: routeBindings.home),
              AuthenticationConfiguration.inspect(environment: [:], documents: settings.compactMap { $0 }).allowsSubscriptionMutation else {
            throw SafetyError("这个账号的终端设置指定了其他认证方式，或者读不了，所以不能启动。请检查终端目录里的 settings.json 和 settings.local.json。")
        }
        try yearLogins.requireUnlocked()
        var result = CLIStatusPresentation()
        result.status = .reported
        result.identity = binding.identity
        result.email = binding.identity.email
        result.expectedEnd = info.expiresAt
        result.usesYearLogin = true
        result.checkedBinding = binding
        return result
    }
}

@MainActor struct CLIYearLoginSheet: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appLanguage) private var language
    @State private var info: CLIYearLogin.Info?
    @State private var problem: String?
    @State private var removing: CLIIdentity?

    private func t(_ key: String, _ arguments: [String: String] = [:]) -> String {
        appText(key, language: language, arguments: arguments)
    }
    private var identity: CLIIdentity? { store.yearAuthorization?.identity ?? store.active?.snapshot?.identity }
    /// The name stays with its account too, even one without an email.
    private func label(_ identity: CLIIdentity?) -> String { store.yearAuthorization?.name ?? identity?.email ?? store.current }
    private var working: Bool { store.yearAuthorization != nil }

    private var state: String {
        guard let info else { return t(problem == nil ? "yearLogin.none" : "yearLogin.unreadable") }
        let format = DateFormatter()
        format.locale = Locale(identifier: language == "en" ? "en_US" : "zh_CN")
        format.dateStyle = .long
        return t(info.isUsable() ? "yearLogin.valid" : "yearLogin.expired", ["date": format.string(from: info.expiresAt)])
    }

    private func reload() {
        info = nil; problem = nil
        do {
            info = try identity.flatMap { try store.yearLogins.info($0) }
            if info?.isUsable() == true { try store.yearLogins.requireUnlocked() }
        } catch { problem = error.localizedDescription }
    }

    private func text(_ notice: YearLoginNotice) -> String {
        let message = AppLocalization.message(notice.text, language: language)
        guard let owner = notice.identity, let identity, !owner.samePrincipal(as: identity), let name = notice.name else { return message }
        return name + (language == "en" ? ": " : "：") + message
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("yearLogin.title")).font(.system(size: 15, weight: .semibold)).foregroundColor(.txt)
            VStack(alignment: .leading, spacing: 4) {
                Text(label(identity)).font(.system(size: 12.5, weight: .medium)).foregroundColor(.txt)
                Text(state).font(.system(size: 11.5)).foregroundColor(problem != nil ? .warn : info?.isUsable() == true ? .good : .sub)
                if info != nil, let problem {
                    Text(AppLocalization.message(problem, language: language)).font(.system(size: 11.5)).foregroundColor(.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.card))
            Group {
                Text(t("yearLogin.about"))
                Text(t("yearLogin.limits"))
            }
            .font(.system(size: 11.5)).foregroundColor(.sub).fixedSize(horizontal: false, vertical: true)
            if working {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(t("yearLogin.waiting", ["account": label(identity)]))
                        .font(.system(size: 11.5)).foregroundColor(.warn).fixedSize(horizontal: false, vertical: true)
                }
            } else if let notice = store.yearLoginNotice {
                Text(text(notice))
                    .font(.system(size: 11.5)).foregroundColor(.txt).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if info != nil, !working {
                    Button(t("yearLogin.remove"), role: .destructive) { removing = identity }
                    Link(t("yearLogin.manage"), destination: Store.yearLoginManagementPage).font(.system(size: 11.5))
                }
                Spacer()
                if working {
                    Button(t("common.cancel")) { store.cancelYearAuthorization() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(t("yearLogin.close")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(t(info == nil ? "yearLogin.authorize" : "yearLogin.renew")) { store.authorizeYearLogin() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(store.terminalChangeLocked || identity?.isComplete != true)
                }
            }
        }
        .padding(16)
        .frame(width: 380)
        .background(Color.bg)
        .preferredColorScheme(.dark)
        .onAppear { if !working { store.yearLoginNotice = nil }; reload() }
        .onChange(of: working) { _ in reload() }
        .onChange(of: store.yearLoginNotice) { _ in reload() }
        .onChange(of: identity) { _ in removing = nil; reload() }
        .alert(t("yearLogin.removeTitle", ["account": label(removing)]), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { target in
            Button(t("common.cancel"), role: .cancel) { }
            Button(t("yearLogin.remove"), role: .destructive) { Task { await store.removeYearLogin(target) } }
        } message: { _ in Text(t("yearLogin.removeMessage")) }
    }
}
