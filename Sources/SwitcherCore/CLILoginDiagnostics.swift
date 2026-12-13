import Foundation
import Darwin

/// Secret-free helpers for official `claude auth login` invocations:
/// - validates email labels for the local account prompt,
/// - exclusively creates a per-attempt `0700` directory via `mkdir` + `O_DIRECTORY | O_NOFOLLOW`
///   so concurrent attempts cannot collide and pre-existing files/hardlinks/symlinks cannot be truncated,
/// - reads only fixed enum failure codes via `O_NOFOLLOW | O_NONBLOCK` with `0600`/owner/nlink checks.
public enum CLILoginDiagnostics {
    public struct AttemptFiles: Equatable, Sendable {
        public let attemptID: String
        public let directory: URL
        public let rawLog: URL
        public let resultFile: URL
        public init(attemptID: String, directory: URL, rawLog: URL, resultFile: URL) {
            self.attemptID = attemptID
            self.directory = directory
            self.rawLog = rawLog
            self.resultFile = resultFile
        }
    }

    public enum FailureReason: String, Equatable, Sendable {
        case accountOnHold
        case staleAuthorizationTab
        case browserAuthorizationCanceled
        case codeRefused
        case localCallbackUnavailable
        case keychainSaveFailed
        case networkOrProxyInterrupted

        public var summaryZH: String { summary(english: false) }

        public func summary(english: Bool) -> String {
            if english {
                switch self {
                case .accountOnHold:
                    return "This account is on hold on Anthropic’s side. Check the browser notice for details."
                case .staleAuthorizationTab:
                    return "A stale authorization tab conflicted (state mismatch). Close old claude.ai tabs and retry from Claude Switcher."
                case .browserAuthorizationCanceled:
                    return "Browser authorization was canceled or refused. If your default browser is signed into another account, open the fallback link in a private window and authorize the intended account."
                case .codeRefused:
                    return "The authorization code was expired, incomplete, or already used. Retry from Claude Switcher for a new link."
                case .localCallbackUnavailable:
                    return "Could not start the local callback listener. Open the fallback link in a browser. Only paste a longer authorization code into Terminal if prompted after approval."
                case .keychainSaveFailed:
                    return "Browser sign-in succeeded, but saving to macOS Keychain failed. Check Keychain access and retry."
                case .networkOrProxyInterrupted:
                    return "Network or proxy connection was interrupted during token exchange. Verify your proxy and retry from Claude Switcher."
                }
            }
            switch self {
            case .accountOnHold:
                return "该账号在服务端处于受限状态，请按网页提示查看详情。"
            case .staleAuthorizationTab:
                return "检测到旧授权标签页冲突（state 不匹配）；请关闭旧的 claude.ai 授权页后回到 Switcher 重试。"
            case .browserAuthorizationCanceled:
                return "浏览器授权未完成或被取消；若默认浏览器登着另一个账号，请把备用链接复制到无痕窗口并用目标账号授权。"
            case .codeRefused:
                return "授权码已过期、不完整或已使用，请回到 Switcher 重试获取新链接。"
            case .localCallbackUnavailable:
                return "无法自动返回。请在浏览器打开备用链接，只有授权后网页另给的长授权码才粘回终端。"
            case .keychainSaveFailed:
                return "浏览器已授权，但未能写入 macOS 钥匙串，请检查钥匙串权限后重试。"
            case .networkOrProxyInterrupted:
                return "换取登录令牌时网络或代理连接中断，请确认代理稳定后回到 Switcher 重试。"
            }
        }
    }

    /// Returns a safe local account label or `nil` when empty, malformed, or potentially option-injecting.
    public static func sanitizedEmailHint(_ email: String?) -> String? {
        guard let raw = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.count <= 254, !raw.hasPrefix("-") else { return nil }
        let scalars = raw.unicodeScalars
        guard scalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }),
              raw.firstIndex(of: "@") != nil,
              raw.firstIndex(of: "@") == raw.lastIndex(of: "@") else { return nil }
        let parts = raw.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else { return nil }
        return raw
    }

    private static func validAttemptID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39)
                || ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A)
                || $0 == "-"
        }
    }

    private static func openVerifiedPrivateDirectory(_ directory: URL, createIfMissing: Bool) throws -> Int32 {
        let dir = directory.standardizedFileURL
        guard dir.isFileURL, !dir.path.isEmpty else { throw SafetyError("诊断目录路径无效。") }
        if createIfMissing {
            var existing = stat()
            if lstat(dir.path, &existing) != 0 {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
        }
        let dirFD = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { throw SafetyError("无法安全打开诊断目录。") }
        var info = stat()
        guard fstat(dirFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid() else {
            close(dirFD)
            throw SafetyError("诊断目录不是当前用户的普通目录。")
        }
        if (info.st_mode & 0o077) != 0 {
            guard fchmod(dirFD, 0o700) == 0 else {
                close(dirFD)
                throw SafetyError("无法收紧诊断目录权限为 0700。")
            }
        }
        return dirFD
    }

    private static func pruneStaleAttemptDirectories(in root: URL, rootFD: Int32, maxAgeSeconds: TimeInterval = 3600) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        let cutoff = Date().timeIntervalSince1970 - maxAgeSeconds
        for name in names where name.hasPrefix("cli-login-") {
            var st = stat()
            guard fstatat(rootFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  st.st_uid == getuid(),
                  TimeInterval(st.st_mtimespec.tv_sec) < cutoff else { continue }
            if (st.st_mode & S_IFMT) == S_IFREG {
                _ = unlinkat(rootFD, name, 0)
            } else if (st.st_mode & S_IFMT) == S_IFDIR {
                let subFD = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if subFD >= 0 {
                    _ = unlinkat(subFD, "raw.log", 0)
                    _ = unlinkat(subFD, "result.txt", 0)
                    close(subFD)
                }
                _ = unlinkat(rootFD, name, AT_REMOVEDIR)
            }
        }
    }

    /// Exclusively creates a private `0700` per-attempt directory (`mkdirat` fails with `EEXIST` on
    /// collision). Neither `raw.log` nor `result.txt` is pre-created; the launcher creates `result.txt`
    /// only on failure using noclobber (`O_CREAT | O_EXCL`) and removes `raw.log` on every exit trap.
    public static func createExclusiveAttemptFiles(in rootDirectory: URL,
                                                   attemptID: String = UUID().uuidString) throws -> AttemptFiles {
        guard validAttemptID(attemptID) else { throw SafetyError("登录尝试标识无效。") }
        let root = rootDirectory.standardizedFileURL
        let rootFD = try openVerifiedPrivateDirectory(root, createIfMissing: true)
        defer { close(rootFD) }
        pruneStaleAttemptDirectories(in: root, rootFD: rootFD)

        let dirName = "cli-login-\(attemptID)"
        guard mkdirat(rootFD, dirName, 0o700) == 0 else {
            throw SafetyError("无法独占创建登录诊断目录。")
        }
        let subFD = openat(rootFD, dirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard subFD >= 0 else {
            _ = unlinkat(rootFD, dirName, AT_REMOVEDIR)
            throw SafetyError("无法校验登录诊断目录。")
        }
        defer { close(subFD) }
        var st = stat()
        guard fstat(subFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              fchmod(subFD, 0o700) == 0 else {
            _ = unlinkat(rootFD, dirName, AT_REMOVEDIR)
            throw SafetyError("登录诊断目录属性校验失败。")
        }
        let attemptDir = root.appendingPathComponent(dirName, isDirectory: true)
        return AttemptFiles(attemptID: attemptID,
                            directory: attemptDir,
                            rawLog: attemptDir.appendingPathComponent("raw.log"),
                            resultFile: attemptDir.appendingPathComponent("result.txt"))
    }

    /// Reads the fixed enum failure code from a per-attempt result file using `O_NOFOLLOW | O_NONBLOCK`
    /// (never blocks on FIFOs, rejects symlinks, hardlinks, and modes looser than `0600`).
    public static func readAttemptResult(from url: URL) -> FailureReason? {
        let target = url.standardizedFileURL
        let parent = target.deletingLastPathComponent()
        guard let dirFD = try? openVerifiedPrivateDirectory(parent, createIfMissing: false) else { return nil }
        defer { close(dirFD) }

        let fd = openat(dirFD, target.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == getuid(),
              (info.st_mode & 0o777) == 0o600,
              info.st_size > 0, info.st_size <= 256 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { return nil }
        let raw = String(decoding: buffer.prefix(count), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return FailureReason(rawValue: raw)
    }

    /// Safely unlinks both per-attempt files and removes the empty attempt directory via `unlinkat`.
    public static func cleanupAttemptFiles(_ files: AttemptFiles) {
        let attemptDir = files.directory.standardizedFileURL
        let root = attemptDir.deletingLastPathComponent()
        guard let rootFD = try? openVerifiedPrivateDirectory(root, createIfMissing: false) else { return }
        defer { close(rootFD) }
        let subFD = openat(rootFD, attemptDir.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if subFD >= 0 {
            defer { close(subFD) }
            var st = stat()
            if fstat(subFD, &st) == 0, st.st_uid == getuid() {
                for name in [files.rawLog.lastPathComponent, files.resultFile.lastPathComponent] {
                    var fst = stat()
                    if fstatat(subFD, name, &fst, AT_SYMLINK_NOFOLLOW) == 0, fst.st_uid == getuid() {
                        _ = unlinkat(subFD, name, 0)
                    }
                }
            }
        }
        _ = unlinkat(rootFD, attemptDir.lastPathComponent, AT_REMOVEDIR)
    }

    /// Secret-free classification of official Claude Code OAuth debug log markers.
    public static func classifyDebugLog(_ text: String) -> FailureReason? {
        let bounded = text.count > 65_536 ? String(text.suffix(65_536)) : text
        if bounded.contains("oauth_callback_account_on_hold") {
            return .accountOnHold
        }
        if bounded.contains("oauth_callback_state_mismatch") || bounded.contains("Invalid state parameter") {
            return .staleAuthorizationTab
        }
        if bounded.contains("oauth_callback_authorize_error") || bounded.contains("OAuthCallbackError")
            || bounded.contains("access_denied") {
            return .browserAuthorizationCanceled
        }
        if bounded.contains("oauth_pasted_code_refused") || bounded.contains("oauth_exchange_invalid_code") {
            return .codeRefused
        }
        if bounded.contains("oauth_callback_server_start_failed") {
            return .localCallbackUnavailable
        }
        if bounded.contains("cli_auth_login_not_saved") {
            return .keychainSaveFailed
        }
        let networkMarkers = [
            "ECONNRESET", "ECONNREFUSED", "ETIMEDOUT", "ERR_PROXY_TUNNEL",
            "AxiosError", "socket hang up", "status=502", "status=503",
        ]
        if networkMarkers.contains(where: { bounded.contains($0) }) {
            return .networkOrProxyInterrupted
        }
        return nil
    }
}
