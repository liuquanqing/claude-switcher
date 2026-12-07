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
    static let managedSettingsMarkerName = ".claude-switcher-managed-settings.sha256"
    static let managedLinksMarkerName = ".claude-switcher-managed-links.json"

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

    /// Explicit opt-in entries that a single user may choose to share from `~/.claude` into
    /// isolated CLI directories. Default behavior is ZERO sharing (`SharePreferences.disabled`).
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
        public var migratedFromLegacy: Bool
        public var migrationNoticePending: Bool
        public static let disabled = SharePreferences(enabled: false, entries: [])

        public init(enabled: Bool = false, entries: Set<SharedEntry> = [],
                    migratedFromLegacy: Bool = false, migrationNoticePending: Bool = false) {
            self.enabled = enabled
            self.entries = entries
            self.migratedFromLegacy = migratedFromLegacy
            self.migrationNoticePending = migrationNoticePending
        }

        private enum CodingKeys: String, CodingKey {
            case enabled, entries, migratedFromLegacy, migrationNoticePending
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            entries = try c.decodeIfPresent(Set<SharedEntry>.self, forKey: .entries) ?? []
            migratedFromLegacy = try c.decodeIfPresent(Bool.self, forKey: .migratedFromLegacy) ?? false
            migrationNoticePending = try c.decodeIfPresent(Bool.self, forKey: .migrationNoticePending) ?? false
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
            guard let data = try? Data(contentsOf: file),
                  let prefs = try? JSONDecoder().decode(SharePreferences.self, from: data) else {
                return .disabled
            }
            return prefs
        }

        public func save(_ preferences: SharePreferences) throws {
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
    private static func openExistingPrivateDirectory(path: String, label: String) throws -> Int32? {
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

    private static func openExistingPrivateChild(parentFD: Int32, name: String, label: String) throws -> Int32? {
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

    private static func readlinkAt(dirFD: Int32, name: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = Darwin.readlinkat(dirFD, name, &buffer, Int(PATH_MAX))
        guard length >= 0 else { return nil }
        buffer[length] = 0
        return String(cString: buffer)
    }

    private static func readFileAt(dirFD: Int32, name: String) -> Data? {
        let fd = Darwin.openat(dirFD, name, O_RDONLY | O_NOFOLLOW)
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

    /// Removes a Switcher-managed verified `settings.json` snapshot (or Switcher-owned legacy symlink),
    /// only when its contents still match our recorded sha256 marker (preserving user edits).
    private static func removeManagedSettings(dirFD: Int32, expectedSource: URL,
                                              managedLinks: inout Set<String>) throws {
        try removeManagedSymlink(dirFD: dirFD, name: "settings.json", expectedSource: expectedSource,
                                 managedLinks: &managedLinks)
        guard let markerData = readFileAt(dirFD: dirFD, name: managedSettingsMarkerName),
              let expectedHash = String(data: markerData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expectedHash.isEmpty else { return }
        if let currentSettings = readFileAt(dirFD: dirFD, name: "settings.json") {
            if sha256Hex(currentSettings) == expectedHash {
                if Darwin.unlinkat(dirFD, "settings.json", 0) != 0 && errno != ENOENT {
                    throw SafetyError("无法撤销共享快照 settings.json。")
                }
            }
        }
        if Darwin.unlinkat(dirFD, managedSettingsMarkerName, 0) != 0 && errno != ENOENT {
            throw SafetyError("无法清理 settings.json 共享标记。")
        }
    }

    /// One-time upgrade migration: when `cli-sharing.json` does not exist yet, scans existing
    /// isolated directories under `~/.claude-switcher-cli` for pre-existing symlinks pointing to
    /// `~/.claude/<entry>`. If found, adopts them into `cli-sharing.json` (`enabled: true`,
    /// `migratedFromLegacy: true`, `migrationNoticePending: true`) and records their ownership in
    /// each directory's `.claude-switcher-managed-links.json` so upgrading never tears down
    /// pre-existing links, while later explicit disabling still revokes them cleanly.
    /// If `~/.claude/settings.json` fails auth checks, `.settings` is excluded from adoption and
    /// any pre-existing user `settings.json` symlink is left untouched for the user to inspect.
    public static func migrateLegacySharedSymlinksIfNeeded(home: URL, preferencesFile: URL) throws -> SharePreferences {
        let repo = SharePreferencesRepository(file: preferencesFile)
        if FileManager.default.fileExists(atPath: preferencesFile.path) {
            return repo.load()
        }
        let root = home.appendingPathComponent(".claude-switcher-cli", isDirectory: true).standardizedFileURL
        let defaultDirectory = home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
        guard let rootFD = try openExistingPrivateDirectory(path: root.path, label: "CLI 根目录") else {
            return .disabled
        }
        defer { Darwin.close(rootFD) }
        guard let dirNames = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return .disabled
        }

        let settingsAuthBlocked = AuthenticationConfiguration.settingsShareBlockReason(
            at: defaultDirectory.appendingPathComponent("settings.json")) != nil
        var detectedEntries = Set<SharedEntry>()
        var perDirAdopted: [(name: String, links: Set<String>)] = []

        for dirName in dirNames.sorted() where !dirName.isEmpty && dirName != "." && dirName != ".." && !dirName.hasPrefix(".") {
            guard let childFD = try? openExistingPrivateChild(parentFD: rootFD, name: dirName, label: "CLI 隔离目录") else {
                continue
            }
            defer { Darwin.close(childFD) }
            var adopted = loadManagedLinks(dirFD: childFD)
            var foundInDir = false
            for entry in SharedEntry.allCases {
                if entry == .settings && settingsAuthBlocked { continue }
                for filename in entry.filenames {
                    let expected = defaultDirectory.appendingPathComponent(filename).path
                    var info = stat()
                    guard Darwin.fstatat(childFD, filename, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          (info.st_mode & S_IFMT) == S_IFLNK,
                          readlinkAt(dirFD: childFD, name: filename) == expected else { continue }
                    detectedEntries.insert(entry)
                    adopted.insert(filename)
                    foundInDir = true
                }
            }
            if foundInDir {
                perDirAdopted.append((dirName, adopted))
            }
        }

        guard !detectedEntries.isEmpty else { return .disabled }

        // Persist ownership markers first so future explicit revocation covers all adopted links.
        for item in perDirAdopted {
            if let childFD = try openExistingPrivateChild(parentFD: rootFD, name: item.name, label: "CLI 隔离目录") {
                defer { Darwin.close(childFD) }
                try saveManagedLinks(item.links, dirFD: childFD)
            }
        }
        let migrated = SharePreferences(enabled: true, entries: detectedEntries,
                                        migratedFromLegacy: true, migrationNoticePending: true)
        try repo.save(migrated)
        return migrated
    }

    /// Atomically writes a `0600` regular file inside `dirFD` using `O_CREAT | O_EXCL | O_NOFOLLOW` + `renameat`.
    private static func writePrivateFileAt(dirFD: Int32, name: String, data: Data) throws {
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
        for filename in allKnownFilenames where !activeSet.contains(filename) {
            let expectedSource = defaultDirectory.appendingPathComponent(filename)
            if filename == "settings.json" {
                try removeManagedSettings(dirFD: targetFD, expectedSource: expectedSource, managedLinks: &managedLinks)
            } else {
                try removeManagedSymlink(dirFD: targetFD, name: filename, expectedSource: expectedSource,
                                         managedLinks: &managedLinks)
            }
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
        if activeSet.contains("settings.json") {
            let settingsSource = defaultDirectory.appendingPathComponent("settings.json")
            // Replace any Switcher-owned/adopted legacy symlink before syncing verified snapshot.
            try removeManagedSymlink(dirFD: targetFD, name: "settings.json", expectedSource: settingsSource,
                                     managedLinks: &managedLinks)
            let srcFD = Darwin.openat(defaultFD, "settings.json", O_RDONLY | O_NOFOLLOW)
            if srcFD >= 0 {
                defer { Darwin.close(srcFD) }
                var srcInfo = stat()
                guard Darwin.fstat(srcFD, &srcInfo) == 0, (srcInfo.st_mode & S_IFMT) == S_IFREG else {
                    try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSource, managedLinks: &managedLinks)
                    throw SafetyError("共享来源 settings.json 不是普通文件，已拒绝共享。")
                }
                let handle = FileHandle(fileDescriptor: srcFD, closeOnDealloc: false)
                guard let data = try? handle.readToEnd() else {
                    try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSource, managedLinks: &managedLinks)
                    throw SafetyError("settings.json 无法读取，已拒绝共享。")
                }
                if let blockReason = AuthenticationConfiguration.settingsShareBlockReason(document: data) {
                    try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSource, managedLinks: &managedLinks)
                    throw SafetyError(blockReason)
                }
                // Preserve user's own non-managed `settings.json`; only create or update Switcher-managed snapshot.
                var destInfo = stat()
                let destExists = Darwin.fstatat(targetFD, "settings.json", &destInfo, AT_SYMLINK_NOFOLLOW) == 0
                let existingMarker = readFileAt(dirFD: targetFD, name: managedSettingsMarkerName)
                    .flatMap { String(data: $0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                let canWriteSnapshot: Bool
                if !destExists {
                    canWriteSnapshot = true
                } else if let existingMarker, let currentData = readFileAt(dirFD: targetFD, name: "settings.json"),
                          sha256Hex(currentData) == existingMarker {
                    canWriteSnapshot = true
                } else {
                    canWriteSnapshot = false
                }
                if canWriteSnapshot {
                    let hash = sha256Hex(data)
                    try writePrivateFileAt(dirFD: targetFD, name: "settings.json", data: data)
                    try writePrivateFileAt(dirFD: targetFD, name: managedSettingsMarkerName, data: Data((hash + "\n").utf8))
                }
            } else if errno != ENOENT {
                try removeManagedSettings(dirFD: targetFD, expectedSource: settingsSource, managedLinks: &managedLinks)
                throw SafetyError("共享来源 settings.json 不是普通文件或无法读取，已拒绝共享。")
            }
        }

        let resolvedHome = home.resolvingSymlinksInPath().path
        let resolvedRoot = root.resolvingSymlinksInPath().path
        let resolvedTarget = target.resolvingSymlinksInPath().path
        let forbiddenFilenames: Set<String> = [".claude.json", ".credentials.json", ".credentials.lock"]

        for filename in sharing.activeFilenames where filename != "settings.json" {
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

    /// Pure resolution from local, non-secret observations.
    /// Returns `nil` (fail closed) on identity conflict or unreadable metadata in a bound/keyed directory.
    public static func resolve(identity: CLIIdentity, binding: CLIBinding?, home: URL,
                               keyedIsolated: URL, keyedExists: Bool,
                               legacyIsolated: URL?, legacyExists: Bool,
                               isolatedMetadata: ObservedMetadata, defaultMetadata: ObservedMetadata) -> Resolution? {
        let defaultDirectory = home.appendingPathComponent(".claude", isDirectory: true)
        if let binding, binding.identity.samePrincipal(as: identity) {
            let observed = binding.choice == .defaultLogin ? defaultMetadata : isolatedMetadata
            switch observed {
            case .missing:
                return Resolution(choice: binding.choice,
                                  directory: binding.choice == .defaultLogin ? defaultDirectory : binding.directory)
            case .identity(let current) where current.samePrincipal(as: identity):
                return Resolution(choice: binding.choice,
                                  directory: binding.choice == .defaultLogin ? defaultDirectory : binding.directory)
            case .identity, .unreadable:
                return nil
            }
        }

        if keyedExists {
            switch isolatedMetadata {
            case .identity(let current) where current.samePrincipal(as: identity):
                return Resolution(choice: .isolated, directory: keyedIsolated)
            case .identity, .unreadable:
                return nil
            case .missing:
                break
            }
        } else if legacyExists, let legacyIsolated {
            if case .identity(let current) = isolatedMetadata, current.samePrincipal(as: identity) {
                return Resolution(choice: .isolated, directory: legacyIsolated)
            }
        }

        switch defaultMetadata {
        case .identity(let current) where current.samePrincipal(as: identity):
            return Resolution(choice: .defaultLogin, directory: defaultDirectory)
        case .unreadable:
            return nil
        case .missing, .identity:
            break
        }

        let reusableLegacy: URL? = (!keyedExists && legacyExists && isolatedMetadata == .missing) ? legacyIsolated : nil
        return Resolution(choice: .isolated, directory: reusableLegacy ?? keyedIsolated)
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
