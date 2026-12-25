import Foundation
import CryptoKit
import Darwin

public struct AuthenticationConfiguration: Equatable, Sendable {
    public let otherAuthentication: Bool
    public let unsupportedStorage: Bool
    public let malformed: Bool
    public var fileCredentialsPresent = false
    public var customDirectory = false
    public var allowsSubscriptionMutation: Bool { !otherAuthentication && !unsupportedStorage && !malformed }
    public var explanation: String? {
        if malformed { return "默认 CLI 配置无法读取或解析，未修改订阅登录。" }
        if unsupportedStorage {
            if customDirectory { return "检测到自定义 CLI 配置目录；当前适配器只支持默认目录，登录来源未核验，未修改登录。" }
            return "默认 CLI 登录存储未适配，未核验或修改登录。"
        }
        if otherAuthentication { return "默认 CLI 配置含其他认证来源，可能覆盖订阅登录；请继续用原工具处理。" }
        return nil
    }
    /// Single source of truth for settings/env fields that alter authentication, credentials,
    /// provider routing, or execution environment. Shared by `inspect(...)` and shared-settings gating.
    public static let topLevelAuthKeys = [
        "apiKeyHelper",
        "primaryApiKey",
        "forceLoginMethod",
        "forceLoginOrgUUID",
        "awsAuthRefresh",
        "awsCredentialExport",
        "gcpAuthRefresh",
        "otelHeadersHelper",
    ]
    public static let envAuthPrefixes = ["ANTHROPIC_"]
    public static let envAuthKeys = [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_PROFILE",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
        "CLAUDE_CODE_OAUTH_SCOPES",
        "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
        "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR",
        "CLAUDE_ENV_FILE",
        "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST",
        "AWS_BEARER_TOKEN_BEDROCK",
        "CLAUDE_CODE_CLIENT_CERT",
        "CLAUDE_CODE_CLIENT_KEY",
        "CLAUDE_CODE_CLIENT_KEY_PASSPHRASE",
    ]
    public static let envAuthSwitches = [
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_CODE_USE_FOUNDRY",
        "CLAUDE_CODE_USE_MANTLE",
        "CLAUDE_CODE_USE_ANTHROPIC_AWS",
        "CLAUDE_CODE_SKIP_BEDROCK_AUTH",
        "CLAUDE_CODE_SKIP_VERTEX_AUTH",
        "CLAUDE_CODE_SKIP_FOUNDRY_AUTH",
    ]

    private static func isPresentScalar(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        return !String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isEnabledSwitch(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let bool = value as? Bool { return bool }
        let normalized = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty || ["0", "false", "no"].contains(normalized) { return false }
        return true
    }

    private static func matchesEnvAuthKey(_ key: String) -> Bool {
        envAuthKeys.contains(key) || envAuthPrefixes.contains { key.hasPrefix($0) }
    }

    /// Fail-closed check used before sharing `~/.claude/settings.json` across isolated accounts.
    /// Returns `nil` when safe to share; returns a secret-free reason naming the blocking key otherwise.
    public static func settingsShareBlockReason(document data: Data) -> String? {
        guard let object = try? CLIJSON.object(data) else {
            return "settings.json 格式无法解析，已拒绝共享。"
        }
        if let rawEnv = object["env"], !(rawEnv is [String: Any]) {
            return "settings.json 中的 env 字段格式异常，已拒绝共享。"
        }
        for key in topLevelAuthKeys {
            guard let raw = object[key], !(raw is NSNull) else { continue }
            guard let text = raw as? String else {
                return "settings.json 中的 \(key) 字段类型异常，已拒绝共享。"
            }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "settings.json 包含认证或登录覆盖字段 \(key)，已拒绝共享。"
            }
        }
        let env = object["env"] as? [String: Any] ?? [:]
        for key in env.keys.sorted() {
            let value = env[key]
            if value == nil || value is NSNull { continue }
            if key == "CLAUDE_CONFIG_DIR" {
                guard let text = value as? String else {
                    return "settings.json 中的 env.\(key) 字段类型异常，已拒绝共享。"
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "settings.json 包含目录覆盖字段 env.\(key)，已拒绝共享。"
                }
                continue
            }
            if envAuthSwitches.contains(key) {
                guard value is String || value is Bool || value is NSNumber else {
                    return "settings.json 中的 env.\(key) 字段类型异常，已拒绝共享。"
                }
                if isEnabledSwitch(value) {
                    return "settings.json 启用了第三方或认证开关 env.\(key)，已拒绝共享。"
                }
                continue
            }
            if matchesEnvAuthKey(key) {
                guard value is String || value is Bool || value is NSNumber else {
                    return "settings.json 中的 env.\(key) 字段类型异常，已拒绝共享。"
                }
                if isPresentScalar(value) {
                    return "settings.json 包含认证或端点字段 env.\(key)，已拒绝共享。"
                }
            }
        }
        return nil
    }

    public static func settingsShareBlockReason(at url: URL) -> String? {
        do {
            let data = try Data(contentsOf: url)
            return settingsShareBlockReason(document: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            return "settings.json 无法读取，已拒绝共享。"
        }
    }

    public static func inspect(environment: [String: String], documents: [Data],
                               fallbackPresent: Bool = false, unreadable: Bool = false) -> Self {
        var other = environment.contains { key, value in
            (matchesEnvAuthKey(key) && isPresentScalar(value))
                || (envAuthSwitches.contains(key) && isEnabledSwitch(value))
        }
        var custom = environment["CLAUDE_CONFIG_DIR"]?.isEmpty == false
        var bad = unreadable
        for document in documents {
            guard let object = try? CLIJSON.object(document) else { bad = true; continue }
            if let raw = object["env"], !(raw is [String: Any]) { bad = true }
            for key in topLevelAuthKeys {
                if let raw = object[key], !(raw is String), !(raw is NSNull) { bad = true }
            }
            let env = object["env"] as? [String: Any] ?? [:]
            for (key, value) in env {
                if value is NSNull { continue }
                if key == "CLAUDE_CONFIG_DIR" {
                    if let text = value as? String { custom = custom || !text.isEmpty }
                    else { bad = true }
                } else if envAuthSwitches.contains(key) {
                    if value is String || value is Bool || value is NSNumber {
                        other = other || isEnabledSwitch(value)
                    } else { bad = true }
                } else if matchesEnvAuthKey(key) {
                    if value is String || value is Bool || value is NSNumber {
                        other = other || isPresentScalar(value)
                    } else { bad = true }
                }
            }
            for key in topLevelAuthKeys {
                guard let value = (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty else { continue }
                if key == "forceLoginMethod" {
                    if value != "claudeai" { other = true }
                } else {
                    other = true
                }
            }
        }
        return Self(otherAuthentication: other, unsupportedStorage: custom, malformed: bad,
                    fileCredentialsPresent: fallbackPresent, customDirectory: custom)
    }
    public static let managedSettingsFile = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")

    /// Every settings file `read` consults, without duplicates.
    public static func settingsFiles(home: URL, cwd: URL, managedSettings: URL? = managedSettingsFile) -> [URL] {
        var paths = [home.appendingPathComponent(".claude/settings.json")]
        if let managedSettings { paths.append(managedSettings) }
        var directory = cwd.standardizedFileURL
        while true {
            paths.append(directory.appendingPathComponent(".claude/settings.json"))
            paths.append(directory.appendingPathComponent(".claude/settings.local.json"))
            if directory == home.standardizedFileURL || directory.path == "/" { break }
            directory.deleteLastPathComponent()
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0.path).inserted }
    }

    /// Returns classification only. No key, provider URL or settings contents are logged.
    public static func read(home: URL, cwd: URL, environment: [String: String],
                            managedSettings: URL? = managedSettingsFile) -> Self {
        var documents: [Data] = [], unreadable = false
        for path in settingsFiles(home: home, cwd: cwd, managedSettings: managedSettings) {
            do { documents.append(try Data(contentsOf: path)) }
            catch let e as CocoaError where e.code == .fileReadNoSuchFile { continue }
            catch { unreadable = true }
        }
        let fallback = home.appendingPathComponent(".claude/.credentials.json")
        let present: Bool
        do { _ = try fallback.resourceValues(forKeys: [.fileSizeKey]); present = true }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { present = false }
        catch { unreadable = true; present = true }
        return inspect(environment: environment, documents: documents, fallbackPresent: present, unreadable: unreadable)
    }
}

public struct DesktopModeEvidence: Equatable, Sendable {
    public let scope: DesktopProtectionScope
    public let revision: String?
    public let subscriptionModeMarker: String?
    /// Which mode files exist and the mode each selects. Preferences saved beside them do not count.
    public let modeSignature: String?
    /// The preferences file itself says which mode is selected.
    public let primaryNamesMode: Bool
    /// When the explicit 1p marker last changed; nil when that cannot be told, such as through a link.
    public let subscriptionModeSettledAt: Date?
    public init(scope: DesktopProtectionScope, revision: String?, subscriptionModeMarker: String? = nil,
                modeSignature: String? = nil, primaryNamesMode: Bool = false, subscriptionModeSettledAt: Date? = nil) {
        self.subscriptionModeSettledAt = subscriptionModeSettledAt
        self.primaryNamesMode = primaryNamesMode
        self.scope = scope; self.revision = revision; self.subscriptionModeMarker = subscriptionModeMarker
        self.modeSignature = modeSignature
    }
}

public enum DesktopModeInspector {
    /// Configuration-level classification, not a claim about an already running process.
    public static func classify(_ documents: [Data], unreadable: Bool = false) -> DesktopProtectionScope {
        guard !unreadable else { return .unknown }
        if documents.isEmpty { return .subscription }
        var modes = Set<String>()
        for data in documents {
            guard let object = try? CLIJSON.object(data) else { return .unknown }
            if let raw = object["deploymentMode"] {
                guard let mode = raw as? String, ["1p", "3p"].contains(mode) else { return .unknown }
                modes.insert(mode)
            } else { modes.insert("1p") }
        }
        guard modes.count == 1 else { return .unknown }
        return modes.first == "1p" ? .subscription : .api
    }
    private static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 || info.st_mode & S_IFMT == S_IFLNK
    }
    public static func read(support: URL) -> DesktopProtectionScope {
        evidence(support: support).scope
    }
    /// Bind a confirmed process to this generation of the mode configuration. Returning
    /// from API to 1p does not silently re-authorize an old process record.
    public static func evidence(support: URL) -> DesktopModeEvidence {
        var documents: [Data] = [], generations = Data()
        var primaryIsSubscription = false, primaryNamesMode = false, subscriptionMarker: String?, settledAt: Date?
        var modes: [String] = []
        for root in ["Claude", "Claude-3p"] {
            let path = support.appendingPathComponent(root + "/claude_desktop_config.json")
            do {
                let handle = try FileHandle(forReadingFrom: path)
                defer { try? handle.close() }
                var before = stat(), after = stat(), current = stat()
                guard fstat(handle.fileDescriptor, &before) == 0 else { return .init(scope: .unknown, revision: nil) }
                let data = try handle.readToEnd() ?? Data()
                let currentHandle = try FileHandle(forReadingFrom: path)
                defer { try? currentHandle.close() }
                guard fstat(handle.fileDescriptor, &after) == 0,
                      fstat(currentHandle.fileDescriptor, &current) == 0 else { return .init(scope: .unknown, revision: nil) }
                func generation(_ info: stat) -> String {
                    "\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
                }
                guard generation(before) == generation(after), generation(after) == generation(current) else {
                    return .init(scope: .unknown, revision: nil)
                }
                documents.append(data)
                modes.append(root + "=" + classify([data]).rawValue)
                var fileGeneration = Data((root + ":" + generation(after) + ":").utf8)
                fileGeneration.append(contentsOf: SHA256.hash(data: data))
                generations.append(fileGeneration)
                if let object = try? CLIJSON.object(data) {
                    if root == "Claude" {
                        primaryIsSubscription = classify([data]) == .subscription
                        primaryNamesMode = object["deploymentMode"] != nil
                    }
                    // The generation above follows a link to its target, so a redirected link would not show.
                    // A primary file without a mode keeps the rule every earlier guard already applies.
                    else if object["deploymentMode"] as? String == "1p", !(primaryNamesMode && isSymbolicLink(path)) {
                        subscriptionMarker = SHA256.hash(data: fileGeneration).map { String(format: "%02x", $0) }.joined()
                        if !isSymbolicLink(path), !isSymbolicLink(support.appendingPathComponent(root)) {
                            // The status-change time also moves when a file is renamed into place or its times are set.
                            settledAt = [after.st_mtimespec, after.st_ctimespec].map {
                                Date(timeIntervalSince1970: Double($0.tv_sec) + Double($0.tv_nsec) / 1_000_000_000)
                            }.max()
                        }
                    }
                }
            }
            catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile {
                generations.append(Data((root + ":absent;").utf8))
                modes.append(root + "=absent")
            }
            catch { return .init(scope: .unknown, revision: nil) }
        }
        let scope = classify(documents)
        let revision = scope == .unknown ? nil : SHA256.hash(data: generations).map { String(format: "%02x", $0) }.joined()
        // Desktop keeps saving preferences into the primary file, with or without an explicit
        // 1p in it (Desktop 20 writes one). That alone does not revoke consent: API mode needs
        // both files, so the complete generation of the explicit 1p marker, including inode
        // and timestamps, still detects a round trip.
        let explicit = scope == .subscription && primaryIsSubscription
        return .init(scope: scope, revision: revision,
                     subscriptionModeMarker: explicit ? subscriptionMarker : nil,
                     modeSignature: scope == .unknown ? nil : modes.joined(separator: ";"),
                     primaryNamesMode: primaryNamesMode,
                     subscriptionModeSettledAt: explicit ? settledAt : nil)
    }
}
