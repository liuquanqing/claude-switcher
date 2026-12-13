import Foundation
import CryptoKit
import Darwin

/// Installs and uninstalls the per-invocation PATH routing shim (`~/.local/share/claude-switcher-route/bin/claude`)
/// and its zsh PATH hooks. Never exports `CLAUDE_CONFIG_DIR` globally so Claude Desktop stays on `~/.claude`.
public enum CLIRouteShim {
    public static let v1StartMarker = "# >>> Claude Switcher CLI routing"
    public static let v1EndMarker = "# <<< Claude Switcher CLI routing <<<"
    public static let v2StartMarker = "# >>> Claude Switcher CLI routing v2 (delete this block to undo) >>>"
    public static let v2EndMarker = "# <<< Claude Switcher CLI routing v2 <<<"
    public static let hookStartMarker = "# >>> Claude Switcher CLI routing path hook >>>"
    public static let hookEndMarker = "# <<< Claude Switcher CLI routing path hook <<<"

    public static func binDirectory(home: URL) -> URL {
        home.appendingPathComponent(".local/share/claude-switcher-route/bin", isDirectory: true)
    }

    public static func shimURL(home: URL) -> URL {
        binDirectory(home: home).appendingPathComponent("claude")
    }

    /// Resolves the zsh startup directory (`ZDOTDIR` when set to a real user-owned directory, else `home`).
    public static func zshConfigDirectory(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        guard let raw = environment["ZDOTDIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return home }
        let candidate = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        var info = stat()
        guard Darwin.lstat(candidate.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid() else { return home }
        return candidate
    }

    public static let shimSignatureHeader = "# Claude Switcher CLI 路由脚本"

    /// Opens the owned directory chain `home/.local/share/claude-switcher-route/bin` step-by-step
    /// using `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` so no intermediate symlink can redirect shim
    /// inspection or refresh onto a native `claude` binary.
    private static func openVerifiedBinDirectory(home: URL, allowEmptyRepair: Bool = false) throws -> Int32? {
        let anchorPath = home.resolvingSymlinksInPath().standardizedFileURL.path
        let homeFD = Darwin.open(anchorPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard homeFD >= 0 else { return nil }
        defer { Darwin.close(homeFD) }

        var needsRepair = false
        func step(parentFD: Int32, name: String, requirePrivate700: Bool, label: String) throws -> Int32? {
            let fd = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if fd < 0 {
                if errno == ENOENT { return nil }
                throw SafetyError("\(label)不是当前用户的普通目录。")
            }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid() else {
                Darwin.close(fd)
                throw SafetyError("\(label)属主或目录类型校验未通过。")
            }
            if requirePrivate700 && (info.st_mode & 0o7777) != 0o700 {
                if allowEmptyRepair {
                    needsRepair = true
                    return fd
                }
                Darwin.close(fd)
                throw SafetyError("\(label)权限不是 700。")
            }
            return fd
        }

        guard let localFD = try step(parentFD: homeFD, name: ".local", requirePrivate700: false, label: "~/.local") else { return nil }
        defer { Darwin.close(localFD) }
        guard let shareFD = try step(parentFD: localFD, name: "share", requirePrivate700: false, label: "~/.local/share") else { return nil }
        defer { Darwin.close(shareFD) }
        guard let rootFD = try step(parentFD: shareFD, name: "claude-switcher-route", requirePrivate700: true, label: "CLI 路由根目录") else { return nil }
        defer { Darwin.close(rootFD) }
        guard let binFD = try step(parentFD: rootFD, name: "bin", requirePrivate700: true, label: "CLI 路由脚本目录") else { return nil }
        // RC1 may repair the mode of leftover directories on first install. Never
        // treat an existing script in a loose directory as an upgrade candidate.
        if needsRepair {
            defer { Darwin.close(binFD) }
            var info = stat()
            guard Darwin.fstatat(binFD, "claude", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw SafetyError("CLI 路由目录权限不是 700，未修改现有脚本。")
            }
            return nil
        }
        return binFD
    }

    /// Reads and validates an existing regular Switcher shim script from an already-opened fd
    /// (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK`), requiring user ownership, bounded size, and the
    /// Switcher shim signature header so native/foreign `claude` executables are never mistaken for ours.
    private static func readVerifiedSwitcherShim(fd: Int32, requireExecutable: Bool) throws -> (data: Data, generation: FileGeneration) {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              (!requireExecutable || (info.st_mode & 0o111) != 0) else {
            throw SafetyError("CLI 路由脚本类型或属主校验未通过。")
        }
        guard info.st_size >= 0 && info.st_size <= 65_536 else {
            throw SafetyError("CLI 路由脚本体积异常。")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: 65_537) ?? Data()
        guard data.count <= 65_536,
              let text = String(data: data, encoding: .utf8),
              text.contains(shimSignatureHeader) else {
            throw SafetyError("现有 claude 文件不是 Switcher 路由脚本，已拒绝操作。")
        }
        guard isManagedScript(data) else {
            throw SafetyError("终端路由脚本已被修改，保留原件，请先检查。")
        }
        guard let gen = FileGeneration.fromFD(fd, data: data) else {
            throw SafetyError("无法校验路由脚本代次。")
        }
        return (data, gen)
    }

    /// Reports installed ONLY when the full parent chain (`claude-switcher-route/bin`) is non-symlink
    /// user-owned `0700` directories, the shim is a user-owned executable regular Switcher script
    /// (verified via signature header using `O_NONBLOCK`), AND `.zshenv` contains the v2 marker.
    public static func isInstalled(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard (try? existingShim(home: home, requireExecutable: true)) != nil else { return false }
        let zshenv = zshConfigDirectory(home: home, environment: environment).appendingPathComponent(".zshenv")
        guard let resolved = try? resolveStartupTarget(for: zshenv, defaultMode: 0o600),
              let data = resolved.data,
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains(v2StartMarker) && text.contains(v2EndMarker)
    }

    private static func containsLegacyV1Block(in text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func isAnyStart(_ line: String) -> Bool {
            line == v2StartMarker || line == hookStartMarker || line.hasPrefix(v1StartMarker)
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix(v1StartMarker) && line != v2StartMarker && line != hookStartMarker {
                var scan = index + 1
                while scan < lines.count {
                    if lines[scan] == v1EndMarker { return true }
                    if isAnyStart(lines[scan]) { break }
                    scan += 1
                }
            }
            index += 1
        }
        return false
    }

    /// Detects a legacy v1 `.zshenv` routing block (`export CLAUDE_CONFIG_DIR=...`), which leaks
    /// `CLAUDE_CONFIG_DIR` into Claude Desktop / Electron and triggers `PlantDetectedError` when
    /// isolated directories contain symlinks. Throws on unreadable/non-UTF-8/unsafe `.zshenv`
    /// instead of silently folding detection errors to `false`.
    public static func inspectLegacyV1Block(home: URL,
                                            environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Bool {
        let zshenv = zshConfigDirectory(home: home, environment: environment).appendingPathComponent(".zshenv")
        let resolved = try resolveStartupTarget(for: zshenv, defaultMode: 0o600)
        guard let data = resolved.data, let text = String(data: data, encoding: .utf8) else { return false }
        return containsLegacyV1Block(in: text)
    }

    public static func hasLegacyV1Block(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        (try? inspectLegacyV1Block(home: home, environment: environment)) ?? false
    }

    /// Automatically migrates a legacy v1 `.zshenv` global-export block to the v2 per-invocation
    /// PATH shim, binding the write to the exact `.zshenv` snapshot captured during detection so
    /// concurrent edits or read failures can never be misreported as a successful migration.
    @discardableResult
    public static func migrateLegacyV1IfNeeded(home: URL,
                                               environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Bool {
        let zshenv = zshConfigDirectory(home: home, environment: environment).appendingPathComponent(".zshenv")
        let resolved = try resolveStartupTarget(for: zshenv, defaultMode: 0o600)
        guard let data = resolved.data,
              let text = String(data: data, encoding: .utf8),
              containsLegacyV1Block(in: text) else { return false }
        try install(home: home, environment: environment, source: scriptSource,
                    expectedZshenvTarget: resolved.target.standardizedFileURL,
                    expectedZshenvGeneration: resolved.generation)
        return true
    }

    /// Compatibility entry point. Startup may validate v2, but only Settings may replace it.
    @discardableResult
    public static func refreshShimIfInstalled(home: URL,
                                              environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Bool {
        let zshenv = zshConfigDirectory(home: home, environment: environment).appendingPathComponent(".zshenv")
        guard let data = try resolveStartupTarget(for: zshenv, defaultMode: 0o600).data,
              let text = String(data: data, encoding: .utf8),
              text.contains(v2StartMarker), text.contains(v2EndMarker) else { return false }
        _ = try existingShim(home: home, requireExecutable: true)
        return false
    }

    private static func existingShim(home: URL, requireExecutable: Bool, allowEmptyRepair: Bool = false) throws -> (data: Data, generation: FileGeneration)? {
        guard let binFD = try openVerifiedBinDirectory(home: home, allowEmptyRepair: allowEmptyRepair) else { return nil }
        defer { Darwin.close(binFD) }
        let fd = Darwin.openat(binFD, "claude", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw SafetyError("CLI 路由脚本不是普通文件，未修改。")
        }
        defer { Darwin.close(fd) }
        return try readVerifiedSwitcherShim(fd: fd, requireExecutable: requireExecutable)
    }

    public static func needsUpgrade(home: URL) -> Bool {
        guard let snapshot = try? existingShim(home: home, requireExecutable: false) else { return false }
        return snapshot.data != Data(scriptSource.utf8)
    }

    /// Pin the executable selected at installation. No additional helper or service is installed.
    public static var scriptSource: String {
        scriptSource(executable: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    }

    static func scriptSource(executable: URL) -> String {
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let body = #"""
#!/bin/sh
# Claude Switcher CLI 路由脚本（自动生成；卸载请用 Switcher 或删除 ~/.local/share/claude-switcher-route）
set -u

die() { printf 'claude-route: %s\n' "${1}" >&2; exit 78; }

resolve_real() {
  if [ -n "${CLAUDE_SWITCHER_REAL_BIN-}" ]; then
    [ -x "${CLAUDE_SWITCHER_REAL_BIN}" ] || die "找不到真正的 claude：${CLAUDE_SWITCHER_REAL_BIN}"
    [ "${CLAUDE_SWITCHER_REAL_BIN}" -ef "${0}" ] && die "CLAUDE_SWITCHER_REAL_BIN 指回了路由脚本自己"
    printf '%s' "${CLAUDE_SWITCHER_REAL_BIN}"
    return 0
  fi
  for cand in "${HOME}/.local/bin/claude" "/opt/homebrew/bin/claude" "/usr/local/bin/claude"; do
    if [ -x "${cand}" ] && [ ! "${cand}" -ef "${0}" ]; then
      printf '%s' "${cand}"
      return 0
    fi
  done
  die "找不到真正的 claude（已检查 ~/.local/bin/claude、/opt/homebrew/bin/claude、/usr/local/bin/claude）"
}

REAL=$(resolve_real) || exit 78
SWITCHER=\#(quoted)
[ -x "${SWITCHER}" ] || die "找不到 Claude Switcher，请确认应用位置并重新设置终端跟随。"
exec "${SWITCHER}" --switcher-cli-route "${REAL}" "$@"
"""# + "\n"
        return body + "# Claude Switcher SHA256 " + CLILaunchRoute.digest(Data(body.utf8)) + "\n"
    }

    private static func isManagedScript(_ data: Data) -> Bool {
        switch CLILaunchRoute.digest(data) {
        case "480def6e46374b9523ac50275c11b6aef8447f6a7d3d47e453538a51fc4e9deb", // 1.3.8
             "70ab888e4e42e894bfa3ea54127c3019ef2c3c7db2d847d7b066e3d0ee7356ff": // 1.3.9-rc.1
            return true
        default:
            // Regenerate the entire script, allowing only the original quoted app path to vary.
            guard let text = String(data: data, encoding: .utf8),
                  let start = text.range(of: "\nSWITCHER='"),
                  let end = text.range(of: "'\n[ -x ", range: start.upperBound..<text.endIndex) else { return false }
            let path = text[start.upperBound..<end.lowerBound].replacingOccurrences(of: "'\\''", with: "'")
            guard path.hasPrefix("/") else { return false }
            return data == Data(scriptSource(executable: URL(fileURLWithPath: path, isDirectory: false)).utf8)
        }
    }

    public static let zshenvBlock: String = """
\(v2StartMarker)
_cs_route_path() {
  local d="$HOME/.local/share/claude-switcher-route/bin"
  [[ -x "$d/claude" ]] && path=("$d" ${path:#$d})
}
_cs_route_path
\(v2EndMarker)
"""

    public static let pathHookBlock: String = """
\(hookStartMarker)
(( $+functions[_cs_route_path] )) && _cs_route_path
\(hookEndMarker)
"""

    private struct FileGeneration: Equatable {
        let ino: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let sha256: String

        static func fromFD(_ fd: Int32, data: Data) -> FileGeneration? {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return FileGeneration(ino: info.st_ino, size: info.st_size,
                                  mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec,
                                  sha256: hash)
        }

        /// Reads bytes and `fstat` metadata from the SAME open file descriptor (`O_NOFOLLOW | O_NONBLOCK`),
        /// eliminating any read-vs-stat mismatch window or FIFO hang.
        static func readAndCapture(at url: URL) throws -> (data: Data, mode: mode_t, generation: FileGeneration)? {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 {
                if errno == ENOENT { return nil }
                if errno == ELOOP {
                    throw SafetyError("\(url.lastPathComponent) 不是普通文件，未修改。")
                }
                throw SafetyError("\(url.lastPathComponent) 不可读，未修改 shell 配置。")
            }
            defer { Darwin.close(fd) }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else {
                throw SafetyError("无法检查 \(url.lastPathComponent) 的文件代次。")
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                throw SafetyError("\(url.lastPathComponent) 不是普通文件，未修改 shell 配置。")
            }
            guard info.st_uid == getuid() else {
                throw SafetyError("\(url.lastPathComponent) 不归当前用户所有，未修改 shell 配置。")
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let data: Data
            do {
                data = try handle.readToEnd() ?? Data()
            } catch {
                throw SafetyError("\(url.lastPathComponent) 不可读，未修改 shell 配置。")
            }
            guard let gen = fromFD(fd, data: data) else {
                throw SafetyError("无法检查 \(url.lastPathComponent) 的文件代次。")
            }
            return (data, mode_t(info.st_mode & 0o777), gen)
        }

        static func capture(at url: URL) throws -> FileGeneration? {
            try readAndCapture(at: url)?.generation
        }
    }

    private struct PreparedFileWrite {
        let target: URL
        let mode: mode_t
        let newData: Data
        let previousData: Data?
        let existedBefore: Bool
        let expectedBefore: FileGeneration?
        var writtenGeneration: FileGeneration? = nil
    }

    private static func resolveStartupTarget(for file: URL, defaultMode: mode_t) throws -> (target: URL, mode: mode_t, existed: Bool, data: Data?, generation: FileGeneration?) {
        var info = stat()
        if Darwin.lstat(file.path, &info) != 0 {
            if errno == ENOENT { return (file, defaultMode, false, nil, nil) }
            throw SafetyError("无法读取 \(file.lastPathComponent) 状态，未修改 shell 配置。")
        }
        let kind = info.st_mode & S_IFMT
        let target: URL
        if kind == S_IFLNK {
            target = file.resolvingSymlinksInPath()
        } else if kind == S_IFREG {
            target = file
        } else {
            throw SafetyError("\(file.lastPathComponent) 不是普通文件，未修改 shell 配置。")
        }
        guard let snapshot = try FileGeneration.readAndCapture(at: target) else {
            if kind == S_IFLNK {
                throw SafetyError("\(file.lastPathComponent) 符号链接目标不可写，未修改 shell 配置。")
            }
            return (target, defaultMode, false, nil, nil)
        }
        guard String(data: snapshot.data, encoding: .utf8) != nil else {
            throw SafetyError("\(file.lastPathComponent) 不是有效 UTF-8 文本，未修改 shell 配置。")
        }
        return (target, snapshot.mode, true, snapshot.data, snapshot.generation)
    }

    private static func writeFileStrictly(_ data: Data, to target: URL, mode: mode_t,
                                          expectedGeneration: FileGeneration?? = nil) throws -> FileGeneration {
        if let expected = expectedGeneration {
            let current = try FileGeneration.capture(at: target)
            guard current == expected else {
                throw SafetyError("\(target.lastPathComponent) 在操作期间被外部修改，已拒绝覆盖。")
            }
        }
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            throw SafetyError("无法创建 \(target.lastPathComponent) 的临时文件。")
        }
        var failed = false
        if Darwin.fchmod(fd, mode) != 0 { failed = true }
        if !failed {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 { failed = true; break }
                    written += n
                }
            }
        }
        // Capture written generation directly from `fd` BEFORE rename so an external write after
        // rename can never be mistaken for our own written file.
        let writtenGen = failed ? nil : FileGeneration.fromFD(fd, data: data)
        Darwin.close(fd)
        if failed || writtenGen == nil {
            _ = Darwin.unlink(temp.path)
            throw SafetyError("无法写入 \(target.lastPathComponent)。")
        }
        if let expected = expectedGeneration {
            let current = try FileGeneration.capture(at: target)
            guard current == expected else {
                _ = Darwin.unlink(temp.path)
                throw SafetyError("\(target.lastPathComponent) 在操作期间被外部修改，已拒绝覆盖。")
            }
        }
        if Darwin.rename(temp.path, target.path) != 0 {
            _ = Darwin.unlink(temp.path)
            throw SafetyError("无法原子更新 \(target.lastPathComponent)。")
        }
        return writtenGen!
    }

    private static func ensurePrivateDir(_ url: URL, label: String) throws {
        var info = stat()
        if Darwin.lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
                throw SafetyError("\(label)不是当前用户的普通目录，未安装。")
            }
            if (info.st_mode & 0o7777) != 0o700 {
                guard Darwin.chmod(url.path, 0o700) == 0 else {
                    throw SafetyError("无法将\(label)权限设为 700。")
                }
            }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Darwin.chmod(url.path, 0o700) == 0 else {
            throw SafetyError("无法将\(label)权限设为 700。")
        }
    }

    public static func install(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                               confirmUpgrade: Bool = false) throws {
        try install(home: home, environment: environment, confirmUpgrade: confirmUpgrade, source: scriptSource)
    }

    static func install(home: URL, environment: [String: String], confirmUpgrade: Bool = false, source: String) throws {
        try install(home: home, environment: environment, confirmUpgrade: confirmUpgrade, source: source,
                    expectedZshenvTarget: nil, expectedZshenvGeneration: nil)
    }

    private static func install(home: URL, environment: [String: String], confirmUpgrade: Bool = false, source: String,
                                expectedZshenvTarget: URL?, expectedZshenvGeneration: FileGeneration?) throws {
        let binDir = binDirectory(home: home)
        let routeRoot = binDir.deletingLastPathComponent()
        let shim = shimURL(home: home)
        let zshDir = zshConfigDirectory(home: home, environment: environment)

        // Preflight ALL targets BEFORE any write (capturing data + generation from the same fd).
        let migrating = expectedZshenvTarget != nil
        let shimSnapshot = try existingShim(home: home, requireExecutable: migrating, allowEmptyRepair: true)
        if let shimSnapshot, shimSnapshot.data != Data(source.utf8), !confirmUpgrade, !migrating {
            throw SafetyError("已有终端路由脚本，请在设置中确认升级。")
        }
        let previousShimData = shimSnapshot?.data
        let shimExpectedBefore = shimSnapshot?.generation

        let startupSpecs: [(URL, String, mode_t)] = [
            (zshDir.appendingPathComponent(".zshenv"), zshenvBlock, 0o600),
            (zshDir.appendingPathComponent(".zshrc"), pathHookBlock, 0o644),
            (zshDir.appendingPathComponent(".zlogin"), pathHookBlock, 0o644),
        ]
        var prepared: [PreparedFileWrite] = []
        var seenTargets = Set<String>()
        for (file, block, defaultMode) in startupSpecs {
            let resolved = try resolveStartupTarget(for: file, defaultMode: defaultMode)
            if file.lastPathComponent == ".zshenv", let expectedTarget = expectedZshenvTarget {
                guard resolved.target.standardizedFileURL == expectedTarget,
                      resolved.generation == expectedZshenvGeneration else {
                    throw SafetyError(".zshenv 在迁移期间被外部修改，已中止迁移。")
                }
            }
            guard seenTargets.insert(resolved.target.standardizedFileURL.path).inserted else {
                throw SafetyError("多个 zsh 启动文件指向同一个文件，已中止安装以避免互相覆盖。")
            }
            let existingText = resolved.data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let cleaned = stripManagedBlocks(from: existingText)
            let combined = cleaned.isEmpty ? block + "\n" : cleaned + "\n" + block + "\n"
            prepared.append(PreparedFileWrite(target: resolved.target,
                                              mode: resolved.mode,
                                              newData: Data(combined.utf8),
                                              previousData: resolved.data,
                                              existedBefore: resolved.existed,
                                              expectedBefore: resolved.generation))
        }

        // Apply with generation-checked writes and explicit rollback error reporting on failure.
        try ensurePrivateDir(routeRoot, label: "CLI 路由根目录")
        try ensurePrivateDir(binDir, label: "CLI 路由脚本目录")
        let writtenShimGen: FileGeneration?
        if migrating, let shimExpectedBefore {
            // Remove the legacy export even in mixed installations. Keep v2 untouched
            // until the user explicitly upgrades it in Settings.
            guard try existingShim(home: home, requireExecutable: true)?.generation == shimExpectedBefore else {
                throw SafetyError("CLI 路由脚本在迁移期间被外部修改，已中止迁移。")
            }
            writtenShimGen = nil
        } else {
            writtenShimGen = try writeFileStrictly(Data(source.utf8), to: shim, mode: 0o755,
                                                   expectedGeneration: .some(shimExpectedBefore))
        }

        var applied: [PreparedFileWrite] = []
        do {
            for var item in prepared {
                if item.target.lastPathComponent == ".zshenv", let expectedTarget = expectedZshenvTarget {
                    let currentLink = try resolveStartupTarget(for: zshDir.appendingPathComponent(".zshenv"), defaultMode: 0o600)
                    guard currentLink.target.standardizedFileURL == expectedTarget,
                          currentLink.generation == expectedZshenvGeneration else {
                        throw SafetyError(".zshenv 在迁移期间被外部修改，已中止迁移。")
                    }
                }
                item.writtenGeneration = try writeFileStrictly(item.newData, to: item.target, mode: item.mode,
                                                               expectedGeneration: .some(item.expectedBefore))
                applied.append(item)
            }
        } catch {
            var rollbackErrors: [String] = []
            for item in applied.reversed() {
                do {
                    if item.existedBefore, let prev = item.previousData {
                        _ = try writeFileStrictly(prev, to: item.target, mode: item.mode,
                                                  expectedGeneration: .some(item.writtenGeneration))
                    } else {
                        let current = try FileGeneration.capture(at: item.target)
                        guard current == item.writtenGeneration else {
                            throw SafetyError("\(item.target.lastPathComponent) 已被外部修改，跳过回滚删除。")
                        }
                        if Darwin.unlink(item.target.path) != 0 && errno != ENOENT {
                            throw SafetyError("无法回滚删除 \(item.target.lastPathComponent)。")
                        }
                    }
                } catch let rbError {
                    rollbackErrors.append(rbError.localizedDescription)
                }
            }
            do {
                if let writtenShimGen, let prevShim = previousShimData {
                    _ = try writeFileStrictly(prevShim, to: shim, mode: 0o755,
                                              expectedGeneration: .some(writtenShimGen))
                } else if let writtenShimGen {
                    let current = try FileGeneration.capture(at: shim)
                    guard current == writtenShimGen else {
                        throw SafetyError("路由脚本已被外部修改，跳过回滚删除。")
                    }
                    if Darwin.unlink(shim.path) != 0 && errno != ENOENT {
                        throw SafetyError("无法回滚删除路由脚本。")
                    }
                }
            } catch let rbError {
                rollbackErrors.append(rbError.localizedDescription)
            }
            if !rollbackErrors.isEmpty {
                throw SafetyError("\(error.localizedDescription) 回滚也未完全成功：\(rollbackErrors.joined(separator: " "))")
            }
            throw error
        }
    }

    /// Safe non-recursive uninstall using pinned directory file descriptors (`open`/`openat`/
    /// `fstatat`/`unlinkat`): validates parent directories, unlinks only regular files or symlinks,
    /// strips shell hooks, and propagates unlink errors.
    public static func uninstall(home: URL, supportDirectory: URL? = nil,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let binDir = binDirectory(home: home)
        let routeRoot = binDir.deletingLastPathComponent()
        let zshDir = zshConfigDirectory(home: home, environment: environment)

        // Check intermediate .local/share components too, before touching any hooks.
        _ = try existingShim(home: home, requireExecutable: false)

        func openOwnedDirIfPresent(_ url: URL, label: String) throws -> Int32? {
            let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if fd < 0 {
                if errno == ENOENT { return nil }
                throw SafetyError("\(label)不是当前用户的普通目录，卸载已中止。")
            }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid() else {
                Darwin.close(fd)
                throw SafetyError("\(label)不是当前用户的普通目录，卸载已中止。")
            }
            return fd
        }

        func unlinkNonDirectoryAt(dirFD: Int32, name: String, label: String) throws {
            var info = stat()
            if Darwin.fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return }
                throw SafetyError("无法检查\(label)状态，卸载未完成。")
            }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFLNK else {
                throw SafetyError("\(label)是目录或特殊文件，已拒绝删除。")
            }
            if Darwin.unlinkat(dirFD, name, 0) != 0 && errno != ENOENT {
                throw SafetyError("无法删除\(label)。")
            }
        }

        if let rootFD = try openOwnedDirIfPresent(routeRoot, label: "CLI 路由根目录") {
            defer { Darwin.close(rootFD) }
            let binFD = Darwin.openat(rootFD, "bin", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if binFD >= 0 {
                defer { Darwin.close(binFD) }
                var binInfo = stat()
                guard Darwin.fstat(binFD, &binInfo) == 0,
                      (binInfo.st_mode & S_IFMT) == S_IFDIR,
                      binInfo.st_uid == getuid() else {
                    throw SafetyError("CLI 路由脚本目录不是当前用户的普通目录，卸载已中止。")
                }
                var shimInfo = stat()
                if Darwin.fstatat(binFD, "claude", &shimInfo, AT_SYMLINK_NOFOLLOW) == 0 {
                    let kind = shimInfo.st_mode & S_IFMT
                    if kind == S_IFREG {
                        let checkFD = Darwin.openat(binFD, "claude", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                        guard checkFD >= 0 else { throw SafetyError("无法校验 CLI 路由脚本，卸载已中止。") }
                        defer { Darwin.close(checkFD) }
                        _ = try readVerifiedSwitcherShim(fd: checkFD, requireExecutable: false)
                    }
                }
                try unlinkNonDirectoryAt(dirFD: binFD, name: "claude", label: "CLI 路由脚本")
                _ = Darwin.unlinkat(rootFD, "bin", AT_REMOVEDIR)
            } else if errno != ENOENT {
                throw SafetyError("CLI 路由脚本目录不是当前用户的普通目录，卸载已中止。")
            }
            _ = Darwin.rmdir(routeRoot.path)
        }

        try removeBlocks(in: zshDir.appendingPathComponent(".zshenv"), removeIfEmpty: false)
        try removeBlocks(in: zshDir.appendingPathComponent(".zshrc"), removeIfEmpty: false)
        try removeBlocks(in: zshDir.appendingPathComponent(".zlogin"), removeIfEmpty: true)

        if let supportDirectory, let supportFD = try openOwnedDirIfPresent(supportDirectory, label: "Switcher 数据目录") {
            defer { Darwin.close(supportFD) }
            try unlinkNonDirectoryAt(dirFD: supportFD, name: "current-cli-dir", label: "CLI 路由文件")
            // Auxiliary diagnostic files are best-effort so core uninstall never reports failure
            // after shim, shell hooks, and `current-cli-dir` have already been removed cleanly.
            try? unlinkNonDirectoryAt(dirFD: supportFD, name: CLIRoute.reasonFilename, label: "CLI 路由原因文件")
            try? unlinkNonDirectoryAt(dirFD: supportFD, name: CLIRoute.statusFilename, label: "CLI 路由状态文件")
        }
    }

    /// Strips only tightly closed `(start ... end)` marker blocks without crossing another start
    /// marker, so an unclosed/corrupted marker never deletes user lines between it and a later block.
    private static func stripManagedBlocks(from text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func isAnyStart(_ line: String) -> Bool {
            line == v2StartMarker || line == hookStartMarker || line.hasPrefix(v1StartMarker)
        }
        var kept: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let expectedEnd: String?
            if line == v2StartMarker { expectedEnd = v2EndMarker }
            else if line == hookStartMarker { expectedEnd = hookEndMarker }
            else if line.hasPrefix(v1StartMarker) { expectedEnd = v1EndMarker }
            else { expectedEnd = nil }
            if let expectedEnd {
                var matchedEnd: Int?
                var scan = index + 1
                while scan < lines.count {
                    if lines[scan] == expectedEnd { matchedEnd = scan; break }
                    if isAnyStart(lines[scan]) { break }
                    scan += 1
                }
                if let matchedEnd {
                    index = matchedEnd + 1
                    continue
                }
            }
            kept.append(line)
            index += 1
        }
        while kept.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            kept.removeLast()
        }
        return kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
    }

    private static func removeBlocks(in file: URL, removeIfEmpty: Bool) throws {
        var info = stat()
        if Darwin.lstat(file.path, &info) != 0 {
            if errno == ENOENT { return }
            throw SafetyError("无法读取 \(file.lastPathComponent) 状态，卸载未完成。")
        }
        let resolved = try resolveStartupTarget(for: file, defaultMode: 0o600)
        let expectedGen = resolved.generation
        guard let existingData = resolved.data, let existing = String(data: existingData, encoding: .utf8) else { return }
        let cleaned = stripManagedBlocks(from: existing)
        guard cleaned != existing else { return }
        if cleaned.isEmpty && removeIfEmpty && (info.st_mode & S_IFMT) == S_IFREG {
            let currentGen = try FileGeneration.capture(at: file)
            guard currentGen == expectedGen else {
                throw SafetyError("\(file.lastPathComponent) 在卸载期间被外部修改，未删除。")
            }
            if Darwin.unlink(file.path) != 0 && errno != ENOENT {
                throw SafetyError("无法删除空的 \(file.lastPathComponent)。")
            }
            return
        }
        _ = try writeFileStrictly(Data(cleaned.utf8), to: resolved.target, mode: resolved.mode,
                                  expectedGeneration: .some(expectedGen))
    }
}
