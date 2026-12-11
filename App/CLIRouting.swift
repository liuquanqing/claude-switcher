import Foundation
import Darwin
import OSLog
import SwitcherCore

private enum CLIRouteLog {
    static let logger = Logger(subsystem: "dev.claudeswitcher", category: "cli-route")
}

/// Directory routing: when the desktop account changes, Switcher writes a one-line file naming
/// the current account's CLI directory. The PATH routing shim (`~/.local/share/claude-switcher-route/bin/claude`)
/// reads it per invocation and sets `CLAUDE_CONFIG_DIR` only for that `claude` process.
@MainActor extension Store {
    var cliRoutingEnabled: Bool { !isDemo }
    var cliRouteFile: URL { protection.files.directory.appendingPathComponent("current-cli-dir") }
    var cliSharingFile: URL { protection.files.directory.appendingPathComponent("cli-sharing.json") }

    private static let legacySymlinksNoticeKey = "CLILegacySharedSymlinksNoticeShownV1"

    func presentLegacySymlinksNoticeIfNeeded() {
        guard !isDemo, panelIsVisible(),
              !UserDefaults.standard.bool(forKey: Self.legacySymlinksNoticeKey),
              banner == nil else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard CLIRoute.hasPreexistingSharedSymlinks(home: home) else { return }
        UserDefaults.standard.set(true, forKey: Self.legacySymlinksNoticeKey)
        banner = "检测到隔离目录保留了升级前的 ~/.claude 共享软链，已原样保留；如需统一管理请前往「设置 → 同人多账号共享设置…」。"
    }

    func reloadCLIRoutingPreferences() {
        guard !isDemo else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        do {
            if try CLIRouteShim.migrateLegacyV1IfNeeded(home: home) {
                CLIRouteLog.logger.notice("Migrated legacy v1 .zshenv CLAUDE_CONFIG_DIR block to v2 PATH routing shim")
                if banner == nil {
                    banner = "检测到旧版 ~/.zshenv 全局 CLAUDE_CONFIG_DIR，已自动迁移为按次路由脚本；请重启 Claude Desktop 使变更生效。"
                }
            } else {
                do {
                    if try CLIRouteShim.refreshShimIfInstalled(home: home) {
                        CLIRouteLog.logger.notice("Refreshed installed v2 CLI routing shim to current version")
                    }
                } catch {
                    CLIRouteLog.logger.error("Skipped refreshing CLI routing shim: \(error.localizedDescription, privacy: .private)")
                }
            }
        } catch {
            CLIRouteLog.logger.error("Failed to migrate legacy v1 .zshenv routing block: \(error.localizedDescription, privacy: .private)")
            if banner == nil {
                banner = "检测到旧版 ~/.zshenv 全局 CLAUDE_CONFIG_DIR（会影响 Claude Desktop），自动迁移失败：\(error.localizedDescription)"
            }
        }
        cliShimInstalled = CLIRouteShim.isInstalled(home: home)
        cliSharePreferences = CLIRoute.SharePreferencesRepository(file: cliSharingFile).load()
        presentLegacySymlinksNoticeIfNeeded()
    }

    func toggleCLIRouteShim() {
        if isDemo { cliShimInstalled.toggle(); return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        do {
            if CLIRouteShim.isInstalled(home: home) {
                try CLIRouteShim.uninstall(home: home, supportDirectory: protection.files.directory)
                cliShimInstalled = false
                banner = "已卸载终端自动切换路由（新终端将恢复原生 claude）。"
            } else {
                try CLIRouteShim.install(home: home)
                cliShimInstalled = CLIRouteShim.isInstalled(home: home)
                guard cliShimInstalled else {
                    banner = "终端自动切换路由安装校验未通过，请重试。"
                    return
                }
                let route = updateCLIRoute()
                if route == nil, let routeError = cliRouteError {
                    banner = "已安装终端自动切换路由，但当前路由暂未就绪：\(routeError)"
                } else {
                    banner = "已安装终端自动切换路由（新终端启动 claude 将自动跟随当前账号）。"
                }
            }
        } catch {
            cliShimInstalled = CLIRouteShim.isInstalled(home: home)
            banner = error.localizedDescription
        }
    }

    /// Saves sharing preferences BEFORE reconciling ALL isolated directories when disabling/narrowing
    /// so a partial revocation failure on one account can never be undone by a background refresh
    /// reading stale enabled preferences.
    @discardableResult
    func saveCLISharePreferences(_ preferences: CLIRoute.SharePreferences) -> String? {
        if isDemo { cliSharePreferences = preferences; return nil }
        guard busy == nil, !cliRouteSuspendedForSwitch else {
            return "账号正在切换，请完成后再修改共享设置。"
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        if preferences.enabled, preferences.entries.contains(.settings) {
            let settingsURL = home.appendingPathComponent(".claude/settings.json")
            if let reason = AuthenticationConfiguration.settingsShareBlockReason(at: settingsURL) {
                return reason
            }
        }
        do {
            try CLIRoute.SharePreferencesRepository(file: cliSharingFile).save(preferences)
            cliSharePreferences = preferences
            defer { _ = updateCLIRoute() }
            try CLIRoute.syncAllIsolatedDirectories(home: home, sharing: preferences)
            return cliRouteError
        } catch {
            return error.localizedDescription
        }
    }

    func currentCLIRouteDetailed() -> Result<CLIRoute.DetailedResolution, CLIRoute.ResolutionFailure>? {
        guard protection.desktopScope == .subscription,
              let identity = active?.snapshot?.identity, identity.isComplete else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let keyed = try? CLIBinding.directory(for: .isolated, identity: identity, home: home) else { return nil }
        let repository = CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"), home: home)
        let binding: CLIBinding?
        do {
            binding = try repository.load(identity)
        } catch {
            return nil
        }
        let legacy = ProfileTransaction.validName(current)
            ? home.appendingPathComponent(".claude-switcher-cli", isDirectory: true).appendingPathComponent(current, isDirectory: true) : nil
        let fm = FileManager.default
        let keyedExists = fm.fileExists(atPath: keyed.path)
        let legacyExists = legacy.map { fm.fileExists(atPath: $0.path) } ?? false
        let isolatedDirectory: URL?
        if let binding, binding.choice == .isolated {
            isolatedDirectory = binding.directory
        } else {
            isolatedDirectory = keyedExists ? keyed : (legacyExists ? legacy : nil)
        }
        let isolatedMeta = isolatedDirectory.map { CLIRoute.ObservedMetadata.read(from: $0.appendingPathComponent(".claude.json")) } ?? .missing
        let defaultMeta = CLIRoute.ObservedMetadata.read(from: claudeJSON)
        return CLIRoute.resolveDetailed(identity: identity, binding: binding, home: home,
                                        keyedIsolated: keyed, keyedExists: keyedExists,
                                        legacyIsolated: legacy, legacyExists: legacyExists,
                                        isolatedMetadata: isolatedMeta, defaultMetadata: defaultMeta)
    }

    func currentCLIRoute() -> CLIRoute.Resolution? {
        try? currentCLIRouteDetailed()?.get().resolution
    }

    private func recordCLIRouteStatus(_ status: CLIRoute.RouteStatus) {
        do {
            try CLIRoute.writeStatus(status, in: protection.files.directory)
        } catch {
            CLIRouteLog.logger.error("Failed to persist CLI route diagnostic status: \(error.localizedDescription, privacy: .private)")
        }
        let signature = "\(status.state.rawValue)|\(status.directory ?? "")|\(status.reason ?? "")"
        guard lastCLIRouteLogSignature != signature else { return }
        lastCLIRouteLogSignature = signature
        switch status.state {
        case .active:
            CLIRouteLog.logger.notice("CLI route active (pid=\(status.writerPID)): dir=\(status.directory ?? "default", privacy: .private)")
        case .suspended:
            CLIRouteLog.logger.notice("CLI route suspended (pid=\(status.writerPID)): reason=\(status.reason ?? "", privacy: .private)")
        case .invalid:
            CLIRouteLog.logger.notice("CLI route paused INVALID (pid=\(status.writerPID)): reason=\(status.reason ?? "", privacy: .private)")
        }
    }

    private func writeRouteContents(_ contents: String) throws {
        let existing = try? String(contentsOf: cliRouteFile, encoding: .utf8)
        guard existing != contents else { return }
        try FileManager.default.createDirectory(at: cliRouteFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try CLIPrivateFile.write(Data(contents.utf8), to: cliRouteFile)
    }

    /// Writes `INVALID` to `current-cli-dir`; if writing fails, unlinks any stale route file ONLY
    /// when `cli-bindings.json` exists (so the shim still fails closed with `rc=78` instead of
    /// seeing both files absent and falling back to default CLI). Returns `true` only when the
    /// stale route is confirmed neutralized.
    /// Writes `INVALID` to `current-cli-dir` BEFORE recording diagnostic status; if writing fails,
    /// ensures a fail-closed marker (`cli-bindings.json` or `current-cli-route-status.json`) is on
    /// disk BEFORE unlinking any stale `current-cli-dir` so the shim still exits `rc=78` instead of
    /// falling back to `~/.claude`. Returns `true` only when the stale route is confirmed neutralized.
    @discardableResult
    private func publishInvalidRoute(_ reason: String,
                                     state: CLIRoute.RouteStatus.State = .invalid,
                                     directory: String? = nil,
                                     expected: CLIIdentity? = nil,
                                     observed: CLIIdentity? = nil) -> Bool {
        cliRouteError = reason
        let status = CLIRoute.RouteStatus(state: state, reason: reason, directory: directory,
                                          expected: expected, observed: observed)
        let neutralized: Bool
        var statusWritten = false
        do {
            try writeRouteContents(CLIRoute.invalidRouteSentinel)
            neutralized = true
        } catch {
            let bindingsURL = protection.files.directory.appendingPathComponent("cli-bindings.json")
            var bindingsInfo = stat()
            var hasFailClosedMarker = (Darwin.lstat(bindingsURL.path, &bindingsInfo) == 0)
            if !hasFailClosedMarker {
                // Establish the diagnostic status file as a fail-closed marker before unlinking stale route.
                if (try? CLIRoute.writeStatus(status, in: protection.files.directory)) != nil {
                    hasFailClosedMarker = true
                    statusWritten = true
                }
            }
            if hasFailClosedMarker {
                var info = stat()
                if Darwin.lstat(cliRouteFile.path, &info) != 0 {
                    neutralized = (errno == ENOENT)
                } else {
                    let kind = info.st_mode & S_IFMT
                    neutralized = (kind == S_IFREG || kind == S_IFLNK)
                        && (Darwin.unlink(cliRouteFile.path) == 0 || errno == ENOENT)
                }
            } else {
                neutralized = false
            }
        }
        if neutralized {
            if !statusWritten {
                recordCLIRouteStatus(status)
            } else {
                let signature = "\(status.state.rawValue)|\(status.directory ?? "")|\(status.reason ?? "")"
                if lastCLIRouteLogSignature != signature {
                    lastCLIRouteLogSignature = signature
                    CLIRouteLog.logger.notice("CLI route paused via fallback marker (pid=\(status.writerPID))")
                }
            }
        } else {
            cliRouteError = "无法写入或清除 CLI 路由文件，请检查目录权限：\(reason)"
            CLIRouteLog.logger.error("Failed to neutralize stale CLI route file while pausing route")
        }
        return neutralized
    }

    /// Pauses CLI routing at the start of a desktop switch so no new `claude` process launches
    /// against the outgoing account while profiles are moving. Returns `false` if the stale route
    /// could not be neutralized (caller must abort the switch).
    func suspendCLIRouteForSwitch() -> Bool {
        guard cliRoutingEnabled else { return true }
        cliRouteSuspendedForSwitch = true
        return publishInvalidRoute("桌面账号正在切换，CLI 路由暂时挂起。", state: .suspended)
    }

    func resumeCLIRouteAfterSwitch() {
        cliRouteSuspendedForSwitch = false
    }

    private func publishDefaultFallbackRoute(_ defaultContents: String) {
        do {
            try writeRouteContents(defaultContents)
            cliRouteError = nil
            recordCLIRouteStatus(CLIRoute.RouteStatus(state: .active, directory: defaultContents))
        } catch {
            publishInvalidRoute(error.localizedDescription, directory: defaultContents)
        }
    }

    /// Validates, prepares, and atomically publishes the current account's CLI route.
    /// Fail-closed: if validation, directory preparation, or route writing fails in subscription
    /// mode, writes `INVALID` (or unlinks stale route) instead of publishing a half-prepared
    /// directory or falling back to `~/.claude` (which may belong to another account).
    @discardableResult
    func updateCLIRoute() -> CLIRoute.Resolution? {
        guard cliRoutingEnabled else { return nil }
        guard !cliRouteSuspendedForSwitch else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultContents = home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL.path
        let bindingsURL = protection.files.directory.appendingPathComponent("cli-bindings.json")
        let hasBindings = FileManager.default.fileExists(atPath: bindingsURL.path)
        let hasExistingRoute = FileManager.default.fileExists(atPath: cliRouteFile.path)

        guard protection.desktopScope == .subscription else {
            if protection.desktopScope == .api {
                publishDefaultFallbackRoute(defaultContents)
            } else if hasBindings || hasExistingRoute {
                publishInvalidRoute("桌面模式尚未确认（\(protection.desktopScope.rawValue)），已暂停 CLI 路由。")
            } else {
                cliRouteError = nil
            }
            return nil
        }

        let detailed = currentCLIRouteDetailed()
        guard let identity = active?.snapshot?.identity, identity.isComplete, let detailed else {
            if hasBindings || hasExistingRoute {
                publishInvalidRoute("当前桌面账号身份未确认或绑定记录不可读，已暂停 CLI 路由。",
                                    expected: active?.snapshot?.identity)
            } else {
                publishDefaultFallbackRoute(defaultContents)
            }
            return nil
        }

        let resolved: CLIRoute.Resolution
        let observedIdentity: CLIIdentity?
        switch detailed {
        case .success(let value):
            resolved = value.resolution
            observedIdentity = value.observedIdentity
        case .failure(let conflict):
            // Explicit directory conflict or unreadable metadata ALWAYS fails closed (never falls
            // back to ~/.claude even on first run before cli-bindings.json exists).
            publishInvalidRoute(conflict.localizedDescription,
                                directory: conflict.directory.standardizedFileURL.path,
                                expected: conflict.expectedIdentity ?? identity,
                                observed: conflict.observedIdentity)
            return nil
        }

        let candidate = CLIBinding(identity: identity, choice: resolved.choice, directory: resolved.directory)
        let sharing = CLIRoute.SharePreferencesRepository(file: cliSharingFile).load()
        presentLegacySymlinksNoticeIfNeeded()
        do {
            try candidate.validate(home: home)
            if resolved.choice == .isolated {
                try CLIRoute.prepareIsolatedDirectory(resolved.directory, home: home, sharing: sharing)
                try candidate.validate(home: home)
            }
            try writeRouteContents(resolved.fileContents)
            cliRouteError = nil
            recordCLIRouteStatus(CLIRoute.RouteStatus(state: .active, directory: resolved.fileContents,
                                                      expected: identity, observed: observedIdentity))
            return resolved
        } catch {
            publishInvalidRoute(error.localizedDescription,
                                directory: resolved.fileContents,
                                expected: identity,
                                observed: observedIdentity)
            return nil
        }
    }
}
