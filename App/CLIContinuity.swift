import Foundation
import SwitcherCore

/// A read can outlive a switch. Only the caller holding the original generation may commit it.
@MainActor enum CLIContinuity {
    static func inspect(primary: CLIBinding, repository: CLIBindingRepository,
                        mayRecover: Bool, read: (CLIBinding) async throws -> CLIStatusPresentation)
    async throws -> CLIStatusPresentation {
        guard try repository.permits(primary) else { throw SafetyError("终端目录归属冲突。") }
        var observed = try await read(primary)
        if observed.status == .reported, observed.identity?.samePrincipal(as: primary.identity) == true {
            observed.checkedBinding = primary
            return observed
        }
        guard observed.status == .needsLogin, mayRecover else { return observed }

        // A second candidate must have independent ownership evidence. Never enumerate other logins.
        let alternative: CLIBindingChoice = primary.choice == .isolated ? .defaultLogin : .isolated
        let url = try CLIBinding.directory(for: alternative, identity: primary.identity, home: repository.home)
        let binding = CLIBinding(identity: primary.identity, choice: alternative, directory: url)
        let document = AccountUsageQuery.document(for: binding, home: repository.home)
        if try repository.permits(binding),
           case .identity(let saved) = CLIRoute.ObservedMetadata.read(from: document),
           saved.samePrincipal(as: primary.identity) {
            var other = try await read(binding)
            if other.status == .reported, other.identity?.samePrincipal(as: primary.identity) == true {
                other.checkedBinding = binding
                return other
            }
            guard other.status == .needsLogin || other.status == .different else {
                return CLIStatusPresentation(detail: "登录状态暂未确认，请稍后重试。")
            }
        }
        return observed
    }
}

@MainActor extension Store {
    var routeBindings: CLIBindingRepository {
        CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"),
                             home: FileManager.default.homeDirectoryForCurrentUser)
    }

    func observeRoutedLogin(_ route: CLIRoute.Resolution?) async -> CLIStatusPresentation {
        let config = cliConfiguration()
        guard config.allowsSubscriptionMutation else {
            var report = CLIStatusPresentation()
            report.detail = config.explanation
            report.status = config.malformed ? .unverified : (config.unsupportedStorage ? .unsupportedStorage : .otherAuthentication)
            return report
        }
        guard let route, let identity = active?.snapshot?.identity, desktopMatchesCLI(identity) else {
            // Leftover account text blocks the route either way. Ask the official CLI whether
            // anyone is signed in there, so a signed-out terminal is not reported as another account.
            if let blocked = conflictingBinding(), (try? routeBindings.permits(blocked)) == true,
               var read = try? await readReportedCLIStatus(configuration: config, directory: blocked.directory,
                                                           timeoutSeconds: 5, graceSeconds: 1).presentation,
               read.status == .needsLogin {
                read.signedOutDirectory = blocked.directory
                return read
            }
            return CLIStatusPresentation(detail: cliRouteError)
        }
        let primary = CLIBinding(identity: identity, choice: route.choice, directory: route.directory)
        do {
            if try routeBindings.permits(primary), var signedIn = try yearLoginStatus(primary) {
                signedIn.originalRoute = route
                return signedIn
            }
        } catch {
            // Only an account with a one-year login gets here. It says what to do, such as unlocking the keychain.
            var blocked = CLIStatusPresentation(detail: error.localizedDescription)
            blocked.usesYearLogin = true
            return blocked
        }
        do {
            var result = try await CLIContinuity.inspect(primary: primary, repository: routeBindings,
                    mayRecover: !cliConnection.isBusy && cliConnection.phase != .waitingForLogin) { binding in
                try await self.readReportedCLIStatus(configuration: config, directory: binding.directory,
                                                     timeoutSeconds: 5, graceSeconds: 1).presentation
            }
            result.originalRoute = route
            if result.status == .needsLogin { result.signedOutDirectory = primary.directory }
            return result
        } catch {
            // An unknown status suspends new launches, but preserves the binding and its login.
            // The user's retry is check-only; it never opens a terminal or starts a login.
            return CLIStatusPresentation(detail: "登录状态暂未确认，请稍后重试。")
        }
    }

    /// The current account's own directory when its saved account text names somebody else.
    /// The shared default directory is left out: it may really belong to another account.
    func conflictingBinding() -> CLIBinding? {
        guard let identity = active?.snapshot?.identity, desktopMatchesCLI(identity),
              case .failure(.identityConflict(let directory, _, _))? = currentCLIRouteDetailed(),
              directory.standardizedFileURL.path != routeBindings.home.appendingPathComponent(".claude").standardizedFileURL.path
        else { return nil }
        return CLIBinding(identity: identity, choice: .isolated, directory: directory)
    }

    func commitCLIObservation(_ result: inout CLIStatusPresentation) {
        verifiedRoute = nil
        defer {
            if updateCLIRoute() == nil, result.checkedBinding != nil {
                result = CLIStatusPresentation(detail: cliRouteError)
            }
        }
        guard let original = result.originalRoute else { return }
        guard currentCLIRoute() == original, let identity = active?.snapshot?.identity,
              desktopMatchesCLI(identity), cliConfiguration().allowsSubscriptionMutation else {
            result = CLIStatusPresentation(detail: "桌面或终端登录已变化，请重新检查。")
            return
        }
        guard let checked = result.checkedBinding else { return }
        guard checked.identity.samePrincipal(as: identity), result.identity?.samePrincipal(as: identity) == true,
              result.status == .reported else {
            result = CLIStatusPresentation(detail: "终端账号尚未确认。")
            return
        }
        do {
            if checked.directory.path != original.directory.path {
                guard !cliConnection.isBusy, cliConnection.phase != .waitingForLogin,
                      case .identity(let saved) = CLIRoute.ObservedMetadata.read(
                        from: AccountUsageQuery.document(for: checked, home: routeBindings.home)),
                      saved.samePrincipal(as: identity) else { throw SafetyError("候选终端登录已变化。") }
                try routeBindings.save(checked)
                cliConnection.adoptVerifiedBinding(checked)
            }
            guard currentCLIRoute()?.directory.path == checked.directory.path else {
                throw SafetyError("终端目录已变化。")
            }
            try cliConnection.confirmObservedLogin(checked)
            result.profile = current
            verifiedRoute = checked
            if let account = checked.identity.accountID {
                updateTerminalSignIn { $0.didVerifyTerminal(account: account) }
            }
        } catch {
            result = CLIStatusPresentation(detail: error.localizedDescription)
        }
    }

    var cliDeadlineWarning: Bool {
        guard let date = cliExpectedEnd else { return false }
        return date.timeIntervalSinceNow <= 10 * 86400
    }
}

/// One visible action, shared by the header and the status row. Demo rendering
/// can exercise real routing presentation without activating the real service.
enum CLIFollowPrompt: Equatable { case login, mismatch, recheck, expiry, upgrade }

@MainActor extension Store {
    /// Keep click handlers and enabled states in sync, including reentrant async callbacks.
    var terminalSelectionBusy: Bool {
        updating || busy != nil || refreshing || statusRefreshInProgress || currentCLIRecoveryRunning ||
        cliRouteSuspendedForSwitch || cliRecoveryChecking || cliStatusRefreshing || cliConnection.isBusy
    }

    var terminalChangeLocked: Bool {
        terminalSelectionBusy || cliConnection.phase == .waitingForLogin
    }

    /// A page this app opened by itself must never hold the account list hostage.
    var accountSwitchLocked: Bool {
        terminalSelectionBusy || (cliConnection.phase == .waitingForLogin && !cliConnection.signInIsAutomatic)
    }

    var followsInPanel: Bool { cliRoutingEnabled || (isDemo && cliShimInstalled) }

    var followPrompt: CLIFollowPrompt? {
        guard followsInPanel, protection.desktopScope == .subscription else { return nil }
        if cliStatus == .otherAuthentication || cliStatus == .unsupportedStorage { return nil }
        if cliConnection.phase == .mismatched || cliStatus == .different ||
           cliConnection.localRecord == .differentAccount { return .mismatch }
        if cliStatus == .needsLogin && cliStatusCheckedAt != nil { return .login }
        if cliRouteError != nil || (cliStatus == .unverified && cliStatusCheckedAt != nil) { return .recheck }
        if cliStatus == .needsLogin { return .login }
        if cliDeadlineWarning { return .expiry }
        if cliShimNeedsUpgrade { return .upgrade }
        return nil
    }

    /// Why a one-year login cannot be used right now. Checking again would not explain it.
    var yearLoginProblem: String? { cliUsesYearLogin && cliStatus == .unverified ? cliStatusDetail : nil }

    /// Opening Terminal stays the main action while the login still works.
    var offersYearLoginRenewal: Bool { cliUsesYearLogin && followPrompt == .expiry }

    func handleFollowPrompt(_ prompt: CLIFollowPrompt) async {
        guard !isDemo, !terminalChangeLocked, prompt == followPrompt else { return }
        banner = nil
        switch prompt {
        case .recheck:
            await refreshCLI()
            if let reason = cliRouteError ?? yearLoginProblem { banner = reason }
        case .mismatch:
            guard let identity = active?.snapshot?.identity, desktopMatchesCLI(identity) else {
                banner = "请先确认桌面账号，再打开终端。"
                return
            }
            await cliConnection.reSignInIsolated(for: .init(profile: current, identity: identity))
        case .upgrade: upgradeCLIRouteShim()
        case .login: await openTerminalFromHeader(allowSignIn: true)
        case .expiry: await openTerminalFromHeader()
        }
    }
}
