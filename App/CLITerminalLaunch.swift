import AppKit
import CryptoKit
import SwitcherCore

enum CLITerminalFailure: LocalizedError {
    case proxyUnavailable
    case proxyChanged
    case route(SafetyDecision)
    case statusTimedOut
    case statusUnconfirmed
    case wrongDirectory
    case otherAuthentication
    case terminalUnavailable

    var title: String {
        switch self {
        case .proxyUnavailable, .proxyChanged, .route: return "cli.routeNotVerified"
        case .statusTimedOut, .statusUnconfirmed, .wrongDirectory: return "cli.statusReadFailed"
        case .otherAuthentication: return "cli.otherAuthentication"
        case .terminalUnavailable: return "cli.terminalUnavailable"
        }
    }

    var errorDescription: String? {
        switch self {
        case .proxyUnavailable: return "未发现可用的本机 HTTP 代理，未打开终端。"
        case .proxyChanged: return "本机 HTTP 代理已变化，请重试。"
        case .route(let decision): return decision.message
        case .statusTimedOut: return "读取 Claude Code 登录状态超时。"
        case .statusUnconfirmed: return "Claude Code 未返回可确认的登录状态。"
        case .wrongDirectory: return "Claude Code 报告的目录与选择的终端不一致。"
        case .otherAuthentication: return "此目录的 Claude Code 正在使用 API 或其他认证方式。"
        case .terminalUnavailable: return "无法打开系统终端，请确认 Terminal 可用。"
        }
    }
}

enum CLITerminalLaunch {
    static let authOverrides = ["CLAUDE_SWITCHER_SELECTION", "CLAUDE_SWITCHER_MANAGED", "CLAUDE_SWITCHER_ROUTE",
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "CLAUDE_CODE_OAUTH_SCOPES", "CLAUDE_ENV_FILE", "ANTHROPIC_BASE_URL", "ANTHROPIC_PROFILE",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST"]
    static func environment(home: URL, directory: URL, inherited: [String: String]) -> [String: String] {
        var result = inherited
        for key in authOverrides { result.removeValue(forKey: key) }
        result["HOME"] = home.path
        if directory.standardizedFileURL == home.appendingPathComponent(".claude").standardizedFileURL {
            result.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        } else { result["CLAUDE_CONFIG_DIR"] = directory.path }
        return result
    }
    static func executable(home: URL) throws -> URL {
        guard let path = CLILaunchRoute.officialLocations(home: home).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw SafetyError("未找到本机 Claude CLI，请先安装官方 Claude Code。")
        }
        return path
    }
    static func command(binding: CLIBinding, executable: URL, home: URL, proxy: UsageQueryProxy,
                        selection: [String: String] = [:], router: URL? = nil) throws -> String {
        try binding.validate(home: home)
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let unset = (authOverrides + ["CLAUDE_CONFIG_DIR"] + CLILoopbackProxy.removedCLIKeys).map { "-u " + $0 }.joined(separator: " ")
        let directory = binding.choice == .isolated ? "CLAUDE_CONFIG_DIR=" + quote(binding.directory.path) + " " : ""
        let routing = proxy.cliEnvironment([:]).sorted { $0.key < $1.key }
            .map { $0.key + "=" + quote($0.value) + " " }.joined()
        let marker = selection.sorted { $0.key < $1.key }.map { quote($0.key + "=" + $0.value) + " " }.joined()
        // The one-year login never enters a script. Switcher's own launcher adds it from the keychain.
        guard router == nil || !selection.isEmpty else { throw CLITerminalFailure.statusUnconfirmed }
        let launcher = router.map { quote($0.path) + " --switcher-cli-route " } ?? ""
        return "/usr/bin/env " + unset + " " + directory + routing + marker + launcher + quote(executable.path)
    }
    /// The exact desktop login an automatic window was prepared for, inside the desktop's support folder.
    struct DesktopLoginPin {
        let support: URL
        let revision: String
        let settings: [(file: URL, digest: String)]

        /// Classifies the very bytes it pins, so nothing can change between the check and the digest.
        init(support: URL, revision: String, settingsFiles: [URL]) throws {
            self.support = support; self.revision = revision
            var documents: [Data] = []
            settings = try settingsFiles.map { file in
                do {
                    let data = try Data(contentsOf: file)
                    documents.append(data)
                    return (file, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return (file, "absent") }
            }
            // What the settings say is settled, unlike a busy status read: retrying cannot change it.
            let configuration = AuthenticationConfiguration.inspect(environment: [:], documents: documents)
            if configuration.otherAuthentication { throw CLITerminalFailure.otherAuthentication }
            guard configuration.allowsSubscriptionMutation else {
                throw SafetyError("终端设置文件无法解析，或指定了其他配置目录，未自动打开登录。")
            }
        }

        /// Everything that can choose this terminal's authentication: the shared and managed settings,
        /// and the two files in the terminal's own directory that an ordinary launch also checks.
        static func settingsFiles(for binding: CLIBinding, home: URL) -> [URL] {
            let shared = AuthenticationConfiguration.settingsFiles(home: home, cwd: home)
            let own = ["settings.json", "settings.local.json"].map { binding.directory.appendingPathComponent($0) }
            return shared + own.filter { file in !shared.contains { $0.path == file.path } }
        }
    }

    static func script(binding: CLIBinding, executable: URL, home: URL, proxy: UsageQueryProxy,
                       intent: CLITerminalIntent = .open, authorizationInstructions: String = "",
                       attempt: CLILoginDiagnostics.AttemptFiles? = nil, english: Bool = false,
                       selfDeleteLauncher: Bool = false, desktopLogin: DesktopLoginPin? = nil,
                       selection: [String: String] = [:], router: URL? = nil) throws -> String {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let launch = try command(binding: binding, executable: executable, home: home, proxy: proxy,
                                 selection: intent == .open ? selection : [:], router: intent == .open ? router : nil)
        // The official sign-in runs by itself. Account matching is checked before opening an interactive session.
        var signInParts: [String] = []
        if intent == .signIn {
            signInParts.append("--setting-sources ''")
            if let attempt {
                signInParts.append("--debug-file " + quote(attempt.rawLog.standardizedFileURL.path))
            }
            // Keep the intended identity in the local prompt. Let the user select the
            // browser account, then verify the CLI identity before accepting the binding.
            signInParts.append("auth login --claudeai")
        }
        let arguments = signInParts.isEmpty ? "" : " " + signInParts.joined(separator: " ")
        let instructions = intent == .signIn && !authorizationInstructions.isEmpty
            ? "printf '%s\\n\\n' " + quote(authorizationInstructions) + "\n" : ""
        guard intent == .signIn, attempt != nil || selfDeleteLauncher else {
            let cleanup = selfDeleteLauncher ? "/bin/rm -f -- \"$0\" || exit 78\n" : ""
            return "#!/bin/zsh\n" + cleanup + "cd " + quote(home.path) + " || exit 1\n" + instructions + "exec " + launch + arguments + "\n"
        }
        let prefix = english ? "Reason: " : "原因："
        let retryHint = english
            ? "Sign-in did not complete (exit code %s). Return to Claude Switcher to retry (route protection and target account will be re-verified)."
            : "登录未完成（退出码 %s）。请回到 Claude Switcher 重新发起登录（将重新校验保护线路与目标账号）。"
        var lines = ["#!/bin/zsh", "__cs_self=\"$0\""]
        if let attempt {
            lines.append("__cs_dir=" + quote(attempt.directory.standardizedFileURL.path))
            lines.append("__cs_log=" + quote(attempt.rawLog.standardizedFileURL.path))
            lines.append("__cs_res=" + quote(attempt.resultFile.standardizedFileURL.path))
            lines.append("__cs_cleanup() { rm -f \"$__cs_log\" \"$__cs_self\" 2>/dev/null || true; rmdir \"$__cs_dir\" 2>/dev/null || true; }")
        } else {
            lines.append("__cs_cleanup() { rm -f \"$__cs_self\" 2>/dev/null || true; }")
        }
        // Install traps before `cd` and exit explicitly on signals so a launcher never stays executable.
        lines.append("trap '__cs_cleanup' EXIT")
        lines.append("trap '__cs_cleanup; exit 130' INT")
        lines.append("trap '__cs_cleanup; exit 143' TERM")
        lines.append("trap '__cs_cleanup; exit 129' HUP")
        lines.append("cd " + quote(home.path) + " || exit 1")
        if attempt != nil {
            lines.append("if [[ ! -d \"$__cs_dir\" || -L \"$__cs_dir\" || ! -O \"$__cs_dir\" || -e \"$__cs_log\" || -L \"$__cs_log\" || -e \"$__cs_res\" || -L \"$__cs_res\" ]]; then")
            lines.append("  printf '%s\\n' " + quote(english ? "Sign-in diagnostic path check failed; aborted." : "登录诊断路径校验失败，已中止。") + " >&2")
            lines.append("  exit 78")
            lines.append("fi")
            lines.append("umask 077")
        }
        if let desktopLogin {
            // Terminal may start long after the app's checks, or after the app has quit. Nobody clicked for
            // this window, so the launcher itself goes on only while this directory is still signed out and
            // the desktop still holds the login it was prepared for. The credential stays inside one pipe.
            lines.append("__cs_state=\"$(" + launch + " --setting-sources '' auth status --json 2>/dev/null </dev/null)\"")
            lines.append("__cs_state=\"${__cs_state//[[:space:]]/}\"")
            // The query above may be slow, so everything read from disk comes after it.
            // Mode files follow DesktopModeInspector: absent, "1p" or no mode at all is a subscription.
            lines.append("__cs_mode=ok")
            lines.append("for __cs_file in " + ["Claude", "Claude-3p"].map {
                quote(desktopLogin.support.appendingPathComponent($0 + "/claude_desktop_config.json").path)
            }.joined(separator: " ") + "; do")
            lines.append("  [[ -e \"$__cs_file\" || -L \"$__cs_file\" ]] || continue")
            lines.append("  __cs_value=\"$(/usr/bin/plutil -extract deploymentMode raw -n -o - \"$__cs_file\" 2>&1)\"")
            lines.append("  [[ \"$__cs_value\" == 1p || \"$__cs_value\" == *'No value at that key path'* ]] || __cs_mode=changed")
            lines.append("done")
            // Settings that passed the app's authentication check must be the very same files.
            for item in desktopLogin.settings {
                lines.append("if [[ -e " + quote(item.file.path) + " || -L " + quote(item.file.path) + " ]]; then __cs_value=\"$(/usr/bin/shasum -a 256 < "
                    + quote(item.file.path) + " 2>/dev/null)\"; else __cs_value=absent; fi")
                lines.append("[[ \"${__cs_value%% *}\" == " + quote(item.digest) + " ]] || __cs_mode=changed")
            }
            lines.append("__cs_desktop=\"$(/usr/bin/plutil -extract 'oauth:tokenCacheV2' raw -n -o - " + quote(desktopLogin.support.appendingPathComponent("Claude/config.json").path)
                + " 2>/dev/null | /usr/bin/shasum -a 256)\"")
            lines.append("if [[ $__cs_mode != ok || \"${__cs_desktop%% *}\" != " + quote(desktopLogin.revision)
                + " || \"$__cs_state\" != *'\"loggedIn\":false'* || ( \"$__cs_state\" != *'\"authMethod\":\"none\"'* && \"$__cs_state\" != *'\"authMethod\":\"claude.ai\"'* ) ]]; then")
            lines.append("  printf '%s\\n' " + quote(english ? "The desktop or terminal sign-in changed. Nothing was started; check it in Claude Switcher."
                                                          : "桌面或终端登录已变化，未发起登录。请在 Claude Switcher 中查看。") + " >&2")
            lines.append("  exit 78")
            lines.append("fi")
        }
        if !instructions.isEmpty { lines.append(instructions.trimmingCharacters(in: .newlines)) }
        // Created only now, so its presence tells the app that the official sign-in really started.
        if attempt != nil { lines.append(": > \"$__cs_log\" || exit 78") }
        lines.append(launch + arguments)
        lines.append("__cs_rc=$?")
        lines.append("if [[ $__cs_rc -eq 0 ]]; then exit 0; fi")
        lines.append("if [[ $__cs_rc -eq 130 ]]; then exit 130; fi")
        if attempt != nil {
            lines.append("__cs_code=''")
            lines.append("__cs_msg=''")
            lines.append("if [[ -r \"$__cs_log\" && ! -L \"$__cs_log\" && -f \"$__cs_log\" && -O \"$__cs_log\" ]]; then")
            lines.append("  if grep -qE 'oauth_callback_account_on_hold' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.accountOnHold.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.accountOnHold.summary(english: english)))
            lines.append("  elif grep -qE 'oauth_callback_state_mismatch|Invalid state parameter' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.staleAuthorizationTab.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.staleAuthorizationTab.summary(english: english)))
            lines.append("  elif grep -qE 'oauth_callback_authorize_error|OAuthCallbackError|access_denied' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.browserAuthorizationCanceled.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.browserAuthorizationCanceled.summary(english: english)))
            lines.append("  elif grep -qE 'oauth_pasted_code_refused|oauth_exchange_invalid_code' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.codeRefused.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.codeRefused.summary(english: english)))
            lines.append("  elif grep -qE 'oauth_callback_server_start_failed' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.localCallbackUnavailable.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.localCallbackUnavailable.summary(english: english)))
            lines.append("  elif grep -qE 'cli_auth_login_not_saved' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.keychainSaveFailed.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.keychainSaveFailed.summary(english: english)))
            lines.append("  elif grep -qE 'ECONNRESET|ECONNREFUSED|ETIMEDOUT|ERR_PROXY_TUNNEL|AxiosError|socket hang up|status=502|status=503' \"$__cs_log\" 2>/dev/null; then")
            lines.append("    __cs_code=" + quote(CLILoginDiagnostics.FailureReason.networkOrProxyInterrupted.rawValue))
            lines.append("    __cs_msg=" + quote(prefix + CLILoginDiagnostics.FailureReason.networkOrProxyInterrupted.summary(english: english)))
            lines.append("  fi")
            lines.append("fi")
            lines.append("if [[ -n \"$__cs_code\" && -d \"$__cs_dir\" && ! -L \"$__cs_dir\" && ! -e \"$__cs_res\" && ! -L \"$__cs_res\" ]]; then")
            lines.append("  (umask 077 && set -C && printf '%s\\n' \"$__cs_code\" > \"$__cs_res\") 2>/dev/null || true")
            lines.append("fi")
            lines.append("printf '\\n' >&2")
            lines.append("if [[ -n \"$__cs_msg\" ]]; then printf '%s\\n' \"$__cs_msg\" >&2; fi")
        } else {
            lines.append("printf '\\n' >&2")
        }
        lines.append("printf " + quote(retryHint + "\\n") + " \"$__cs_rc\" >&2")
        lines.append("exit $__cs_rc")
        return lines.joined(separator: "\n") + "\n"
    }
    static func readSystemProxy() throws -> UsageQueryProxy {
        guard let proxy = try? CLILoopbackProxy.current() else {
            throw CLITerminalFailure.proxyUnavailable
        }
        return proxy
    }
    static func systemProxy() async throws -> UsageQueryProxy {
        try await Task.detached { try readSystemProxy() }.value
    }
    static let traceEndpoints = NetworkProbe.traceEndpoints + [
        "https://platform.claude.com/cdn-cgi/trace", "https://console.anthropic.com/cdn-cgi/trace"
    ]

    static func traceCountry(endpoint: String, proxy: UsageQueryProxy,
                             run: @Sendable ([String]) async throws -> BoundedCLICommand.Output) async -> String? {
        guard let result = try? await run(["-q", "--silent", "--fail", "--max-time", "8", "--proto", "=https",
            "--proxy", proxy.url, "--noproxy", "", "--write-out", "\n%{http_code}", endpoint]),
            !result.timedOut, result.status == 0 else { return nil }
        let lines = result.text.split(separator: "\n")
        guard let code = lines.last.flatMap({ Int($0) }) else { return nil }
        return NetworkObservation.countryFromTrace(lines.dropLast().joined(separator: "\n"), httpStatus: code)
    }
    @MainActor static func open(binding: CLIBinding, home: URL, proxy: UsageQueryProxy,
                                intent: CLITerminalIntent, authorizationInstructions: String,
                                sharing: CLIRoute.SharePreferences,
                                attempt: CLILoginDiagnostics.AttemptFiles? = nil,
                                english: Bool = false, desktopLogin: DesktopLoginPin? = nil,
                                router: URL? = nil) async throws {
        try binding.validate(home: home)
        let executable = try executable(home: home)
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw CLITerminalFailure.terminalUnavailable
        }
        if binding.choice == .isolated {
            try CLIRoute.prepareIsolatedDirectory(binding.directory, home: home, sharing: sharing)
        }
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dev.claudeswitcher.candidate/CLI Launchers")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let command = cache.appendingPathComponent(UUID().uuidString + ".command")
        try script(binding: binding, executable: executable, home: home, proxy: proxy, intent: intent,
                   authorizationInstructions: authorizationInstructions,
                   attempt: attempt, english: english, selfDeleteLauncher: true, desktopLogin: desktopLogin,
                   selection: intent == .open ? CLILaunchRoute.inheritanceEnvironment(binding: binding, home: home) : [:],
                   router: router).write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: config) { _, error in
                    if error != nil { continuation.resume(throwing: CLITerminalFailure.terminalUnavailable) }
                    else { continuation.resume() }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: command)
            throw error
        }
    }
}

@MainActor extension Store {
    /// Set only while this account has a usable one-year login.
    func yearLoginRouter(_ binding: CLIBinding) throws -> URL? {
        guard try yearLoginStatus(binding) != nil else { return nil }
        guard let router = Bundle.main.executableURL else { throw CLITerminalFailure.terminalUnavailable }
        return router
    }

    func checkedCLIProxy() async throws -> UsageQueryProxy {
        let proxy = try await CLITerminalLaunch.systemProxy()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let probe = NetworkProbe(endpoints: CLITerminalLaunch.traceEndpoints) { endpoint in
            await CLITerminalLaunch.traceCountry(endpoint: endpoint, proxy: proxy) { arguments in
                try await BoundedCLICommand.run(home: home, executable: URL(fileURLWithPath: "/usr/bin/curl"),
                    arguments: arguments, inherited: proxy.environment([:]), timeoutSeconds: 9,
                    graceSeconds: 1, combineStderr: false)
            }
        }
        let gate = await protection.preflight(target: .cli, observe: { mode in await probe.observe(mode: mode) })
        guard gate.allowed else { throw CLITerminalFailure.route(gate) }
        return proxy
    }

    private func prepareCLIConnection(home: URL,
                                      recordObserved: @escaping (URL, CLIIdentity?) -> Void,
                                      registerAttempt: @escaping (CLILoginDiagnostics.AttemptFiles?) -> Void) async throws -> CLIConnectionAccess {
        guard !updating else { throw SafetyError("应用正在更新，请稍后打开 CLI。") }
        if isDemo {
            return CLIConnectionAccess(status: { $0.choice == .defaultLogin ? .different : .notLoggedIn },
                                       launch: { [weak self] binding, intent in
                if intent == .signIn, let self, self.cliConnection.signInIsAutomatic {
                    try self.requireCurrentDesktopLogin(for: binding)
                }
            })
        }
        let config = try protection.files.loadConfig()
        let proxy = try await checkedCLIProxy()
        let sharingFile = protection.files.directory.appendingPathComponent("cli-sharing.json")
        return CLIConnectionAccess(status: { [weak self] binding in
            let repo = CLIBindingRepository(file: sharingFile.deletingLastPathComponent().appendingPathComponent("cli-bindings.json"), home: home)
            guard try repo.permits(binding) else { throw SafetyError("该终端目录已关联其他账号，请检查账号归属。") }
            let sharing = CLIRoute.SharePreferencesRepository(file: sharingFile).load()
            if binding.choice == .isolated {
                try CLIRoute.prepareIsolatedDirectory(binding.directory, home: home, sharing: sharing)
            }
            if try self?.yearLoginStatus(binding) != nil {
                recordObserved(binding.directory, binding.identity)
                return .matched
            }
            let report = try await CLIStatusReader.read(home: home, configurationDirectory: binding.directory,
                                                        proxy: proxy, timeoutSeconds: 12)
            guard report.usesConfigurationDirectory(binding.directory) else { throw CLITerminalFailure.wrongDirectory }
            guard report.authMethod == "claude.ai" || (!report.loggedIn && report.authMethod == "none") else {
                throw CLITerminalFailure.otherAuthentication
            }
            let document = AccountUsageQuery.document(for: binding, home: home)
            let metadata = (try? Data(contentsOf: document)).flatMap { try? CLIIdentity.metadata(CLIJSON.field($0, key: "oauthAccount")) }
            let liveIdentity = report.loggedIn ? (report.savedRecord(matching: metadata) ?? report.identity) : nil
            recordObserved(binding.directory, liveIdentity)
            return CLIBindingPolicy.assess(report, binding: binding, metadata: metadata)
        }, launch: { [weak self] binding, intent in
            // Check the listener selection without repeating the remote probes.
            guard try await CLITerminalLaunch.systemProxy() == proxy else {
                throw CLITerminalFailure.proxyChanged
            }
            guard let self, !self.updating, try self.protection.files.loadConfig() == config,
                  try confirmedCurrentProfile() == self.current,
                  self.desktopMatchesCLI(binding.identity),
                  try self.routeBindings.permits(binding),
                  self.cliConfiguration().allowsSubscriptionMutation else {
                throw SafetyError("账号或保护配置已变化，未打开终端。")
            }
            let automatic = intent == .signIn && self.cliConnection.signInIsAutomatic
            let pin = automatic ? try self.requireCurrentDesktopLogin(for: binding) : nil
            let launchedProfile = self.current
            let generation = self.cliStatusGeneration
            let sharing = CLIRoute.SharePreferencesRepository(file: sharingFile).load()
            let english = self.appLanguage == "en"
            let targetLabel = CLILoginDiagnostics.sanitizedEmailHint(binding.identity.email)
                .map { english ? "\(launchedProfile) (\($0))" : "\(launchedProfile)（\($0)）" } ?? launchedProfile
            let org = binding.identity.organizationID ?? ""
            let organization = org.filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let hint = english ? "Check the browser account and organization" : "请核对浏览器中的账号和组织"
            let instructions = appText("cli.authorizationTerminalInstructions", language: self.appLanguage,
                                       arguments: ["account": targetLabel]) + "\n" + hint + " · " + String(organization.prefix(8))
            let attempt: CLILoginDiagnostics.AttemptFiles? = intent == .signIn
                ? (try? CLILoginDiagnostics.createExclusiveAttemptFiles(
                    in: self.protection.files.directory.appendingPathComponent("Diagnostics", isDirectory: true)))
                : nil
            // Without its files an automatic window could not be called back after an account switch.
            if attempt == nil, automatic { throw CLITerminalFailure.statusUnconfirmed }
            do {
                try await CLITerminalLaunch.open(binding: binding, home: home, proxy: proxy, intent: intent,
                    authorizationInstructions: instructions,
                    sharing: sharing,
                    attempt: attempt,
                    english: english, desktopLogin: pin, router: self.yearLoginRouter(binding))
                // Re-verify the exact launched profile and identity after Terminal open returns so a
                // stale async callback never attaches an old attempt to a newly switched profile.
                guard self.current == launchedProfile, generation == self.cliStatusGeneration,
                      (try? confirmedCurrentProfile()) == launchedProfile,
                      self.active?.snapshot?.identity.samePrincipal(as: binding.identity) == true else {
                    if automatic { throw CLITerminalFailure.statusUnconfirmed } // Called back below; not an opened page.
                    if let attempt { CLILoginDiagnostics.cleanupAttemptFiles(attempt) }
                    return
                }
                registerAttempt(attempt)
            } catch {
                if let attempt { CLILoginDiagnostics.cleanupAttemptFiles(attempt) }
                throw error
            }
        })
    }

    func makeCLIConnection() -> CLIConnectionController {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let repository = CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"), home: home)
        var demoBindings: [String: CLIBinding] = [:]
        var observedLiveByDirectory: [String: CLIIdentity] = [:]
        var activeAttempt: CLILoginDiagnostics.AttemptFiles?
        return CLIConnectionController(operations: .init(context: { [weak self] in
            guard let self, self.protection.desktopScope == .subscription,
                  let identity = self.active?.snapshot?.identity, identity.isComplete else { return nil }
            return CLIConnectionContext(profile: self.current, identity: identity)
        }, load: { [weak self] identity in
            if self?.isDemo == true { return demoBindings[try CLIBinding.key(identity)] }
            return try repository.load(identity)
        }, save: { [weak self] binding in
            if self?.isDemo == true { demoBindings[try CLIBinding.key(binding.identity)] = binding; return }
            try repository.save(binding)
            self?.updateCLIRoute()
        }, make: { [weak self] choice, identity in
            var directory = try CLIBinding.directory(for: choice, identity: identity, home: home)
            if choice == .isolated, let self, !self.isDemo, self.active?.snapshot?.identity.samePrincipal(as: identity) == true,
               ProfileTransaction.validName(self.current), !FileManager.default.fileExists(atPath: directory.path) {
                let existing = home.appendingPathComponent(".claude-switcher-cli").appendingPathComponent(self.current)
                if FileManager.default.fileExists(atPath: existing.path) {
                    let docURL = existing.appendingPathComponent(".claude.json")
                    var reusable = false
                    do {
                        let data = try Data(contentsOf: docURL)
                        if let field = try CLIJSON.field(data, key: "oauthAccount") {
                            reusable = (try CLIIdentity.metadata(field))?.samePrincipal(as: identity) == true
                        } else {
                            reusable = true
                        }
                    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                        reusable = true
                    } catch {
                        reusable = false
                    }
                    if reusable { directory = existing }
                }
            }
            let binding = CLIBinding(identity: identity, choice: choice, directory: directory)
            if self?.isDemo != true { try binding.validate(home: home) }
            return binding
        }, access: { [weak self] in
            guard let self else { throw CLITerminalFailure.terminalUnavailable }
            return try await self.prepareCLIConnection(
                home: home,
                recordObserved: { directory, liveIdentity in
                    let key = directory.standardizedFileURL.path
                    if let liveIdentity { observedLiveByDirectory[key] = liveIdentity }
                    else { observedLiveByDirectory.removeValue(forKey: key) }
                },
                registerAttempt: { newAttempt in
                    if let old = activeAttempt { CLILoginDiagnostics.cleanupAttemptFiles(old) }
                    activeAttempt = newAttempt
                })
        }, usesDefaultLogin: { [weak self] identity in
            guard let self else { return false }
            if self.cliRoutingEnabled {
                // Only when the routed default directory actually holds this account; otherwise the
                // account may freely pick its own isolated directory (no credential is moved).
                return self.active?.snapshot?.identity.samePrincipal(as: identity) == true
                    && self.currentCLIRoute()?.choice == .defaultLogin
                    && self.cliObservedIdentity?.samePrincipal(as: identity) == true
            }
            return self.cliObservedIdentity?.samePrincipal(as: identity) == true
                || (self.isDemo && self.cliStatus == .matched && self.cliProfile == self.current)
        }, backupDefaultLogin: { [weak self] expected in
            guard let self else { throw SafetyError("CLI 备份尚未完成。") }
            // Directory routing never copies credentials: a copy of a rotating refresh token goes stale.
            if self.isDemo || self.cliRoutingEnabled { return }
            guard self.current == expected.profile,
                  self.active?.snapshot?.identity.samePrincipal(as: expected.identity) == true else {
                throw SafetyError("账号已变化，未更新 CLI 备份。")
            }
            try await self.backupCurrentDefaultCLI(manual: true)
        }, focusAuthorizationTerminal: { [weak self] in
            if self?.isDemo == true { return true }
            guard let terminal = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first,
                  !terminal.isTerminated else { return false }
            return terminal.isActive || terminal.activate(options: [])
        }, didVerifyLogin: { [weak self] expected, binding in
            self?.cliRecoveryExhaustedProfiles.remove(expected.profile)
            self?.clearStaleCLIUsageLoginNotice(profile: expected.profile, identity: binding.identity)
            if let account = binding.identity.accountID {
                self?.updateTerminalSignIn { $0.didVerifyTerminal(account: account) }
            }
            if binding.choice == .defaultLogin || self?.cliRoutingEnabled == true {
                guard let self, self.desktopMatchesCLI(binding.identity),
                      self.currentCLIRoute()?.directory.path == binding.directory.path else { return }
                self.verifiedRoute = binding
                self.publishLinkedDefaultCLIReport(binding.identity, profile: expected.profile)
                _ = self.updateCLIRoute()
            }
        }, didObserveDefaultStatus: { [weak self] expected, status in
            guard let self, !self.isDemo, self.current == expected.profile,
                  self.active?.snapshot?.identity.samePrincipal(as: expected.identity) == true else { return }
            // The published status describes the routed directory; a default-directory probe only
            // speaks for an account routed to the default directory.
            if self.cliRoutingEnabled, self.currentCLIRoute()?.choice != .defaultLogin { return }
            if status == .notLoggedIn {
                self.cliStatusGeneration += 1
                self.cliObservedIdentity = nil
                self.cliProfile = nil
                self.cliEmail = nil
                self.cliStatus = .needsLogin
                self.cliStatusDetail = "CLI 报告默认配置未登录。"
                self.cliStandaloneVerified = false
                self.cliStatusCheckedAt = Date()
                self.cliRecoverableForCurrent = false
                self.cliConnection.refreshLocalRecord()
            } else if status == .different {
                self.cliStatusGeneration += 1
                self.cliObservedIdentity = nil
                self.cliProfile = nil
                self.cliStatus = .different
                self.cliStatusCheckedAt = Date()
                self.cliRecoverableForCurrent = false
                self.cliConnection.refreshLocalRecord()
            }
        }, localRecord: { [weak self] identity, binding in
            guard let self else { return .unconfirmed }
            if self.isDemo {
                if let binding { return .sameAccount(binding.choice) }
                return self.current == "Personal" ? .sameAccount(.defaultLogin) : .notPrepared
            }
            func metadata(_ url: URL) throws -> CLIIdentity? {
                let data: Data
                do { data = try Data(contentsOf: url) }
                catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
                return try CLIIdentity.metadata(CLIJSON.field(data, key: "oauthAccount"))
            }
            func document(for directory: URL, choice: CLIBindingChoice) -> URL {
                choice == .defaultLogin ? home.appendingPathComponent(".claude.json") : directory.appendingPathComponent(".claude.json")
            }
            let defaultSignedOut = self.cliStatus == .needsLogin && self.cliStatusCheckedAt != nil
            // With routing on, the published status describes this account's own directory.
            let isolatedSignedOut = defaultSignedOut && self.cliRoutingEnabled
            do {
                if try self.yearLogins.info(identity)?.isUsable() == true {
                    guard self.active?.snapshot?.identity.samePrincipal(as: identity) == true,
                          let route = self.currentCLIRouteDetailed() else { return .unconfirmed }
                    return CLILocalRecordPolicy.assess(route: route, signedOut: defaultSignedOut)
                }
                if let binding {
                    if binding.choice == .defaultLogin && defaultSignedOut { return .notPrepared }
                    let record = try metadata(document(for: binding.directory, choice: binding.choice))
                    if binding.choice == .defaultLogin, record == nil { return .notPrepared }
                    return CLILocalRecordPolicy.assess(binding: binding,
                        bindingMetadata: record,
                        defaultMetadata: nil, isolatedMetadata: nil, expected: identity,
                        isolatedSignedOut: isolatedSignedOut)
                }
                var isolated: CLIIdentity?
                let candidate = try CLIBinding.directory(for: .isolated, identity: identity, home: home)
                isolated = try metadata(candidate.appendingPathComponent(".claude.json"))
                if isolated == nil, ProfileTransaction.validName(self.current) {
                    isolated = try metadata(home.appendingPathComponent(".claude-switcher-cli/\(self.current)/.claude.json"))
                }
                let defaultMeta = defaultSignedOut ? nil : try metadata(home.appendingPathComponent(".claude.json"))
                return CLILocalRecordPolicy.assess(binding: nil, bindingMetadata: nil,
                    defaultMetadata: defaultMeta,
                    isolatedMetadata: isolated, expected: identity, isolatedSignedOut: isolatedSignedOut)
            } catch { return .unconfirmed }
        }, hasRecoverableBackup: { [weak self] expected in
            guard let self, !self.isDemo, !self.cliRoutingEnabled, self.current == expected.profile,
                  ProfileTransaction.validName(expected.profile) else { return false }
            return try self.hasRecoverableCLILogin(for: expected, allowInteraction: true)
        }, restoreLegacyBackup: { [weak self] expected in
            guard let self else { throw SafetyError("旧 CLI 备份无法恢复。") }
            guard await self.moveTerminal(to: expected.profile, confirmedIdentity: expected.identity) else {
                let reason = self.banner ?? "旧 CLI 备份无法恢复。"
                if !self.defaultCLISyncNeedsReview { self.banner = nil }
                throw SafetyError(reason)
            }
        }, lastLoginDiagnostic: { [weak self] in
            guard let self, !self.isDemo, let attempt = activeAttempt else { return nil }
            return CLILoginDiagnostics.readAttemptResult(from: attempt.resultFile)
        }, clearSignInAttempt: {
            if let old = activeAttempt {
                CLILoginDiagnostics.cleanupAttemptFiles(old)
                activeAttempt = nil
            }
        }, releaseSignInAttempt: {
            activeAttempt = nil
        }, signInStarted: {
            guard let attempt = activeAttempt else { return true } // No receipt to wait for.
            return FileManager.default.fileExists(atPath: attempt.rawLog.path)
                || FileManager.default.fileExists(atPath: attempt.resultFile.path)
        }, mismatchDetail: { [weak self] binding, expected in
            guard let self, !self.isDemo else { return nil }
            let english = self.appLanguage == "en"
            let observed = observedLiveByDirectory[binding.directory.standardizedFileURL.path]
            let actual = observed?.email.flatMap { CLILoginDiagnostics.sanitizedEmailHint($0) }
            let target = CLILoginDiagnostics.sanitizedEmailHint(expected.identity.email) ?? expected.profile
            if let actual {
                if actual.caseInsensitiveCompare(target) == .orderedSame {
                    let sameOrg = observed?.organizationID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        == expected.identity.organizationID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if sameOrg {
                        return english
                            ? "This directory is signed in as \(actual) with a different account ID than \(expected.profile). Sign in again with the matching account."
                            : "该目录当前登录的是 \(actual)，但账号 ID 与 \(expected.profile) 不一致；请重新授权并选择对应账号。"
                    }
                    return english
                        ? "This directory is signed in as \(actual) in a different organization than \(expected.profile). Sign in again and pick the matching organization."
                        : "该目录当前登录的是 \(actual)，但所属组织与 \(expected.profile) 不一致；请重新授权并选择对应组织。"
                }
                return english
                    ? "This directory is signed in as \(actual), not \(expected.profile) (\(target)). Sign in again with the target account."
                    : "该目录当前登录的是 \(actual)，与目标账号 \(expected.profile)（\(target)）不一致；请用目标账号重新授权。"
            }
            return english
                ? "This directory is signed into a different account or organization than \(expected.profile) (\(target)). Sign in again with the target account."
                : "该目录登录的账号或组织与 \(expected.profile)（\(target)）不一致；请用目标账号重新授权。"
        }))
    }

    func targetIsolatedStore(for target: String, identity: CLIIdentity?, allowInteraction: Bool) throws -> CLIDefaultMirror.DirectoryStore? {
        guard let identity, identity.isComplete else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let repository = CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"), home: home)
        return try CLIDefaultMirror.isolatedDirectory(identity: identity, profile: target, home: home, repository: repository)
            .map { Self.isolatedStore($0, allowInteraction: allowInteraction) }
    }

    func hasRecoverableCLILogin(for expected: CLIConnectionContext, allowInteraction: Bool) throws -> Bool {
        guard !isDemo, ProfileTransaction.validName(expected.profile), expected.identity.isComplete,
              !cliRecoveryExhaustedProfiles.contains(expected.profile) else { return false }
        if let data = try KeychainReadAccess.read(service: switcherService, account: "cli-" + expected.profile,
                                                  allowInteraction: allowInteraction) {
            let backup = try CLIBackup(data: data)
            if backup.login.hasSecrets {
                guard try backup.login.identity?.samePrincipal(as: expected.identity) == true else {
                    throw SafetyError("保存的终端备份属于其他账号或组织，请直接登录当前账号。")
                }
                if backup.login.usableAccessToken(now: Date()) != nil || backup.login.hasRefreshToken {
                    return true
                }
            }
        }
        if let store = try targetIsolatedStore(for: expected.profile, identity: expected.identity, allowInteraction: allowInteraction),
           let owned = try CLIDefaultMirror.ownedLogin(in: store, expected: expected.identity),
           owned.usableAccessToken(now: Date()) != nil || owned.hasRefreshToken {
            return true
        }
        return false
    }

    /// Passive background check: never decrypts Keychain data and never guesses from stale
    /// `.claude.json` or empty Keychain stubs. Only reports recoverable when the account's isolated
    /// directory actually reports `loggedIn == true` via local `claude auth status` (zero network,
    /// zero Keychain prompt) and recovery has not already been exhausted for this profile.
    func hasPassiveRecoverableCLILoginForCurrent() async -> Bool {
        guard !isDemo, protection.desktopScope == .subscription,
              ProfileTransaction.validName(current),
              !cliRecoveryExhaustedProfiles.contains(current),
              let identity = active?.snapshot?.identity, identity.isComplete else { return false }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let repository = CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"), home: home)
        guard let directory = try? CLIDefaultMirror.isolatedDirectory(identity: identity, profile: current, home: home, repository: repository),
              let report = try? await CLIStatusReader.read(home: home, configurationDirectory: directory, timeoutSeconds: 4, graceSeconds: 1),
              report.loggedIn, report.authMethod == "claude.ai" else {
            return false
        }
        let docData = try? Data(contentsOf: directory.appendingPathComponent(".claude.json"))
        let metadata = docData.flatMap { try? CLIIdentity.metadata(CLIJSON.field($0, key: "oauthAccount")) }
        let observed = report.savedRecord(matching: metadata) ?? report.identity
        return observed.samePrincipal(as: identity)
    }
}
