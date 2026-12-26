import AppKit
import SwitcherCore

@MainActor extension Store {
    /// The regular sign-in saves a folder when it finishes. A one-year login has no such step, and may
    /// even finish after the desktop moved on, so its folder is found the way a launch would find it.
    func pinnedBinding(_ identity: CLIIdentity, profile: String, repository: CLIBindingRepository) throws -> CLIBinding? {
        if let saved = try repository.load(identity) { return saved }
        guard try yearLogins.info(identity)?.isUsable() == true else { return nil }
        let found = try AccountUsageQuery.matchingBinding(for: identity, profile: profile, repository: repository)
            ?? CLIBinding(identity: identity, choice: .isolated,
                          directory: CLIBinding.directory(for: .isolated, identity: identity, home: repository.home))
        return try repository.permits(found) ? found : nil
    }

    /// Open a verified existing binding once. Do not change the desktop, save a selection or sign in.
    func openPinnedTerminal(_ profile: String) async {
        guard !isDemo, !terminalChangeLocked,
              protection.desktopScope == .subscription,
              let identity = profiles.first(where: { $0.name == profile })?.snapshot?.identity,
              identity.isComplete else { return }
        cliRecoveryChecking = true
        defer { cliRecoveryChecking = false }
        do {
            let repo = routeBindings
            let stored = try repo.load(identity)
            guard let candidate = try pinnedBinding(identity, profile: profile, repository: repo) else {
                throw SafetyError("请先切到此账号，完成终端登录。")
            }
            let home = repo.home
            let gateConfig = try protection.files.loadConfig()
            let proxy = try await checkedCLIProxy()
            try candidate.validate(home: home)
            let sharing = CLIRoute.SharePreferencesRepository(file: cliSharingFile).load()
            if candidate.choice == .isolated {
                try CLIRoute.prepareIsolatedDirectory(candidate.directory, home: home, sharing: sharing)
            }
            let router = try yearLoginRouter(candidate)
            let status = router == nil
                ? try await CLIStatusReader.read(home: home, configurationDirectory: candidate.directory, proxy: proxy) : nil
            let latestProxy = try await CLITerminalLaunch.systemProxy()
            let document = AccountUsageQuery.document(for: candidate, home: home)
            let observed = CLIRoute.ObservedMetadata.read(from: document)
            var saved: CLIIdentity?
            if case .identity(let found) = observed { saved = found }
            // Only the regular sign-in writes the account into this folder.
            guard saved?.samePrincipal(as: identity) ?? (router != nil && observed == .missing),
                  status.map({ CLIBindingPolicy.assess($0, binding: candidate, metadata: saved) == .matched }) ?? true,
                  try repo.load(identity) == stored, try pinnedBinding(identity, profile: profile, repository: repo) == candidate, latestProxy == proxy,
                  try protection.files.loadConfig() == gateConfig, !updating, busy == nil,
                  !cliRouteSuspendedForSwitch, protection.desktopScope == .subscription,
                  profiles.first(where: { $0.name == profile })?.snapshot?.identity.samePrincipal(as: identity) == true,
                  cliConfiguration().allowsSubscriptionMutation else {
                throw SafetyError("请先切到此账号，核对终端登录。")
            }
            if let account = identity.accountID { updateTerminalSignIn { $0.didVerifyTerminal(account: account) } }
            try await CLITerminalLaunch.open(binding: candidate, home: home, proxy: proxy, intent: .open,
                                             authorizationInstructions: "", sharing: sharing, router: router)
        } catch { banner = error.localizedDescription }
    }

    /// The header opens the checked account or starts its official login.
    func openTerminalFromHeader(allowSignIn: Bool = false) async {
        guard protection.desktopScope == .subscription, !terminalSelectionBusy else { return }
        banner = nil
        if cliConnection.phase == .waitingForLogin {
            await cliConnection.confirmLogin()
            if cliConnection.phase == .waitingForLogin {
                cliConnection.returnToAuthorizationTerminal()
            }
            return
        }
        guard await prepareTerminalIdentity() else { return }
        if cliRoutingEnabled {
            guard !cliRecoveryChecking, !cliStatusRefreshing, !cliConnection.isBusy else { return }
            guard let expected = active?.snapshot?.identity, desktopMatchesCLI(expected) else {
                banner = "请先确认桌面账号，再打开终端。"
                return
            }
            cliRecoveryChecking = true
            defer { cliRecoveryChecking = false }
            let checkingOnly = cliStatus == .unverified || cliStatus == .otherAuthentication ||
                cliStatus == .unsupportedStorage
            await refreshCLI()
            if checkingOnly {
                if let reason = cliRouteError { banner = reason }
                else if verifiedRoute == nil && cliStatus != .needsLogin { banner = cliStatusDetail }
                return
            }
            guard desktopMatchesCLI(expected) else { return }
            guard let route = updateCLIRoute() else {
                let leftover = cliStatus == .needsLogin && conflictingBinding() != nil
                if allowSignIn, leftover || (cliConnection.localRecord == .differentAccount
                                             && cliConnection.currentBinding?.choice == .isolated) {
                    await cliConnection.reSignInIsolated(for: .init(profile: current, identity: expected), replacing: false)
                } else { banner = cliRouteError }
                return
            }
            guard cliStatus == .needsLogin || verifiedRoute?.directory.path == route.directory.path else {
                banner = cliStatusDetail ?? "登录状态暂未确认，请稍后重试。"
                return
            }
            guard allowSignIn || cliStatus != .needsLogin else { return }
            await cliConnection.choose(route.choice, allowSignIn: allowSignIn)
            if !allowSignIn && cliConnection.phase == .unconfirmed { await refreshCLI() }
            return
        }
        let usesDefault = (active?.snapshot?.identity).map { cliObservedIdentity?.samePrincipal(as: $0) == true } ?? false
        let showChoices = (cliConnection.currentBinding == nil && !usesDefault)
            || (cliStatus == .needsLogin && cliRecoverableForCurrent)
        await cliConnection.open(showLoginChoices: showChoices)
    }

    @discardableResult
    func copyScopedCLICommand() -> Bool {
        guard busy == nil, !refreshing, !statusRefreshInProgress,
              protection.desktopScope == .subscription else { return false }
        if isDemo { return true }
        do {
            let profile = try confirmedCurrentProfile()
            guard profile == current else { return false }
            let home = FileManager.default.homeDirectoryForCurrentUser
            guard let binding = verifiedRoute, desktopMatchesCLI(binding.identity),
                  currentCLIRoute()?.directory.path == binding.directory.path,
                  active?.snapshot?.identity.samePrincipal(as: binding.identity) == true else {
                throw SafetyError("请先在切换器中打开终端，确认账号目录后再复制命令。")
            }
            let proxy = try CLITerminalLaunch.readSystemProxy()
            if binding.choice == .isolated {
                let sharing = CLIRoute.SharePreferencesRepository(file: cliSharingFile).load()
                try CLIRoute.prepareIsolatedDirectory(binding.directory, home: home, sharing: sharing)
            }
            let command = try CLITerminalLaunch.command(binding: binding,
                executable: CLITerminalLaunch.executable(home: home), home: home, proxy: proxy,
                selection: CLILaunchRoute.inheritanceEnvironment(binding: binding, home: home),
                router: yearLoginRouter(binding))
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(command, forType: .string)
        } catch { banner = error.localizedDescription; return false }
    }
}
