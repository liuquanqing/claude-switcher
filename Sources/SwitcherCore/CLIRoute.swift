import Foundation
import CryptoKit
import Darwin

/// Each account's CLI login lives in exactly one directory. Switching accounts only changes which
/// directory new `claude` processes use; no OAuth credential is ever copied, backed up or moved.
/// Refresh credentials rotate on use, so any second copy would be invalidated by the first refresh.
public enum CLIRoute {
    /// Sentinel written to `current-cli-dir` when route validation or preparation fails so the
    /// PATH shim rejects launches (`rc=78`) instead of falling back to a stale or default directory.
    public static let invalidRouteSentinel = "INVALID"
    public static let statusFilename = "current-cli-route-status.json"
    public static let reasonFilename = "current-cli-dir-reason"
    static let managedSettingsMarkerName = ".claude-switcher-managed-settings.sha256"
    static let managedLinksMarkerName = ".claude-switcher-managed-links.json"

    /// Structured diagnostic receipt written alongside `current-cli-dir` so operators and the
    /// PATH routing shim can immediately see WHO paused routing and WHY (non-secret metadata only).
    public struct RouteStatus: Codable, Equatable, Sendable {
        public enum State: String, Codable, Equatable, Sendable {
            case active
            case invalid
            case suspended
        }

        public let state: State
        public let reason: String?
        public let directory: String?
        public let expectedAccountID: String?
        public let expectedOrganizationID: String?
        public let expectedEmail: String?
        public let observedAccountID: String?
        public let observedOrganizationID: String?
        public let observedEmail: String?
        public let writerPID: Int32
        public let writerApp: String?
        public let updatedAt: String

        public init(state: State, reason: String? = nil, directory: String? = nil,
                    expected: CLIIdentity? = nil, observed: CLIIdentity? = nil,
                    writerPID: Int32 = ProcessInfo.processInfo.processIdentifier,
                    writerApp: String? = Bundle.main.bundleIdentifier,
                    updatedAt: Date = Date()) {
            self.state = state
            self.reason = reason
            self.directory = directory
            self.expectedAccountID = expected?.accountID
            self.expectedOrganizationID = expected?.organizationID
            self.expectedEmail = expected?.email
            self.observedAccountID = observed?.accountID
            self.observedOrganizationID = observed?.organizationID
            self.observedEmail = observed?.email
            self.writerPID = writerPID
            self.writerApp = writerApp
            self.updatedAt = ISO8601DateFormatter().string(from: updatedAt)
        }

        public func semanticallyEqual(to other: RouteStatus) -> Bool {
            state == other.state
                && reason == other.reason
                && directory == other.directory
                && expectedAccountID == other.expectedAccountID
                && expectedOrganizationID == other.expectedOrganizationID
                && expectedEmail == other.expectedEmail
                && observedAccountID == other.observedAccountID
                && observedOrganizationID == other.observedOrganizationID
                && observedEmail == other.observedEmail
                && writerPID == other.writerPID
                && writerApp == other.writerApp
        }

        /// Single sanitized plain-text line read by the POSIX `/bin/sh` shim on `rc=78`.
        /// Strips all ASCII C0 (`0x00...0x1F`, `0x7F`) and Unicode C1 (`U+0080...U+009F`) control characters.
        public static func singleLineReason(for status: RouteStatus) -> String? {
            guard status.state != .active else { return nil }
            let raw = status.reason ?? "当前 CLI 路由已暂停"
            let sanitizedScalars = raw.unicodeScalars.map { scalar -> UnicodeScalar in
                if scalar.value < 0x20 || scalar.value == 0x7F || (scalar.value >= 0x80 && scalar.value <= 0x9F) {
                    return UnicodeScalar(0x20)!
                }
                return scalar
            }
            let sanitized = String(String.UnicodeScalarView(sanitizedScalars))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bounded = sanitized.count > 240 ? String(sanitized.prefix(240)) + "…" : sanitized
            let appLabel = (status.writerApp ?? "ClaudeSwitcher").unicodeScalars
                .filter { $0.value >= 0x20 && $0.value != 0x7F && !($0.value >= 0x80 && $0.value <= 0x9F) }
                .map(Character.init)
            let safeApp = String(appLabel).isEmpty ? "ClaudeSwitcher" : String(appLabel)
            return "\(bounded) [writer=\(safeApp) pid=\(status.writerPID)]"
        }
    }

    /// Detailed conflict reason when `resolveDetailed(...)` refuses to publish a route.
    public enum ResolutionFailure: Error, LocalizedError, Equatable, Sendable {
        case identityConflict(directory: URL, expected: CLIIdentity, observed: CLIIdentity)
        case unreadableMetadata(directory: URL)

        public var directory: URL {
            switch self {
            case .identityConflict(let directory, _, _), .unreadableMetadata(let directory):
                return directory
            }
        }

        public var expectedIdentity: CLIIdentity? {
            if case .identityConflict(_, let expected, _) = self { return expected }
            return nil
        }

        public var observedIdentity: CLIIdentity? {
            if case .identityConflict(_, _, let observed) = self { return observed }
            return nil
        }

        public var errorDescription: String? {
            switch self {
            case .identityConflict(let directory, let expected, let observed):
                let dirLabel = directory.lastPathComponent == ".claude" ? "~/.claude" : directory.lastPathComponent
                let sameAccountDiffOrg = expected.accountID != nil
                    && expected.accountID == observed.accountID
                    && expected.organizationID != observed.organizationID
                if sameAccountDiffOrg {
                    let expectedOrg = expected.organizationID ?? "unknown"
                    let observedOrg = observed.organizationID ?? "unknown"
                    return "目录 \(dirLabel) 内的 .claude.json 组织为 \(observedOrg)，与当前桌面组织 \(expectedOrg) 不一致，已暂停 CLI 路由。"
                }
                let expectedLabel = expected.email ?? expected.accountID ?? "unknown"
                let observedLabel = observed.email ?? observed.accountID ?? "unknown"
                return "目录 \(dirLabel) 内的 .claude.json 登录为 \(observedLabel)，与当前桌面账号 \(expectedLabel) 不一致，已暂停 CLI 路由。"
            case .unreadableMetadata(let directory):
                let dirLabel = directory.lastPathComponent == ".claude" ? "~/.claude" : directory.lastPathComponent
                return "目录 \(dirLabel) 内的 .claude.json 无法解析，已暂停 CLI 路由。"
            }
        }
    }

    /// Detailed resolution outcome carrying the locally observed identity (if present) alongside
    /// the resolved route so diagnostic receipts stay truthful when metadata is absent.
    public struct DetailedResolution: Equatable, Sendable {
        public let resolution: Resolution
        public let observedIdentity: CLIIdentity?
        public init(resolution: Resolution, observedIdentity: CLIIdentity?) {
            self.resolution = resolution
            self.observedIdentity = observedIdentity
        }
    }

    /// Reads an existing `0600` user-owned regular file via `openat(O_NOFOLLOW | O_NONBLOCK)` with a strict size cap.
    /// Returns `nil` if absent, symlinked, FIFO/special, wrong mode/owner, or oversized so dedup never blocks or preserves unsafe files.
    private static func readVerifiedPrivateFileAt(dirFD: Int32, name: String, maxBytes: Int) -> Data? {
        let fd = Darwin.openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (info.st_mode & 0o777) == 0o600,
              info.st_size >= 0,
              info.st_size <= off_t(maxBytes) else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.read(upToCount: maxBytes + 1).flatMap { $0.count <= maxBytes ? $0 : nil }
    }

    /// Writes `current-cli-route-status.json` (0600) and maintains `current-cli-dir-reason` (0600
    /// single-line summary while paused/invalid, removed when active). Uses a pinned directory fd
    /// and verifies type/owner/0600/size before skipping rewrites so dedup never preserves symlinks
    /// or loose-permission files.
    public static func writeStatus(_ status: RouteStatus, in supportDirectory: URL) throws {
        let dirFD = try openOrCreatePrivateDirectory(path: supportDirectory.standardizedFileURL.path,
                                                     label: "Switcher 数据目录")
        defer { Darwin.close(dirFD) }

        let existing: RouteStatus? = readVerifiedPrivateFileAt(dirFD: dirFD, name: statusFilename, maxBytes: 16_384)
            .flatMap { try? JSONDecoder().decode(RouteStatus.self, from: $0) }
        let expectedReason = RouteStatus.singleLineReason(for: status)
        let currentReason = readVerifiedPrivateFileAt(dirFD: dirFD, name: reasonFilename, maxBytes: 4_096)
            .flatMap { String(data: $0, encoding: .utf8) }

        if let existing, existing.semanticallyEqual(to: status) {
            if let expectedReason {
                if currentReason != expectedReason {
                    try writePrivateFileAt(dirFD: dirFD, name: reasonFilename, data: Data(expectedReason.utf8))
                }
            } else {
                try unlinkRegularOrSymlinkAt(dirFD: dirFD, name: reasonFilename, label: "CLI 路由原因文件")
            }
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(status)
        try writePrivateFileAt(dirFD: dirFD, name: statusFilename, data: data)

        if let expectedReason {
            try writePrivateFileAt(dirFD: dirFD, name: reasonFilename, data: Data(expectedReason.utf8))
        } else {
            try unlinkRegularOrSymlinkAt(dirFD: dirFD, name: reasonFilename, label: "CLI 路由原因文件")
        }
    }

    private static func unlinkRegularOrSymlinkAt(dirFD: Int32, name: String, label: String) throws {
        var info = stat()
        if Darwin.fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw SafetyError("无法检查\(label)状态。")
        }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFLNK else {
            throw SafetyError("\(label)不是普通文件，无法清理。")
        }
        if Darwin.unlinkat(dirFD, name, 0) != 0 && errno != ENOENT {
            throw SafetyError("无法清理\(label)。")
        }
    }

    public struct Resolution: Equatable, Sendable {
        public let choice: CLIBindingChoice
        public let directory: URL
        public init(choice: CLIBindingChoice, directory: URL) { self.choice = choice; self.directory = directory }
        /// Exact text written to the route file read by the shell shim.
        public var fileContents: String { directory.standardizedFileURL.path }
    }

    /// Distinguishes an absent/logged-out document from a confirmed identity or an unreadable/corrupt document.
    public enum ObservedMetadata: Equatable, Sendable {
        case missing
        case identity(CLIIdentity)
        case unreadable

        public static func read(from url: URL) -> ObservedMetadata {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return .missing
            } catch {
                return .unreadable
            }
            let field: Data?
            do {
                field = try CLIJSON.field(data, key: "oauthAccount")
            } catch {
                return .unreadable
            }
            guard let field else { return .missing }
            guard let parsed = try? CLIIdentity.metadata(field), parsed.isComplete else {
                return .unreadable
            }
            return .identity(parsed)
        }
    }

    /// Allowlisted items for the same user across
    /// isolated CLI directories. Personal mode excludes history, plugins and settings.
    /// Account-scoped files (`.claude.json`, `.credentials.json`, backups, caches, telemetry)
    /// are never part of this enum.
    public enum SharedEntry: String, CaseIterable, Codable, Hashable, Sendable {
        case claudeMD
        case rules
        case skills
        case commandsAndAgents
        case projects
        case history
        case fileHistory
        case plugins
        case sessions
        case keybindings
        case settings
        case sessionEnv

        public var isHighRisk: Bool { self == .sessionEnv }
        public var requiresSettingsAuthCheck: Bool { self == .settings }

        public var filenames: [String] {
            switch self {
            case .claudeMD: return ["CLAUDE.md"]
            case .rules: return ["rules"]
            case .skills: return ["skills"]
            case .commandsAndAgents: return ["commands", "agents"]
            case .projects: return ["projects"]
            case .history: return ["history.jsonl", "paste-cache"]
            case .fileHistory: return ["file-history"]
            case .plugins: return ["plugins"]
            case .sessions: return ["sessions"]
            case .keybindings: return ["keybindings.json"]
            case .settings: return ["settings.json"]
            case .sessionEnv: return ["session-env"]
            }
        }

        static func expectsRegularFile(_ filename: String) -> Bool {
            ["CLAUDE.md", "settings.json", "history.jsonl", "keybindings.json"].contains(filename)
        }
    }

    public struct SharePreferences: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var entries: Set<SharedEntry>
        public static let disabled = SharePreferences(enabled: false, entries: [])
        public static let personal = SharePreferences(enabled: true, entries: [.skills, .claudeMD, .rules, .commandsAndAgents])
        // Read errors must not become a request to revoke links.
        public fileprivate(set) var unavailable = false

        public init(enabled: Bool = false, entries: Set<SharedEntry> = []) {
            self.enabled = enabled
            self.entries = entries
        }

        private enum CodingKeys: String, CodingKey { case enabled, entries }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decode(Bool.self, forKey: .enabled)
            entries = try c.decode(Set<SharedEntry>.self, forKey: .entries)
        }

        public var activeFilenames: [String] {
            guard enabled else { return [] }
            return SharedEntry.allCases.filter { entries.contains($0) }.flatMap(\.filenames)
        }
    }

    public struct SharePreferencesRepository: Sendable {
        public let file: URL
        public init(file: URL) { self.file = file }

        public func load() -> SharePreferences {
            do {
                guard let data = try CLIPrivateFile.readDocument(file) else { return .personal }
                let prefs = try JSONDecoder().decode(SharePreferences.self, from: data)
                // 1.3.12 allowed enabled + no selected items. Preserve explicit opt-outs.
                return prefs.enabled && prefs.entries.isEmpty ? .personal : prefs
            } catch {
                var unreadable = SharePreferences.disabled
                unreadable.unavailable = true
                return unreadable
            }
        }

        public func save(_ preferences: SharePreferences) throws {
            guard !preferences.unavailable, !preferences.enabled || !preferences.entries.isEmpty else {
                throw SafetyError("请先选择要共享的资料。")
            }
            let data = try JSONEncoder().encode(preferences)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try CLIPrivateFile.write(data, to: file)
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Opens an existing directory with `O_NOFOLLOW | O_DIRECTORY` and validates ownership + `0700`.
    static func openExistingPrivateDirectory(path: String, label: String) throws -> Int32? {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP || errno == ENOTDIR {
                throw SafetyError("\(label)不是普通目录，未打开或修改目录。")
            }
            throw SafetyError("\(label)无法打开，未修改目录。")
        }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            Darwin.close(fd)
            throw SafetyError("\(label)无法读取状态，未修改目录。")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            throw SafetyError("\(label)不是普通目录，未打开或修改目录。")
        }
        guard info.st_uid == getuid() else {
            Darwin.close(fd)
            throw SafetyError("\(label)不归当前用户所有，未打开或修改目录。")
        }
        guard (info.st_mode & 0o777) == 0o700 else {
            Darwin.close(fd)
            throw SafetyError("\(label)权限不是 700，未打开或修改目录。")
        }
        return fd
    }

    private static func openOrCreatePrivateDirectory(path: String, label: String) throws -> Int32 {
        if let fd = try openExistingPrivateDirectory(path: path, label: label) { return fd }
        if Darwin.mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw SafetyError("无法创建\(label)。")
        }
        guard let fd = try openExistingPrivateDirectory(path: path, label: label) else {
            // If mkdir was masked by a looser umask, fail closed if already loose; otherwise tighten only newly created dir
            let rawFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard rawFD >= 0 else { throw SafetyError("\(label)校验未通过。") }
            defer { Darwin.close(rawFD) }
            var info = stat()
            guard Darwin.fstat(rawFD, &info) == 0, info.st_uid == getuid() else {
                throw SafetyError("\(label)校验未通过。")
            }
            guard Darwin.fchmod(rawFD, 0o700) == 0 else {
                throw SafetyError("\(label)无法设置 700 权限。")
            }
            guard let verified = try openExistingPrivateDirectory(path: path, label: label) else {
                throw SafetyError("\(label)校验未通过。")
            }
            return verified
        }
        return fd
    }

    static func openExistingPrivateChild(parentFD: Int32, name: String, label: String) throws -> Int32? {
        let fd = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP || errno == ENOTDIR {
                throw SafetyError("\(label)不是普通目录，未打开或修改目录。")
            }
            throw SafetyError("\(label)无法打开，未修改目录。")
        }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            Darwin.close(fd)
            throw SafetyError("\(label)无法读取状态，未修改目录。")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              (info.st_mode & 0o777) == 0o700 else {
            Darwin.close(fd)
            throw SafetyError("\(label)属主或 700 权限校验未通过，未打开或修改目录。")
        }
        return fd
    }

    private static func openOrCreatePrivateChild(parentFD: Int32, name: String, label: String) throws -> Int32 {
        if let fd = try openExistingPrivateChild(parentFD: parentFD, name: name, label: label) { return fd }
        if Darwin.mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST {
            throw SafetyError("无法创建\(label)。")
        }
        let createdFD = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard createdFD >= 0 else { throw SafetyError("\(label)校验未通过。") }
        var info = stat()
        guard Darwin.fstat(createdFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid() else {
            Darwin.close(createdFD)
            throw SafetyError("\(label)校验未通过。")
        }
        if (info.st_mode & 0o777) != 0o700 {
            // Only tighten right after our own mkdirat; existing loose dirs were rejected above.
            guard Darwin.fchmod(createdFD, 0o700) == 0 else {
                Darwin.close(createdFD)
                throw SafetyError("\(label)权限不是 700，未打开或修改目录。")
            }
        }
        return createdFD
    }

    static func readlinkAt(dirFD: Int32, name: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = Darwin.readlinkat(dirFD, name, &buffer, Int(PATH_MAX))
        guard length >= 0 else { return nil }
        buffer[length] = 0
        return String(cString: buffer)
    }

    static func readFileAt(dirFD: Int32, name: String) -> Data? {
        let fd = Darwin.openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.readToEnd()
    }

    private static func loadManagedLinks(dirFD: Int32) -> Set<String> {
        guard let data = readFileAt(dirFD: dirFD, name: managedLinksMarkerName),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }

    private static func saveManagedLinks(_ links: Set<String>, dirFD: Int32) throws {
        if links.isEmpty {
            if Darwin.unlinkat(dirFD, managedLinksMarkerName, 0) != 0 && errno != ENOENT {
                throw SafetyError("无法清理共享链接记录文件。")
            }
            return
        }
        let data = try JSONEncoder().encode(links.sorted())
        try writePrivateFileAt(dirFD: dirFD, name: managedLinksMarkerName, data: data)
    }

    /// Removes a symlink via `unlinkat` ONLY when it is explicitly owned by Switcher
    /// (recorded in `.claude-switcher-managed-links.json`) AND still points to `expectedSource`.
    /// Never deletes pre-existing user/external symlinks that Switcher did not create or adopt.
    private static func removeManagedSymlink(dirFD: Int32, name: String, expectedSource: URL,
                                             managedLinks: inout Set<String>) throws {
        guard managedLinks.contains(name) else { return }
        var info = stat()
        guard Darwin.fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { managedLinks.remove(name); return }
            throw SafetyError("无法检查已共享链接 \(name)。")
        }
        guard (info.st_mode & S_IFMT) == S_IFLNK,
              let target = readlinkAt(dirFD: dirFD, name: name),
              target == expectedSource.path else {
            managedLinks.remove(name)
            return
        }
        if Darwin.unlinkat(dirFD, name, 0) != 0 && errno != ENOENT {
            throw SafetyError("无法撤销共享链接 \(name)。")
        }
        managedLinks.remove(name)
    }

    private static func loadManagedSettingsHashes(dirFD: Int32) -> Set<String> {
        guard let markerData = readFileAt(dirFD: dirFD, name: managedSettingsMarkerName) else { return [] }
        if let list = try? JSONDecoder().decode([String].self, from: markerData) {
            return Set(list.filter { !$0.isEmpty })
        }
        if let single = String(data: markerData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !single.isEmpty {
            return [single]
        }
        return []
    }

    private static func saveManagedSettingsHashes(_ hashes: [String], dirFD: Int32) throws {
        let unique = Array(Set(hashes.filter { !$0.isEmpty })).sorted()
        let data = try JSONEncoder().encode(unique)
        try writePrivateFileAt(dirFD: dirFD, name: managedSettingsMarkerName, data: data)
    }

    /// Removes a Switcher-managed verified `settings.json` snapshot (or Switcher-owned legacy symlink),
    /// only when its contents match one of the recorded sha256 hashes (preserving user edits).
    private static func removeManagedSettings(dirFD: Int32, expectedSource: URL,
                                              managedLinks: inout Set<String>) throws {
        try removeManagedSymlink(dirFD: dirFD, name: "settings.json", expectedSource: expectedSource,
                                 managedLinks: &managedLinks)
        let allowedHashes = loadManagedSettingsHashes(dirFD: dirFD)
        guard !allowedHashes.isEmpty else { return }
        if let currentSettings = readFileAt(dirFD: dirFD, name: "settings.json") {
            if allowedHashes.contains(sha256Hex(currentSettings)) {
                if Darwin.unlinkat(dirFD, "settings.json", 0) != 0 && errno != ENOENT {
                    throw SafetyError("无法撤销共享快照 settings.json。")
                }
            }
        }
        if Darwin.unlinkat(dirFD, managedSettingsMarkerName, 0) != 0 && errno != ENOENT {
            throw SafetyError("无法清理 settings.json 共享标记。")
        }
    }

    /// A point-in-time inventory of links, separate from the policy for future directories.
    /// Only report allowlisted filenames and counts, never account paths or file contents.
    public struct SharedLinks: Equatable, Sendable {
        public var existing: [String: Int] = [:]
        public var managed: [String: Int] = [:]
        public var incomplete = false
        public init() {}
    }

    public static func sharedLinks(home: URL) -> SharedLinks {
        var result = SharedLinks()
        let root = home.appendingPathComponent(".claude-switcher-cli", isDirectory: true).standardizedFileURL
        let source = home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
        do {
            guard let rootFD = try openExistingPrivateDirectory(path: root.path, label: "CLI 根目录") else { return result }
            defer { Darwin.close(rootFD) }
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            let files = SharedEntry.allCases.flatMap(\.filenames)
            for name in names where !name.hasPrefix(".") {
                var info = stat()
                guard Darwin.fstatat(rootFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    result.incomplete = true
                    continue
                }
                guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
                guard let fd = try? openExistingPrivateChild(parentFD: rootFD, name: name, label: "CLI 隔离目录") else {
                    result.incomplete = true
                    continue
                }
                defer { Darwin.close(fd) }
                let managed = loadManagedLinks(dirFD: fd)
                for file in files {
                    guard Darwin.fstatat(fd, file, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno != ENOENT { result.incomplete = true }
                        continue
                    }
                    guard (info.st_mode & S_IFMT) == S_IFLNK else { continue }
                    guard let dest = readlinkAt(dirFD: fd, name: file) else {
                        result.incomplete = true
                        continue
                    }
                    let expected = source.appendingPathComponent(file).path
                    // Count direct links only. Do not traverse arbitrary user-supplied targets.
                    guard dest == expected || dest == "../../.claude/" + file else { continue }
                    guard FileManager.default.fileExists(atPath: expected) else {
                        result.incomplete = true
                        continue
                    }
                    if managed.contains(file) && dest == expected {
                        result.managed[file, default: 0] += 1
                    } else {
                        result.existing[file, default: 0] += 1
                    }
                }
            }
        } catch { result.incomplete = true }
        return result
    }

    public static func hasPreexistingSharedSymlinks(home: URL) -> Bool {
        !sharedLinks(home: home).existing.isEmpty
    }

    /// Atomically writes a `0600` regular file inside `dirFD` using `O_CREAT | O_EXCL | O_NOFOLLOW` + `renameat`.
    static func writePrivateFileAt(dirFD: Int32, name: String, data: Data) throws {
        let tempName = ".\(name).tmp.\(UUID().uuidString)"
        let fd = Darwin.openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SafetyError("无法创建临时文件 \(name)。") }
        var writeFailed = false
        if Darwin.fchmod(fd, 0o600) != 0 { writeFailed = true }
        if !writeFailed {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 { writeFailed = true; break }
                    written += n
                }
            }
        }
        Darwin.close(fd)
        if writeFailed {
            _ = Darwin.unlinkat(dirFD, tempName, 0)
            throw SafetyError("无法写入 \(name)。")
        }
        if Darwin.renameat(dirFD, tempName, dirFD, name) != 0 {
            _ = Darwin.unlinkat(dirFD, tempName, 0)
            throw SafetyError("无法原子更新 \(name)。")
        }
    }

    /// Reconciles sharing across EVERY existing isolated directory under `~/.claude-switcher-cli`.
    /// Continues across all directories even if one fails so revoking sharing never leaves later
    /// accounts with stale links, then rethrows the first encountered error.
    public static func syncAllIsolatedDirectories(home: URL, sharing: SharePreferences) throws {
        let root = home.appendingPathComponent(".claude-switcher-cli", isDirectory: true).standardizedFileURL
        guard let rootFD = try openExistingPrivateDirectory(path: root.path, label: "CLI 根目录") else { return }
        defer { Darwin.close(rootFD) }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            throw SafetyError("无法读取 CLI 根目录列表。")
        }
        var firstError: Error?
        for name in entries.sorted() where !name.isEmpty && name != "." && name != ".." && !name.hasPrefix(".") {
            var info = stat()
            guard Darwin.fstatat(rootFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            let directory = root.appendingPathComponent(name, isDirectory: true)
            do {
                try prepareIsolatedDirectory(directory, home: home, sharing: sharing)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    /// Creates an isolated CLI directory (if missing) under `~/.claude-switcher-cli/<name>` with
    /// `0700` permissions, enforces owner + `0700` on existing root and target directories via pinned
    /// directory file descriptors, and applies ONLY explicitly enabled `sharing` entries from `~/.claude`.
    /// - Default (`SharePreferences.disabled`) creates ZERO symlinks and revokes any previously
    ///   Switcher-managed symlinks / snapshots without touching real files or user-created symlinks.
    /// - `settings.json` is NEVER linked as a live mutable symlink; when enabled and verified free of
    ///   auth/endpoint/provider fields, it is synced as a verified `0600` snapshot copy so post-check
    ///   edits to `~/.claude/settings.json` can never silently hijack authentication.
    public static func prepareIsolatedDirectory(_ directory: URL, home: URL,
                                                sharing: SharePreferences = .disabled) throws {
        let root = home.appendingPathComponent(".claude-switcher-cli", isDirectory: true).standardizedFileURL
        let target = directory.standardizedFileURL
        let defaultDirectory = home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
        let name = target.lastPathComponent
        guard target.isFileURL,
              target.deletingLastPathComponent().path == root.path,
              !name.isEmpty, name != ".", name != "..",
              target.path != defaultDirectory.path else {
            throw SafetyError("CLI 关联目录无法确认，未创建或修改目录。")
        }

        let rootFD = try openOrCreatePrivateDirectory(path: root.path, label: "CLI 根目录")
        defer { Darwin.close(rootFD) }
        let targetFD = try openOrCreatePrivateChild(parentFD: rootFD, name: name, label: "CLI 隔离目录")
        defer { Darwin.close(targetFD) }

        let activeSet = Set(sharing.activeFilenames)
        let allKnownFilenames = SharedEntry.allCases.flatMap(\.filenames)
        var managedLinks = loadManagedLinks(dirFD: targetFD)
        let initialManagedLinks = managedLinks
        defer {
            if managedLinks != initialManagedLinks {
                try? saveManagedLinks(managedLinks, dirFD: targetFD)
            }
        }

        // Revoke ONLY Switcher-owned symlinks / settings snapshots for entries that are no longer enabled.
        for filename in allKnownFilenames where !sharing.unavailable && !activeSet.contains(filename) {
            let expectedSource = defaultDirectory.appendingPathComponent(filename)
            if filename == "settings.json" {
                try removeManagedSettings(dirFD: targetFD, expectedSource: expectedSource, managedLinks: &managedLinks)
            } else {
                try removeManagedSymlink(dirFD: targetFD, name: filename, expectedSource: expectedSource,
                                         managedLinks: &managedLinks)
            }
        }

        // Guard against any pre-existing unmanaged `settings.json` symlink (absolute OR relative)
        // resolving to an auth-overridden `~/.claude/settings.json`: never silently delete the
        // user's symlink, but refuse publishing the route.
        let settingsSourceURL = defaultDirectory.appendingPathComponent("settings.json")
        var existingSettingsInfo = stat()
        if Darwin.fstatat(targetFD, "settings.json", &existingSettingsInfo, AT_SYMLINK_NOFOLLOW) == 0,
           (existingSettingsInfo.st_mode & S_IFMT) == S_IFLNK {
            let linkURL = target.appendingPathComponent("settings.json")
            if linkURL.resolvingSymlinksInPath().path == settingsSourceURL.resolvingSymlinksInPath().path,
               let blockReason = AuthenticationConfiguration.settingsShareBlockReason(at: settingsSourceURL) {
                throw SafetyError(blockReason)
            }
        }

        guard !sharing.unavailable else { return }
        // Never link the entire skills tree: it also contains each account's cloud downloads.
        if activeSet.contains("skills") {
            // Optional skill inventory errors are shown in Terminal Environment. They must not
            // invalidate a verified login or bypass the remaining settings checks below.
            try? syncAccountSkills(home: home, targetFD: targetFD, enabled: true)
        } else {
            try syncAccountSkills(home: home, targetFD: targetFD, enabled: false)
        }
        guard !activeSet.isEmpty else {
            if managedLinks != initialManagedLinks {
                try saveManagedLinks(managedLinks, dirFD: targetFD)
            }
            return
        }

        // Open `~/.claude` with O_NOFOLLOW | O_DIRECTORY and verify owner.
        let defaultFD = Darwin.open(defaultDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if defaultFD < 0 {
            if errno == ENOENT { return }
            throw SafetyError("默认 ~/.claude 目录不是当前用户的普通目录，未建立共享链接。")
        }
        defer { Darwin.close(defaultFD) }
        var defaultInfo = stat()
        guard Darwin.fstat(defaultFD, &defaultInfo) == 0,
              (defaultInfo.st_mode & S_IFMT) == S_IFDIR,
              defaultInfo.st_uid == getuid() else {
            throw SafetyError("默认 ~/.claude 目录不是当前用户的普通目录，未建立共享链接。")
        }

        // Handle `settings.json` as a verified `0600` snapshot (never a live mutable symlink).
        // Read & validate BEFORE touching destination; write dual-hash marker BEFORE atomic `renameat`
        // so there is zero missing-file window and revocation never loses ownership on crash.
        if activeSet.contains("settings.json") {
            let srcFD = Darwin.openat(defaultFD, "settings.json", O_RDONLY | O_NOFOLLOW)
            if srcFD >= 0 {
                defer { Darwin.close(srcFD) }
                var srcInfo = stat()
                guard Darwin.fstat(srcFD, &srcInfo) == 0, (srcInfo.st_mode & S_IFMT) == S_IFREG else {
                    try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSourceURL, managedLinks: &managedLinks)
                    throw SafetyError("共享来源 settings.json 不是普通文件，已拒绝共享。")
                }
                let handle = FileHandle(fileDescriptor: srcFD, closeOnDealloc: false)
                guard let data = try? handle.readToEnd() else {
                    try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSourceURL, managedLinks: &managedLinks)
                    throw SafetyError("settings.json 无法读取，已拒绝共享。")
                }
                if let blockReason = AuthenticationConfiguration.settingsShareBlockReason(document: data) {
                    try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSourceURL, managedLinks: &managedLinks)
                    throw SafetyError(blockReason)
                }
                // Only create or atomically replace when destination is absent, a Switcher-owned symlink,
                // or a Switcher-owned snapshot (never overwrite user-authored local settings.json or custom symlinks).
                var destInfo = stat()
                let destExists = Darwin.fstatat(targetFD, "settings.json", &destInfo, AT_SYMLINK_NOFOLLOW) == 0
                let existingHashes = loadManagedSettingsHashes(dirFD: targetFD)
                let isManagedSymlink = destExists
                    && (destInfo.st_mode & S_IFMT) == S_IFLNK
                    && managedLinks.contains("settings.json")
                    && readlinkAt(dirFD: targetFD, name: "settings.json") == settingsSourceURL.path
                let isManagedSnapshot: Bool
                if destExists, (destInfo.st_mode & S_IFMT) == S_IFREG, !existingHashes.isEmpty,
                   let currentData = readFileAt(dirFD: targetFD, name: "settings.json"),
                   existingHashes.contains(sha256Hex(currentData)) {
                    isManagedSnapshot = true
                } else {
                    isManagedSnapshot = false
                }
                if !destExists || isManagedSymlink || isManagedSnapshot {
                    let newHash = sha256Hex(data)
                    // Record both prior and new hashes BEFORE atomic renameat replacement.
                    try saveManagedSettingsHashes(Array(existingHashes) + [newHash], dirFD: targetFD)
                    try writePrivateFileAt(dirFD: targetFD, name: "settings.json", data: data)
                    managedLinks.remove("settings.json")
                    try saveManagedSettingsHashes([newHash], dirFD: targetFD)
                }
            } else if errno != ENOENT {
                try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSourceURL, managedLinks: &managedLinks)
                throw SafetyError("共享来源 settings.json 不是普通文件或无法读取，已拒绝共享。")
            }
        }

        let resolvedHome = home.resolvingSymlinksInPath().path
        let resolvedRoot = root.resolvingSymlinksInPath().path
        let resolvedTarget = target.resolvingSymlinksInPath().path
        let forbiddenFilenames: Set<String> = [".claude.json", ".credentials.json", ".credentials.lock"]

        for filename in sharing.activeFilenames where filename != "settings.json" && filename != "skills" {
            let source = defaultDirectory.appendingPathComponent(filename)
            var sourceLstat = stat()
            guard Darwin.fstatat(defaultFD, filename, &sourceLstat, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw SafetyError("共享来源 \(filename) 无法读取状态，已拒绝链接。")
            }
            let rawType = sourceLstat.st_mode & S_IFMT
            if rawType == S_IFLNK {
                // Only `CLAUDE.md` is permitted to be a symlink inside `~/.claude` (common dotfiles layout).
                guard filename == "CLAUDE.md" else {
                    throw SafetyError("共享来源 \(filename) 不能是符号链接，已拒绝链接。")
                }
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                let resolvedSourceURL = source.resolvingSymlinksInPath()
                let resolvedSource = resolvedSourceURL.path
                var targetStat = stat()
                guard Darwin.lstat(resolvedSource, &targetStat) == 0,
                      (targetStat.st_mode & S_IFMT) == S_IFREG,
                      targetStat.st_uid == getuid() else {
                    throw SafetyError("共享来源 \(filename) 符号链接目标无效，已拒绝链接。")
                }
                let insideHome = resolvedSource == resolvedHome || resolvedSource.hasPrefix(resolvedHome + "/")
                let insideRoot = resolvedSource == resolvedRoot || resolvedSource.hasPrefix(resolvedRoot + "/")
                let touchesTarget = resolvedSource == resolvedTarget
                    || resolvedSource.hasPrefix(resolvedTarget + "/")
                    || resolvedTarget.hasPrefix(resolvedSource + "/")
                guard insideHome, !insideRoot, !touchesTarget,
                      !forbiddenFilenames.contains(resolvedSourceURL.lastPathComponent) else {
                    throw SafetyError("共享来源 \(filename) 超出安全边界，已拒绝链接。")
                }
            } else if SharedEntry.expectsRegularFile(filename) {
                guard rawType == S_IFREG, sourceLstat.st_uid == getuid() else {
                    throw SafetyError("共享来源 \(filename) 不是普通文件，已拒绝链接。")
                }
            } else {
                guard rawType == S_IFDIR, sourceLstat.st_uid == getuid() else {
                    throw SafetyError("共享来源 \(filename) 不是普通目录，已拒绝链接。")
                }
            }

            var destInfo = stat()
            if Darwin.fstatat(targetFD, filename, &destInfo, AT_SYMLINK_NOFOLLOW) == 0 {
                let destType = destInfo.st_mode & S_IFMT
                if destType == S_IFDIR {
                    // Atomic empty-directory removal bound to `targetFD`: fails safely with ENOTEMPTY
                    // if any file exists or races in.
                    guard Darwin.unlinkat(targetFD, filename, AT_REMOVEDIR) == 0 else { continue }
                } else {
                    // Existing symlink or regular file: preserve without overwriting.
                    continue
                }
            }
            if Darwin.symlinkat(source.path, targetFD, filename) != 0 {
                if errno == EEXIST { continue }
                throw SafetyError("无法为 \(filename) 建立共享链接。")
            }
            managedLinks.insert(filename)
        }
        if managedLinks != initialManagedLinks {
            try saveManagedLinks(managedLinks, dirFD: targetFD)
        }
    }

    /// Pure resolution from local, non-secret observations, returning both the resolved route and
    /// any locally observed identity (or a structured conflict reason when validation fails closed).
    public static func resolveDetailed(identity: CLIIdentity, binding: CLIBinding?, home: URL,
                                       keyedIsolated: URL, keyedExists: Bool,
                                       legacyIsolated: URL?, legacyExists: Bool,
                                       isolatedMetadata: ObservedMetadata,
                                       defaultMetadata: ObservedMetadata) -> Result<DetailedResolution, ResolutionFailure> {
        let defaultDirectory = home.appendingPathComponent(".claude", isDirectory: true)
        if let binding, binding.identity.samePrincipal(as: identity) {
            let targetDir = binding.choice == .defaultLogin ? defaultDirectory : binding.directory
            let observed = binding.choice == .defaultLogin ? defaultMetadata : isolatedMetadata
            switch observed {
            case .missing:
                return .success(DetailedResolution(resolution: Resolution(choice: binding.choice, directory: targetDir),
                                                   observedIdentity: nil))
            case .identity(let current) where current.samePrincipal(as: identity):
                return .success(DetailedResolution(resolution: Resolution(choice: binding.choice, directory: targetDir),
                                                   observedIdentity: current))
            case .identity(let current):
                return .failure(.identityConflict(directory: targetDir, expected: identity, observed: current))
            case .unreadable:
                return .failure(.unreadableMetadata(directory: targetDir))
            }
        }

        if keyedExists {
            switch isolatedMetadata {
            case .identity(let current) where current.samePrincipal(as: identity):
                return .success(DetailedResolution(resolution: Resolution(choice: .isolated, directory: keyedIsolated),
                                                   observedIdentity: current))
            case .identity(let current):
                return .failure(.identityConflict(directory: keyedIsolated, expected: identity, observed: current))
            case .unreadable:
                return .failure(.unreadableMetadata(directory: keyedIsolated))
            case .missing:
                break
            }
        } else if legacyExists, let legacyIsolated {
            if case .identity(let current) = isolatedMetadata, current.samePrincipal(as: identity) {
                return .success(DetailedResolution(resolution: Resolution(choice: .isolated, directory: legacyIsolated),
                                                   observedIdentity: current))
            }
        }

        switch defaultMetadata {
        case .identity(let current) where current.samePrincipal(as: identity):
            return .success(DetailedResolution(resolution: Resolution(choice: .defaultLogin, directory: defaultDirectory),
                                               observedIdentity: current))
        case .unreadable:
            return .failure(.unreadableMetadata(directory: defaultDirectory))
        case .missing, .identity:
            break
        }

        let reusableLegacy: URL? = (!keyedExists && legacyExists && isolatedMetadata == .missing) ? legacyIsolated : nil
        return .success(DetailedResolution(resolution: Resolution(choice: .isolated, directory: reusableLegacy ?? keyedIsolated),
                                           observedIdentity: nil))
    }

    /// Pure resolution from local, non-secret observations.
    /// Returns `nil` (fail closed) on identity conflict or unreadable metadata in a bound/keyed directory.
    public static func resolve(identity: CLIIdentity, binding: CLIBinding?, home: URL,
                               keyedIsolated: URL, keyedExists: Bool,
                               legacyIsolated: URL?, legacyExists: Bool,
                               isolatedMetadata: ObservedMetadata, defaultMetadata: ObservedMetadata) -> Resolution? {
        try? resolveDetailed(identity: identity, binding: binding, home: home,
                             keyedIsolated: keyedIsolated, keyedExists: keyedExists,
                             legacyIsolated: legacyIsolated, legacyExists: legacyExists,
                             isolatedMetadata: isolatedMetadata, defaultMetadata: defaultMetadata).get().resolution
    }

    /// Backward-compatible overload for callers passing optional `CLIIdentity?`.
    public static func resolve(identity: CLIIdentity, binding: CLIBinding?, home: URL,
                               keyedIsolated: URL, keyedExists: Bool,
                               legacyIsolated: URL?, legacyExists: Bool,
                               isolatedMetadata: CLIIdentity?, defaultMetadata: CLIIdentity?) -> Resolution? {
        let iso: ObservedMetadata = isolatedMetadata.map { $0.isComplete ? .identity($0) : .unreadable } ?? .missing
        let def: ObservedMetadata = defaultMetadata.map { $0.isComplete ? .identity($0) : .unreadable } ?? .missing
        return resolve(identity: identity, binding: binding, home: home,
                       keyedIsolated: keyedIsolated, keyedExists: keyedExists,
                       legacyIsolated: legacyIsolated, legacyExists: legacyExists,
                       isolatedMetadata: iso, defaultMetadata: def)
    }
}
