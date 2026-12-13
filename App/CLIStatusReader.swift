import Foundation
import SwitcherCore

enum CLIStatusReader {
    /// Native installs use a versioned symlink. Unknown layouts simply get no deadline hint.
    static func installedVersion(home: URL) -> String? {
        guard let executable = try? CLITerminalLaunch.executable(home: home) else { return nil }
        let version = executable.resolvingSymlinksInPath().lastPathComponent
        return AppVersion(version) == nil ? nil : version
    }

    static func read(home: URL, configurationDirectory: URL? = nil, proxy: UsageQueryProxy? = nil,
                     timeoutSeconds: TimeInterval = 8, graceSeconds: TimeInterval = 2) async throws -> CLIReportedStatus {
        try await Task.detached(priority: .utility) {
            let paths = [home.appendingPathComponent(".local/bin/claude"), URL(fileURLWithPath: "/opt/homebrew/bin/claude"), URL(fileURLWithPath: "/usr/local/bin/claude")]
            guard let executable = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
                throw SafetyError("未找到本机 Claude CLI，未修改登录。")
            }
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path
            if let configurationDirectory {
                environment = CLITerminalLaunch.environment(home: home, directory: configurationDirectory, inherited: environment)
            } else {
                // The default directory is meant: never inherit a routed directory from a parent shell.
                environment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
            }
            if let proxy { environment = proxy.environment(environment, bypass: "localhost,127.0.0.1,::1") }
            environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            environment["DISABLE_AUTOUPDATER"] = "1"
            let result = try await StatusObservations.shared.run(
                home: home, directory: configurationDirectory ?? home.appendingPathComponent(".claude"),
                executable: executable, environment: environment, timeout: timeoutSeconds, grace: graceSeconds)
            guard !result.timedOut, [0, 1].contains(result.status) else {
                if configurationDirectory != nil {
                    throw result.timedOut ? CLITerminalFailure.statusTimedOut : CLITerminalFailure.statusUnconfirmed
                }
                throw SafetyError("CLI 状态读取超时或未完成，未修改登录。")
            }
            let report = try CLIReportedStatus(data: Data(result.text.utf8))
            guard (result.status == 0) == report.loggedIn else { throw SafetyError("CLI 退出状态与登录报告不一致。") }
            return report
        }.value
    }
}

/// One observer per directory. A slow official CLI can finish, but its stale reply is discarded.
/// A timed-out process cannot accumulate more copies on successive panel refreshes.
private actor StatusObservations {
    static let shared = StatusObservations()
    private var running = Set<String>()
    private var pending = [String: CheckedContinuation<BoundedCLICommand.Output, Error>]()

    func run(home: URL, directory: URL, executable: URL, environment: [String: String],
             timeout: TimeInterval, grace: TimeInterval) async throws -> BoundedCLICommand.Output {
        let path = directory.standardizedFileURL.path
        guard running.insert(path).inserted else { throw CLITerminalFailure.statusUnconfirmed }
        return try await withCheckedThrowingContinuation { continuation in
            pending[path] = continuation
            let deadline = Task {
                do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
                catch { return }
                pending.removeValue(forKey: path)?.resume(throwing: CLITerminalFailure.statusTimedOut)
            }
            Task {
                defer { deadline.cancel(); running.remove(path) }
                do {
                    let output = try await BoundedCLICommand.run(home: home, executable: executable,
                        arguments: ["auth", "status"], inherited: environment, timeoutSeconds: timeout,
                        graceSeconds: grace, combineStderr: false, observeStatus: true)
                    pending.removeValue(forKey: path)?.resume(returning: output)
                } catch { pending.removeValue(forKey: path)?.resume(throwing: error) }
            }
        }
    }
}
