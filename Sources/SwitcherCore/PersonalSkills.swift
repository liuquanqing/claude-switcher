import Foundation
import Darwin

extension CLIRoute {
    public struct SkillReport: Equatable, Sendable {
        public var available = 0
        public var missing = 0
        public var added = 0
        public var conflicts = 0
        public var sharedFolders = 0
        public var manual = 0
        public var managed = 0
        public var incomplete = false
        public init() {}
    }

    // Serialize per-skill receipts with the background pass and the explicit "Stop sharing" action.
    private static let skillLock = NSLock()
    static let skillMarker = ".claude-switcher-managed-skills.json"

    private struct Link: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let target: String
        init(_ info: stat, target: String) {
            device = info.st_dev
            inode = info.st_ino
            self.target = target
        }
    }

    private static func allowedName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.utf8.contains(0)
            && name.lowercased() != "synced"
    }

    /// Follow a personal dotfiles link only to an owned skill under the user's home.
    /// Keep the resolved destination so a later retarget cannot redirect other accounts.
    private static func personalCatalog(home: URL) throws -> [String: String] {
        let root = home.appendingPathComponent(".claude/skills")
        var info = stat()
        for path in [root.deletingLastPathComponent(), root] {
            guard lstat(path.path, &info) == 0 else {
                if errno == ENOENT { return [:] }
                throw SafetyError("无法检查个人技能目录。")
            }
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else {
                throw SafetyError("个人技能来源必须为本人所有的目录。")
            }
        }
        let canonicalHome = home.resolvingSymlinksInPath().path + "/"
        var result = [String: String]()
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where allowedName(name) {
            let url = root.appendingPathComponent(name)
            let resolved = url.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(canonicalHome) else { continue }
            let components = resolved.path.dropFirst(canonicalHome.count).lowercased().split(separator: "/")
            guard !components.contains(".claude-switcher-cli"),
                  !components.contains("synced"),
                  !components.dropFirst().contains(where: { $0.hasPrefix(".") }),
                  lstat(resolved.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
                  lstat(resolved.appendingPathComponent("SKILL.md").path, &info) == 0,
                  info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { continue }
            let plugin = resolved.appendingPathComponent(".claude-plugin")
            guard lstat(plugin.path, &info) != 0 && errno == ENOENT else { continue }
            result[name] = isLink(url) ? resolved.path : url.path
        }
        return result
    }

    private static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    private static func receipts(_ fd: Int32) throws -> [String: Link] {
        var info = stat()
        if fstatat(fd, skillMarker, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT { return [:] }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o077 == 0, let data = readFileAt(dirFD: fd, name: skillMarker),
              let entries = try? JSONDecoder().decode([String: Link].self, from: data),
              entries.keys.allSatisfy(allowedName) else {
            throw SafetyError("技能链接记录无法核实，已保留现有文件。")
        }
        return entries
    }

    private static func matches(_ receipt: Link, name: String, fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFLNK
            && info.st_uid == getuid() && info.st_dev == receipt.device && info.st_ino == receipt.inode
            && readlinkAt(dirFD: fd, name: name) == receipt.target
    }

    private static func reconcileSkills(home: URL, targetFD: Int32, catalog: [String: String], apply: Bool,
                                        report: inout SkillReport) throws {
        var info = stat()
        if catalog.isEmpty && fstatat(targetFD, skillMarker, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT {
            return
        }
        if fstatat(targetFD, "skills", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw SafetyError("无法检查账号技能目录。") }
            guard !catalog.isEmpty else { return }
            if !apply { report.missing += catalog.count; return }
            guard mkdirat(targetFD, "skills", 0o700) == 0 || errno == EEXIST else {
                throw SafetyError("无法创建账号技能目录。")
            }
        } else if info.st_mode & S_IFMT == S_IFLNK {
            // Legacy whole-tree links are left exactly as found. Never traverse them.
            let dest = readlinkAt(dirFD: targetFD, name: "skills")
            if dest == home.appendingPathComponent(".claude/skills").path || dest == "../../.claude/skills" {
                report.sharedFolders += 1
            } else { report.conflicts += 1 }
            return
        }
        let fd = openat(targetFD, "skills", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { report.conflicts += 1; return }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw SafetyError("账号技能目录的归属或权限无法确认。")
        }
        let previous = try receipts(targetFD)
        var owned = previous
        var added = [String: Link]()
        for (name, receipt) in previous {
            guard matches(receipt, name: name, fd: fd) else {
                owned.removeValue(forKey: name)
                continue
            }
            if catalog[name] != receipt.target && apply {
                guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else {
                    throw SafetyError("无法撤销受管技能链接。")
                }
                owned.removeValue(forKey: name)
            }
        }
        do {
            for (name, path) in catalog {
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    // Existing manual links can go via ~/.claude/skills even for a dotfiles symlink.
                    if info.st_mode & S_IFMT == S_IFLNK, let dest = readlinkAt(dirFD: fd, name: name),
                       dest == path || dest == home.appendingPathComponent(".claude/skills/" + name).path {
                        if owned[name] != nil { report.managed += 1 } else { report.manual += 1 }
                    } else { report.conflicts += 1 }
                    continue
                }
                guard errno == ENOENT else { throw SafetyError("无法核对本地技能。") }
                if !apply { report.missing += 1; continue }
                guard symlinkat(path, fd, name) == 0 else {
                    if errno == EEXIST { report.conflicts += 1; continue }
                    throw SafetyError("无法创建技能链接。")
                }
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFLNK, readlinkAt(dirFD: fd, name: name) == path else {
                    throw SafetyError("无法核对新技能链接。")
                }
                let receipt = Link(info, target: path)
                added[name] = receipt
                owned[name] = receipt
                report.added += 1
            }
            if apply && owned != previous {
                if owned.isEmpty {
                    guard unlinkat(targetFD, skillMarker, 0) == 0 || errno == ENOENT else {
                        throw SafetyError("无法移除技能链接记录。")
                    }
                } else {
                    try writePrivateFileAt(dirFD: targetFD, name: skillMarker, data: JSONEncoder().encode(owned))
                }
            }
        } catch {
            for (name, link) in added where matches(link, name: name, fd: fd) {
                _ = unlinkat(fd, name, 0)
            }
            throw error
        }
    }

    static func syncAccountSkills(home: URL, targetFD: Int32, enabled: Bool) throws {
        skillLock.lock()
        defer { skillLock.unlock() }
        var report = SkillReport()
        try reconcileSkills(home: home, targetFD: targetFD, catalog: enabled ? try personalCatalog(home: home) : [:],
                            apply: true, report: &report)
    }

    /// Background reconciliation touches skills only, never settings, history or login storage.
    @discardableResult
    public static func refreshPersonalSkills(home: URL, preferences: SharePreferencesRepository,
                                             apply: Bool = true) throws -> SkillReport {
        skillLock.lock()
        defer { skillLock.unlock() }
        var report = SkillReport()
        let prefs = preferences.load()
        guard !prefs.unavailable else { report.incomplete = true; return report }
        guard prefs.activeFilenames.contains("skills") else { return report }
        let catalog = try personalCatalog(home: home)
        report.available = catalog.count
        let root = home.appendingPathComponent(".claude-switcher-cli")
        guard let rootFD = try openExistingPrivateDirectory(path: root.path, label: "CLI 根目录") else { return report }
        defer { close(rootFD) }
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where !name.hasPrefix(".") {
            var info = stat()
            guard fstatat(rootFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else { continue }
            do {
                guard let fd = try openExistingPrivateChild(parentFD: rootFD, name: name, label: "CLI 隔离目录") else { continue }
                defer { close(fd) }
                try reconcileSkills(home: home, targetFD: fd, catalog: catalog, apply: apply, report: &report)
            } catch { report.incomplete = true }
        }
        return report
    }
}
