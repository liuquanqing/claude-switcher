import AppKit
import CryptoKit
import Darwin
import Foundation

/// A selection is a hint, never proof of login. Do not serialize CLIBinding (it may contain email).
public enum CLILaunchRoute {
    static let selectionKey = "CLAUDE_SWITCHER_SELECTION"
    static let managedKey = "CLAUDE_SWITCHER_MANAGED"
    static let desktopError = SafetyError("桌面档案、登录或版本未确认，请在 Switcher 中检查，或指定账号启动。")
    static let verifiedDesktopVersions = 19...20
    static let changed = SafetyError("账号或配置已变化，请重试。")
    static let invalid = SafetyError("终端选择尚未确认，请在 Switcher 中检查账号或重新设置 claude-switcher-route。")

    struct Target: Codable, Equatable {
        let account: String
        let organization: String
        let choice: CLIBindingChoice
        let path: String
        let canonicalPath: String
        let device: dev_t
        let inode: ino_t

        var directory: URL { URL(fileURLWithPath: path, isDirectory: true) }
        var identity: CLIIdentity { CLIIdentity(accountID: account, organizationID: organization, email: nil) }
        var configuration: String? { choice == .isolated ? path : nil }

        init(_ binding: CLIBinding, home: URL) throws {
            guard binding.identity.isComplete, let account = binding.identity.accountID,
                  let organization = binding.identity.organizationID else { throw invalid }
            try binding.validate(home: home)
            let directory = binding.directory
            let root = home.appendingPathComponent(".claude-switcher-cli", isDirectory: true)
            let expected = binding.choice == .defaultLogin ? home.appendingPathComponent(".claude", isDirectory: true)
                : root.appendingPathComponent(directory.lastPathComponent, isDirectory: true)
            guard directory.path == expected.path, ProfileTransaction.validName(directory.lastPathComponent)
                    || binding.choice == .defaultLogin else { throw invalid }
            let name = directory.lastPathComponent
            if binding.choice == .isolated, name.count == 64, name.allSatisfy({ $0.isHexDigit }) {
                guard name == (try CLIBinding.key(binding.identity)) else { throw invalid }
            }
            var info = stat()
            for url in binding.choice == .isolated ? [root, directory] : [directory] {
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                    throw invalid
                }
                if binding.choice == .isolated, info.st_mode & 0o7777 != 0o700 {
                    throw SafetyError("独立目录及其根目录权限要求 700，请在 Switcher 中检查。")
                }
            }
            self.account = account
            self.organization = organization
            choice = binding.choice
            path = directory.path
            canonicalPath = directory.resolvingSymlinksInPath().path
            device = info.st_dev
            inode = info.st_ino
        }

        func validate(home: URL) throws {
            let binding = CLIBinding(identity: identity, choice: choice, directory: directory)
            guard try Target(binding, home: home) == self else { throw changed }
        }
    }

    struct Inheritance: Codable {
        let generation: UUID
        let parentPID: pid_t
        let target: Target

        func environment() throws -> [String: String] {
            let data = try JSONEncoder().encode(self)
            return [selectionKey: data.base64EncodedString(), managedKey: digest(data)]
        }

        static func read(_ environment: [String: String]) throws -> Self? {
            if environment[selectionKey] == nil && environment[managedKey] == nil { return nil }
            guard let value = environment[selectionKey], let data = Data(base64Encoded: value),
                  environment[managedKey] == digest(data),
                  let marker = try? JSONDecoder().decode(Self.self, from: data), marker.parentPID > 0 else {
                throw SafetyError("原任务的账号标记不完整，请指定账号启动。")
            }
            // Detached jobs outlive their parent. Never infer identity from a live or reused PID.
            return marker
        }
    }

    public static func inheritanceEnvironment(binding: CLIBinding, home: URL) throws -> [String: String] {
        try Inheritance(generation: UUID(), parentPID: getpid(), target: Target(binding, home: home)).environment()
    }

    /// `modeRevision` holds the mode signature, not a file revision: Desktop saves UI preferences into
    /// the same file many times an hour, and that must not stop a launch.
    struct Desktop: Codable, Equatable {
        let profile: String
        let version: String
        let loginRevision: String
        let modeRevision: String
    }

    struct Selection: Codable, Equatable {
        let schema: Int
        var generation: UUID
        let scope: DesktopProtectionScope
        let target: Target?
        let desktop: Desktop?
        let modeRevision: String

        static func read(_ file: URL) throws -> Self {
            guard let data = try CLIPrivateFile.read(file) else { throw invalid }
            if data == Data(CLIRoute.invalidRouteSentinel.utf8) {
                throw paused(in: file.deletingLastPathComponent())
            }
            guard let split = data.firstIndex(of: 10),
                  let result = try? JSONDecoder().decode(Self.self, from: data.suffix(from: split + 1)),
                  result.schema == 3 else { throw invalid }
            return result
        }

        private static func paused(in directory: URL) -> SafetyError {
            let fallback = SafetyError("当前 CLI 路由准备未完成或已失效，请在 Switcher 中检查账号状态。")
            let fd = open(directory.appendingPathComponent(CLIRoute.reasonFilename).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return fallback }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_mode & 0o7777 == 0o600, info.st_size > 0, info.st_size <= 4096,
                  let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 4097),
                  bytes.count <= 4096, let raw = String(data: bytes, encoding: .utf8) else { return fallback }
            let first = raw.prefix(while: { !$0.isNewline }).prefix(512)
            let clean = first.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return fallback }
            return SafetyError("当前 CLI 路由已暂停：\(clean)（详情：\(directory.appendingPathComponent(CLIRoute.statusFilename).path)）")
        }

        // A refresh of the same verified selection must not invalidate an in-flight check.
        // After INVALID or any change, even a return to the same account gets a new generation.
        func published(home: URL) throws -> String {
            let file = support(home).appendingPathComponent("ClaudeSwitcher/current-cli-dir")
            if let old = try? Self.read(file) {
                var candidate = self
                candidate.generation = old.generation
                if candidate == old { return try old.contents(home: home) }
            }
            return try contents(home: home)
        }

        func contents(home: URL) throws -> String {
            let path = target?.path ?? home.appendingPathComponent(".claude").path
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return path + "\n" + String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func support(_ home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    static func installedVersion() throws -> String {
        let id = "com.anthropic.claudefordesktop"
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        guard running.count <= 1,
              let app = running.isEmpty ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) : running.first?.bundleURL,
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == id,
              let version = info["CFBundleShortVersionString"] as? String else { throw desktopError }
        return version
    }

    static func desktop(home: URL, profile: String, identity: CLIIdentity, version: () throws -> String) throws -> Desktop {
        let support = support(home)
        let mode = DesktopModeInspector.evidence(support: support)
        let marker = support.appendingPathComponent("Claude-Profiles/.current")
        let config = support.appendingPathComponent("Claude/config.json")
        let observedVersion = try version()
        // Desktop 19 and 20 use the local schema checked below. A later version may leave these fields
        // behind without updating them, so it waits for a check of its own and says so by name.
        // An upgrade must still refresh the exact version stamped in a selection before the next launch.
        guard let parsed = AppVersion(observedVersion) else { throw desktopError }
        guard let major = parsed.numbers.first, verifiedDesktopVersions.contains(major), parsed.prerelease.isEmpty else {
            throw SafetyError("Switcher 尚未适配当前的 Claude 桌面版本 \(observedVersion)，请更新 Switcher，或指定账号启动。")
        }
        guard mode.scope == .subscription, let modeSignature = mode.modeSignature,
              ProfileTransaction.validName(profile), let name = try CLIPrivateFile.readDocument(marker),
              String(data: name, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == profile,
              let data = try CLIPrivateFile.readDocument(config), let object = try? CLIJSON.object(data),
              let account = object["lastKnownAccountUuid"] as? String,
              CLIReportedStatus.sameAccountRecord(identity, .init(accountID: account, organizationID: nil, email: nil)) == true,
              let localLogin = object["oauth:tokenCacheV2"] as? String,
              !localLogin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw desktopError }
        // The organization comes from the App's verified principal. Reject conflicting local hints.
        for key in ["lastKnownOrganizationUuid", "lastKnownOrgUuid"] where object[key] != nil {
            guard identity.samePrincipal(as: .init(accountID: account, organizationID: object[key] as? String,
                                                          email: nil)) else { throw desktopError }
        }
        return Desktop(profile: profile, version: observedVersion, loginRevision: digest(Data(localLogin.utf8)), modeRevision: modeSignature)
    }

    /// The account folder's own two settings files, read exactly as a launch reads them.
    public static func accountSettings(choice: CLIBindingChoice, directory: URL, home: URL) throws -> [Data?] {
        try ["settings.json", "settings.local.json"].map { name in
            let path = directory.appendingPathComponent(name)
            // 1.3.8 installations may have intentionally linked only these two preference files.
            // Resolve only the exact matching original. Never follow a linked identity document.
            guard choice == .isolated, (try? FileManager.default.destinationOfSymbolicLink(atPath: path.path)) != nil else {
                return try CLIPrivateFile.readDocument(path)
            }
            let expected = home.appendingPathComponent(".claude").appendingPathComponent(name)
            guard path.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path,
                  let data = try CLIPrivateFile.readDocument(expected) else { throw changed }
            return data
        }
    }

    /// Where the official installers put `claude`. Only these ever receive a one-year login.
    public static func officialLocations(home: URL) -> [URL] {
        [home.appendingPathComponent(".local/bin/claude"), URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
         URL(fileURLWithPath: "/usr/local/bin/claude")]
    }

    /// The same desktop check a launch makes, whatever folder the account uses, including an organization changed under the same account.
    public static func confirmDesktop(_ identity: CLIIdentity, profile: String, home: URL) throws {
        try confirmDesktop(identity, profile: profile, home: home, version: installedVersion)
    }

    static func confirmDesktop(_ identity: CLIIdentity, profile: String, home: URL, version: () throws -> String) throws {
        _ = try desktop(home: home, profile: profile, identity: identity, version: version)
    }

    public static func contents(binding: CLIBinding, profile: String, home: URL) throws -> String {
        try contents(binding: binding, profile: profile, home: home, version: installedVersion)
    }

    static func contents(binding: CLIBinding, profile: String, home: URL, version: () throws -> String) throws -> String {
        let target = try Target(binding, home: home)
        let observed = try desktop(home: home, profile: profile, identity: target.identity, version: version)
        return try Selection(schema: 3, generation: UUID(), scope: .subscription, target: target, desktop: observed,
                             modeRevision: observed.modeRevision).published(home: home)
    }

    public static func apiContents(home: URL) throws -> String {
        let mode = DesktopModeInspector.evidence(support: support(home))
        guard mode.scope == .api, let modeSignature = mode.modeSignature else { throw desktopError }
        return try Selection(schema: 3, generation: UUID(), scope: .api, target: nil, desktop: nil,
                             modeRevision: modeSignature).published(home: home)
    }
}
