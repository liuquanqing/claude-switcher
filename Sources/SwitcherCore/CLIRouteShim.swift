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
    private static func openVerifiedBinDirectory(home: URL) throws -> Int32? {
        let anchorPath = home.resolvingSymlinksInPath().standardizedFileURL.path
        let homeFD = Darwin.open(anchorPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard homeFD >= 0 else { return nil }
        defer { Darwin.close(homeFD) }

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
            if requirePrivate700 && (info.st_mode & 0o777) != 0o700 {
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
        return try step(parentFD: rootFD, name: "bin", requirePrivate700: true, label: "CLI 路由脚本目录")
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
        guard let gen = FileGeneration.fromFD(fd, data: data) else {
            throw SafetyError("无法校验路由脚本代次。")
        }
        return (data, gen)
    }

    /// Reports installed ONLY when the full parent chain (`claude-switcher-route/bin`) is non-symlink
    /// user-owned `0700` directories, the shim is a user-owned executable regular Switcher script
    /// (verified via signature header using `O_NONBLOCK`), AND `.zshenv` contains the v2 marker.
    public static func isInstalled(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let binFD = try? openVerifiedBinDirectory(home: home) else { return false }
        defer { Darwin.close(binFD) }
        let shimFD = Darwin.openat(binFD, "claude", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard shimFD >= 0 else { return false }
        defer { Darwin.close(shimFD) }
        guard (try? readVerifiedSwitcherShim(fd: shimFD, requireExecutable: true)) != nil else { return false }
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
        try install(home: home, environment: environment,
                    expectedZshenvTarget: resolved.target.standardizedFileURL,
                    expectedZshenvGeneration: resolved.generation)
        return true
    }

    /// Atomically refreshes an already-installed v2 shim script pinned to verified `openat` directory
    /// descriptors, and ONLY replaces files whose existing content carries the Switcher shim header
    /// (preventing any possibility of overwriting a native `claude` binary).
    @discardableResult
    public static func refreshShimIfInstalled(home: URL,
                                              environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Bool {
        let zshenv = zshConfigDirectory(home: home, environment: environment).appendingPathComponent(".zshenv")
        guard let resolvedZsh = try? resolveStartupTarget(for: zshenv, defaultMode: 0o600),
              let zshData = resolvedZsh.data,
              let zshText = String(data: zshData, encoding: .utf8),
              zshText.contains(v2StartMarker), zshText.contains(v2EndMarker) else { return false }
        guard let binFD = try openVerifiedBinDirectory(home: home) else { return false }
        defer { Darwin.close(binFD) }

        let shimFD = Darwin.openat(binFD, "claude", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if shimFD < 0 {
            if errno == ENOENT { return false }
            throw SafetyError("CLI 路由脚本不是普通文件，已拒绝自动刷新。")
        }
        defer { Darwin.close(shimFD) }
        let (existingData, expectedGen) = try readVerifiedSwitcherShim(fd: shimFD, requireExecutable: true)
        let desired = Data(scriptSource.utf8)
        guard existingData != desired else { return false }

        // Write temp file and atomically renameat inside the SAME verified `binFD`.
        let tempName = ".claude.tmp.\(UUID().uuidString)"
        let tmpFD = Darwin.openat(binFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o755)
        guard tmpFD >= 0 else { throw SafetyError("无法创建路由脚本临时文件。") }
        var writeFailed = false
        if Darwin.fchmod(tmpFD, 0o755) != 0 { writeFailed = true }
        if !writeFailed {
            desired.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(tmpFD, base.advanced(by: written), raw.count - written)
                    if n <= 0 { writeFailed = true; break }
                    written += n
                }
            }
        }
        Darwin.close(tmpFD)
        if writeFailed {
            _ = Darwin.unlinkat(binFD, tempName, 0)
            throw SafetyError("无法写入更新后的路由脚本。")
        }
        let recheckFD = Darwin.openat(binFD, "claude", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard recheckFD >= 0 else {
            _ = Darwin.unlinkat(binFD, tempName, 0)
            throw SafetyError("路由脚本在刷新期间被外部修改，已拒绝覆盖。")
        }
        defer { Darwin.close(recheckFD) }
        guard let (_, recheckGen) = try? readVerifiedSwitcherShim(fd: recheckFD, requireExecutable: true),
              recheckGen == expectedGen else {
            _ = Darwin.unlinkat(binFD, tempName, 0)
            throw SafetyError("路由脚本在刷新期间被外部修改，已拒绝覆盖。")
        }
        if Darwin.renameat(binFD, tempName, binFD, "claude") != 0 {
            _ = Darwin.unlinkat(binFD, tempName, 0)
            throw SafetyError("无法原子更新路由脚本。")
        }
        return true
    }

    /// Hardened POSIX `/bin/sh` shim (r2+):
    /// - All variables are braced (`${var}`) to prevent macOS `/bin/sh` UTF-8 identifier parsing bugs under `set -u`.
    /// - Probes official `claude` locations in order (`~/.local/bin/claude`, `/opt/homebrew/bin/claude`, `/usr/local/bin/claude`).
    /// - Validates both `~/.claude-switcher-cli` root and target directory (non-symlink, dir, owner, 700).
    /// - Rejects inherited auth/provider override env vars when routing to a managed subscription directory.
    /// - Fails closed (`rc=78`) on invalid/sentinel/symlink/missing-while-managed routes with an uninstall recovery hint.
    public static let scriptSource: String = #"""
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

check_private_dir() {
  [ -L "${1}" ] && die "${2}不能是软链：${1}"
  [ -d "${1}" ] || die "${2}不存在：${1}"
  [ -O "${1}" ] || die "${2}不归当前用户：${1}"
  cs_mode=$(stat -f '%Lp' "${1}" 2>/dev/null) || die "读不到${2}权限：${1}"
  [ "${cs_mode}" = 700 ] || die "${2}权限是 ${cs_mode}，要求 700：${1}"
}

check_auth_env_overrides() {
  # Block any non-empty ANTHROPIC_* variable (matches AuthenticationConfiguration.envAuthPrefixes)
  anth_hit=$(/usr/bin/env | /usr/bin/awk -F= '/^ANTHROPIC_[A-Za-z0-9_]+=.+/ { print $1; exit }')
  if [ -n "${anth_hit}" ]; then
    die "当前环境包含 ${anth_hit}，会覆盖 Switcher 订阅账号，已拒绝启动（如需使用 API/第三方，请显式设置 CLAUDE_CONFIG_DIR 或取消该变量）"
  fi
  for key in CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CODE_OAUTH_REFRESH_TOKEN CLAUDE_CODE_OAUTH_SCOPES \
             CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR \
             CLAUDE_ENV_FILE CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST AWS_BEARER_TOKEN_BEDROCK \
             CLAUDE_CODE_CLIENT_CERT CLAUDE_CODE_CLIENT_KEY CLAUDE_CODE_CLIENT_KEY_PASSPHRASE; do
    eval "val=\${${key}-}"
    if [ -n "${val}" ]; then
      die "当前环境包含 ${key}，会覆盖 Switcher 订阅账号，已拒绝启动（如需使用 API/第三方，请显式设置 CLAUDE_CONFIG_DIR 或取消该变量）"
    fi
  done
  for sw in CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_MANTLE \
            CLAUDE_CODE_USE_ANTHROPIC_AWS \
            CLAUDE_CODE_SKIP_BEDROCK_AUTH CLAUDE_CODE_SKIP_VERTEX_AUTH CLAUDE_CODE_SKIP_FOUNDRY_AUTH; do
    eval "val=\${${sw}-}"
    case "${val}" in
      ""|0|false|FALSE|False|no|NO|No) ;;
      *) die "当前环境启用了 ${sw}，会覆盖 Switcher 订阅账号，已拒绝启动（如需使用第三方，请显式设置 CLAUDE_CONFIG_DIR 或取消该变量）" ;;
    esac
  done
}

REAL=$(resolve_real) || exit 78
CS_SUPPORT="${CLAUDE_SWITCHER_SUPPORT_DIR:-${HOME}/Library/Application Support/ClaudeSwitcher}"
ROUTE_FILE="${CS_SUPPORT}/current-cli-dir"
REASON_FILE="${CS_SUPPORT}/current-cli-dir-reason"
STATUS_FILE="${CS_SUPPORT}/current-cli-route-status.json"
BINDINGS="${CS_SUPPORT}/cli-bindings.json"
ROOT="${HOME}/.claude-switcher-cli"

if [ -n "${CLAUDE_CONFIG_DIR-}" ]; then
  if [ "${CLAUDE_SWITCHER_ROUTE-}" != "${CLAUDE_CONFIG_DIR}" ]; then
    exec "${REAL}" "$@"
  fi
fi
unset CLAUDE_CONFIG_DIR CLAUDE_SWITCHER_ROUTE

[ -L "${ROUTE_FILE}" ] && die "路由文件不能是软链：${ROUTE_FILE}"
if [ ! -e "${ROUTE_FILE}" ]; then
  if [ -e "${BINDINGS}" ] || [ -L "${BINDINGS}" ] || [ -e "${STATUS_FILE}" ] || [ -L "${STATUS_FILE}" ] || [ -e "${REASON_FILE}" ] || [ -L "${REASON_FILE}" ]; then
    die "Switcher 在管但路由文件缺失：${ROUTE_FILE}（请在 Switcher 重选账号；如已卸载，删除 ~/.local/share/claude-switcher-route 即可恢复）"
  fi
  exec "${REAL}" "$@"
fi
[ -f "${ROUTE_FILE}" ] || die "路由文件不是普通文件：${ROUTE_FILE}"
[ -r "${ROUTE_FILE}" ] || die "路由文件不可读：${ROUTE_FILE}"

dir=$(head -n 1 "${ROUTE_FILE}")
dir=${dir%/}
[ -n "${dir}" ] || die "路由文件为空：${ROUTE_FILE}"
if [ "${dir}" = "INVALID" ]; then
  reason=""
  if [ ! -L "${REASON_FILE}" ] && [ -f "${REASON_FILE}" ] && [ -O "${REASON_FILE}" ] && [ -r "${REASON_FILE}" ]; then
    reason_mode=$(stat -f '%Lp' "${REASON_FILE}" 2>/dev/null || true)
    if [ "${reason_mode}" = 600 ]; then
      reason=$(LC_ALL=C /usr/bin/tr -d '\000' < "${REASON_FILE}" 2>/dev/null | LC_ALL=C /usr/bin/awk '{ gsub(/[\001-\037\177]/, " "); gsub(/\302[\200-\237]/, " "); print substr($0, 1, 512); exit }' || true)
    fi
  fi
  if [ -n "${reason}" ]; then
    die "当前 CLI 路由已暂停：${reason}（详情：${STATUS_FILE}；如已卸载，删除 ~/.local/share/claude-switcher-route 即可恢复）"
  fi
  die "当前 CLI 路由准备未完成或已失效，请在 Switcher 中检查账号状态（如已卸载，删除 ~/.local/share/claude-switcher-route 即可恢复）"
fi

if [ "${dir}" = "${HOME}/.claude" ]; then
  exec "${REAL}" "$@"
fi

check_auth_env_overrides

case "${dir}" in
  "${ROOT}"/*) ;;
  *) die "路由目录不在 ${ROOT} 下：${dir}" ;;
esac
name=${dir#"${ROOT}"/}
case "${name}" in
  */*|''|.|..) die "路由目录必须是 ${ROOT} 下的具名子目录：${dir}" ;;
esac

check_private_dir "${ROOT}" "账号根目录"
check_private_dir "${dir}" "路由目录"

export CLAUDE_CONFIG_DIR="${dir}"
exec "${REAL}" "$@"
"""# + "\n"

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
            if (info.st_mode & 0o777) != 0o700 {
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

    public static func install(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        try install(home: home, environment: environment, expectedZshenvTarget: nil, expectedZshenvGeneration: nil)
    }

    private static func install(home: URL, environment: [String: String],
                                expectedZshenvTarget: URL?, expectedZshenvGeneration: FileGeneration?) throws {
        let binDir = binDirectory(home: home)
        let routeRoot = binDir.deletingLastPathComponent()
        let shim = shimURL(home: home)
        let zshDir = zshConfigDirectory(home: home, environment: environment)

        // Preflight ALL targets BEFORE any write (capturing data + generation from the same fd).
        let shimSnapshot = try FileGeneration.readAndCapture(at: shim)
        if let existingShimData = shimSnapshot?.data {
            guard let existingText = String(data: existingShimData, encoding: .utf8),
                  existingText.contains(shimSignatureHeader) else {
                throw SafetyError("目标位置已存在非 Switcher 的 claude 文件，已拒绝覆盖。")
            }
        }
        let shimExistedBefore = shimSnapshot != nil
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
        let writtenShimGen = try writeFileStrictly(Data(scriptSource.utf8), to: shim, mode: 0o755,
                                                   expectedGeneration: .some(shimExpectedBefore))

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
                if shimExistedBefore, let prevShim = previousShimData {
                    _ = try writeFileStrictly(prevShim, to: shim, mode: 0o755,
                                              expectedGeneration: .some(writtenShimGen))
                } else {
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
