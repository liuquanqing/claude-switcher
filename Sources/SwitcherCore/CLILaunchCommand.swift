import Darwin
import Foundation

/// The PATH shim execs the existing Switcher binary before any App startup. Only the final
/// exec receives the user's stdin, arguments and process-local directory selection.
extension CLILaunchRoute {
    public static func runIfRequested() {
        guard CommandLine.arguments.dropFirst().first == "--switcher-cli-route" else { return }
        run(version: installedVersion, settings: URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json"),
            proxy: CLILoopbackProxy.checked, yearLogin: CLIYearLogin.Store.keychain.token)
    }

    private static func refuse(_ message: String) -> Never {
        let text = "claude-route: " + message + "\n"
        text.withCString { _ = Darwin.write(STDERR_FILENO, $0, text.utf8.count) }
        _exit(78)
    }

    /// Test driver supplies only the installed version and policy path. No environment switches
    /// in the shipped binary can turn off Desktop inspection or shorten the deadline.
    @_spi(LaunchFixture)
    public static func run(version: () throws -> String, settings: URL?,
                           proxy: () throws -> CLILoopbackProxy,
                           yearLogin: (CLIIdentity) throws -> String?) -> Never {
        let deadline = DispatchTime.now() + .seconds(5)
        // Bound the entire check, including unresponsive file reads. Never signal the official CLI.
        // Successful exec replaces this process and its timer. A late status cannot launch anything.
        // asyncAfter may coalesce this wakeup past the deadline and wait for a late CLI response.
        let watchdog = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
        watchdog.schedule(deadline: deadline, leeway: .nanoseconds(0))
        watchdog.setEventHandler { refuse("核验超时，请稍后重试。") }
        watchdog.activate()
        defer { watchdog.cancel() }
        do {
            var env = ProcessInfo.processInfo.environment
            // The official CLI hides its login from the commands it runs. If one still arrives, it
            // belongs to the parent's account only and is looked up again when it applies.
            if let own = env[CLIYearLogin.environmentKey], let parent = try? Inheritance.read(env),
               (try? yearLogin(parent.target.identity)) == own {
                guard unsetenv(CLIYearLogin.environmentKey) == 0 else { throw invalid }
                env.removeValue(forKey: CLIYearLogin.environmentKey)
            }
            guard let rawHome = env["HOME"], rawHome.hasPrefix("/"), CommandLine.argc >= 3 else { throw invalid }
            let home = URL(fileURLWithPath: rawHome, isDirectory: true)
            let executable = CommandLine.arguments[2]
            let target = try check(home: home, executable: executable, environment: env, version: version,
                                   settings: settings, proxy: proxy, yearLogin: yearLogin)
            for key in [selectionKey, managedKey, "CLAUDE_SWITCHER_ROUTE"] {
                guard unsetenv(key) == 0 else { throw invalid }
            }
            if let (target, verifiedProxy, token) = target {
                guard try proxy() == verifiedProxy else {
                    throw SafetyError("系统代理已变化，请重试。")
                }
                for key in CLILoopbackProxy.removedCLIKeys {
                    guard unsetenv(key) == 0 else { throw invalid }
                }
                for (key, value) in verifiedProxy.cliEnvironment([:]) {
                    guard setenv(key, value, 1) == 0 else { throw invalid }
                }
                for (key, value) in try target.environment() {
                    guard setenv(key, value, 1) == 0 else { throw invalid }
                }
                if let path = target.target.configuration {
                    guard setenv("CLAUDE_CONFIG_DIR", path, 1) == 0 else { throw invalid }
                } else if unsetenv("CLAUDE_CONFIG_DIR") != 0 { throw invalid }
                if let token { guard setenv(CLIYearLogin.environmentKey, token, 1) == 0 else { throw invalid } }
            }
            guard DispatchTime.now() < deadline else { refuse("核验超时，请稍后重试。") }
            execv(executable, CommandLine.unsafeArgv.advanced(by: 2))
            refuse("无法启动 Claude Code，请确认安装位置。")
        } catch let error as SafetyError {
            refuse(error.message)
        } catch {
            refuse(invalid.message)
        }
    }

    private static func check(home: URL, executable: String, environment env: [String: String],
                              version: () throws -> String, settings: URL?,
                              proxy: () throws -> CLILoopbackProxy,
                              yearLogin: (CLIIdentity) throws -> String?) throws -> (Inheritance, CLILoopbackProxy, String?)? {
        let inherited = try Inheritance.read(env)
        let configured = env["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let fromClaude = env["CLAUDECODE"] == "1" || env["CLAUDE_CODE_SESSION_ID"] != nil
        if let configured, configured != inherited?.target.configuration,
           configured != env["CLAUDE_SWITCHER_ROUTE"] {
            if inherited == nil, fromClaude,
               configured.hasPrefix(home.appendingPathComponent(".claude-switcher-cli").path + "/") {
                throw SafetyError("原任务已丢失账号标记，请从 Switcher 指定账号启动。")
            }
            return nil
        }
        let directory = support(home).appendingPathComponent("ClaudeSwitcher", isDirectory: true)
        let file = directory.appendingPathComponent("current-cli-dir")
        let marker: Inheritance
        let route: Selection?
        if let inherited {
            guard configured == inherited.target.configuration else { throw invalid }
            marker = Inheritance(generation: inherited.generation, parentPID: getpid(), target: inherited.target)
            route = nil
        } else {
            guard env["CLAUDE_SWITCHER_ROUTE"] == nil, !fromClaude else { throw invalid }
            let selected = try Selection.read(file)
            if selected.scope == .api {
                let mode = DesktopModeInspector.evidence(support: support(home))
                guard mode.scope == .api, mode.modeSignature == selected.modeRevision, selected.target == nil,
                      selected.desktop == nil, try selected.matches(file: file, home: home) else { throw changed }
                return nil
            }
            guard !["SSH_CLIENT", "SSH_CONNECTION", "SSH_TTY"].contains(where: { env[$0]?.isEmpty == false }) else {
                throw SafetyError("远程终端无法确认桌面选择，请指定账号启动。")
            }
            guard let target = selected.target, try selected.matches(file: file, home: home) else { throw invalid }
            try selected.checkDesktop(home: home, version: version)
            marker = Inheritance(generation: selected.generation, parentPID: getpid(), target: target)
            route = selected
        }
        let target = marker.target
        try target.validate(home: home)
        // Only managed subscription routes get a proxy. Explicit directories and API mode
        // returned above and retain the caller's own network environment.
        let selectedProxy = try proxy()
        var statusEnv = selectedProxy.cliEnvironment(env)
        statusEnv["CLAUDE_CONFIG_DIR"] = target.configuration
        let before = try target.configurationState(home: home, environment: statusEnv, settings: settings)
        // The keychain item is stored per account and organization, so it can only be this target's own.
        // Anything else the caller chose to start keeps using the regular sign-in.
        let token = officialLocations(home: home).contains { $0.path == executable } ? try yearLogin(target.identity) : nil
        let status = try readStatus(executable: executable, environment: statusEnv, token: token)
        try target.validate(home: home)
        let after = try target.configurationState(home: home, environment: statusEnv, settings: settings)
        guard before == after else { throw changed }
        if let saved = after.metadata?.email, let observed = status.identity.email,
           saved.caseInsensitiveCompare(observed) != .orderedSame { throw changed }
        let binding = CLIBinding(identity: target.identity, choice: target.choice, directory: target.directory)
        // With a one-year login the CLI names its source but no account. Anything it does name must agree.
        let matches = token == nil ? CLIBindingPolicy.assess(status, binding: binding, metadata: after.metadata) == .matched
            : [(status.identity.accountID, target.account), (status.identity.organizationID, target.organization)]
                .allSatisfy { $0 == nil || $0?.lowercased() == $1.lowercased() }
        guard matches else {
            throw SafetyError("终端登录、账号或组织不匹配，请在 Switcher 中检查原账号。")
        }
        if let route {
            try route.checkDesktop(home: home, version: version)
            guard try route.matches(file: file, home: home) else { throw changed }
        }
        return (marker, selectedProxy, token)
    }

    private static func readStatus(executable: String, environment: [String: String], token: String?) throws -> CLIReportedStatus {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = ["auth", "status"]
        var env = environment
        env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        env["DISABLE_AUTOUPDATER"] = "1"
        if let token { env[CLIYearLogin.environmentKey] = token }
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = pipe
        try task.run()
        var data = Data()
        while let block = try pipe.fileHandleForReading.read(upToCount: 16384), !block.isEmpty {
            data.append(block)
            guard data.count <= 1024 * 1024 else { throw invalid }
        }
        task.waitUntilExit()
        guard task.terminationReason == .exit, task.terminationStatus == 0,
              let report = try? CLIReportedStatus(data: data), report.loggedIn,
              report.authMethod == (token == nil ? "claude.ai" : "oauth_token"),
              let exact = try CLIJSON.object(data)["configDirectory"] as? String,
              exact == (environment["CLAUDE_CONFIG_DIR"] ?? (environment["HOME"] ?? "") + "/.claude") else {
            throw SafetyError("终端登录或目录未确认，请在 Switcher 中检查。")
        }
        return report
    }

    struct ConfigurationState: Equatable {
        let metadata: CLIIdentity?
        let settings: [Data?]
    }
}

private extension CLILaunchRoute.Selection {
    func matches(file: URL, home: URL) throws -> Bool {
        try CLIPrivateFile.read(file) == Data(contents(home: home).utf8)
    }

    func checkDesktop(home: URL, version: () throws -> String) throws {
        guard scope == .subscription, let desktop, let target, modeRevision == desktop.modeRevision,
              try CLILaunchRoute.desktop(home: home, profile: desktop.profile, identity: target.identity, version: version) == desktop
        else { throw CLILaunchRoute.desktopError }
    }
}

private extension CLILaunchRoute.Target {
    func configurationState(home: URL, environment: [String: String], settings: URL?) throws -> CLILaunchRoute.ConfigurationState {
        // auth status and the eventual request must see the same CWD and settings sources.
        let unsupported = ["--settings", "--setting-sources", "--bare"]
        guard !CommandLine.arguments.dropFirst(3).prefix(while: { $0 != "--" }).contains(where: { arg in
            unsupported.contains { arg == $0 || arg.hasPrefix($0 + "=") }
        }) else { throw SafetyError("此调用指定了其他配置来源，请显式指定目录。") }
        var env = environment
        env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        let keys = env.keys.sorted().filter { key in
            AuthenticationConfiguration.inspect(environment: [key: env[key] ?? ""], documents: []).otherAuthentication
        }
        if let key = keys.first {
            throw SafetyError("环境变量 \(key) 可能覆盖订阅账号，请明确指定目录。")
        }
        var paths = [directory.appendingPathComponent("settings.json"), directory.appendingPathComponent("settings.local.json")]
        var current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        // getcwd() and HOME can name the same directory via /private/var and /var.
        var homeInfo = stat()
        guard stat(home.path, &homeInfo) == 0 else { throw CLILaunchRoute.invalid }
        while current.path != "/" {
            var here = stat()
            guard stat(current.path, &here) == 0 else { throw CLILaunchRoute.invalid }
            if here.st_dev == homeInfo.st_dev, here.st_ino == homeInfo.st_ino { break }
            paths.append(current.appendingPathComponent(".claude/settings.json"))
            paths.append(current.appendingPathComponent(".claude/settings.local.json"))
            current.deleteLastPathComponent()
        }
        let original = home.appendingPathComponent(".claude")
        var documents = try paths.enumerated().map { index, path -> Data? in
            // 1.3.8 installations may have intentionally linked only these two preference files.
            // Resolve only the exact matching original. Never follow a linked identity document.
            if index < 2, choice == .isolated,
               (try? FileManager.default.destinationOfSymbolicLink(atPath: path.path)) != nil {
                let expected = original.appendingPathComponent(path.lastPathComponent)
                guard path.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path,
                      let data = try CLIPrivateFile.readDocument(expected) else { throw CLILaunchRoute.changed }
                return data
            }
            return try CLIPrivateFile.readDocument(path)
        }
        if let settings {
            // Managed policy files can be root-owned.
            do { documents.append(try Data(contentsOf: settings)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { documents.append(nil) }
        }
        guard AuthenticationConfiguration.inspect(environment: [:], documents: documents.compactMap { $0 }).allowsSubscriptionMutation else {
            throw SafetyError("项目或终端配置可能覆盖订阅账号，请先检查配置。")
        }
        let file = (choice == .isolated ? directory : home).appendingPathComponent(".claude.json")
        let metadata = try CLIIdentity.metadata(CLIJSON.field(CLIPrivateFile.readDocument(file), key: "oauthAccount"))
        if let metadata, !identity.samePrincipal(as: metadata) { throw CLILaunchRoute.changed }
        return .init(metadata: metadata, settings: documents)
    }
}
