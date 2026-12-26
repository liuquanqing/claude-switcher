import Darwin
import Foundation

/// Runs the official `claude setup-token` in a private pseudo-terminal and hands back the token it
/// prints. The user approves the request in their own browser; nothing is copied or typed.
public enum CLIYearSignIn {
    public static let failed = SafetyError("没有取到一年期授权，请重试。原来的登录没有变化。")
    static let wrongPage = SafetyError("官方授权页没有锁定到当前账号的组织，已停止。请更新 Switcher 后重试。")
    static let timedOut = SafetyError("等待浏览器授权超时，请重试。原来的登录没有变化。")

    /// `setup-token` does not report whose token it printed, and the official CLI does not check the
    /// organization either. So the request itself must name the organization before any page opens.
    static func authorizationPage(_ text: String, organization: String) throws -> URL {
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 1, let page = URLComponents(string: String(lines[0])), page.scheme == "https",
              ["claude.com", "claude.ai"].contains(page.host ?? ""), page.port == nil, page.user == nil,
              page.path.hasSuffix("/oauth/authorize"), let url = page.url else { throw wrongPage }
        func only(_ name: String) -> String? {
            let values = (page.queryItems ?? []).filter { $0.name == name }
            return values.count == 1 ? values[0].value : nil
        }
        guard only("orgUUID")?.lowercased() == organization.lowercased(), only("scope") == "user:inference",
              let back = only("redirect_uri").flatMap(URLComponents.init(string:)),
              back.scheme == "http", back.host == "localhost" else { throw wrongPage }
        return url
    }

    /// Accepts one complete token only. A half-read screen or a second token is never a result.
    static func token(in screen: Data) -> String? {
        let text = String(decoding: screen, as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;:?<=>]*[ -/]*[@-~]", with: "", options: .regularExpression)
        guard let pattern = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_-])sk-ant-oat01-[A-Za-z0-9_-]+(?=\\s)") else { return nil }
        let found = Set(pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } })
        guard found.count == 1, let token = found.first, CLIYearLogin.isToken(token) else { return nil }
        return token
    }

    /// `environment` already carries the checked proxy and no other authentication.
    public static func run(executable: URL, environment: [String: String], identity: CLIIdentity,
                           timeout: TimeInterval = 600, track: @escaping @Sendable (Int32, Bool) -> Void = { _, _ in },
                           open: @escaping @Sendable (URL) async -> Bool) async throws -> String {
        guard identity.isComplete, let organization = identity.organizationID, UUID(uuidString: organization) != nil else {
            throw SafetyError("当前账号的组织还没有确认，暂时不能做一年期授权。")
        }
        try Task.checkCancellation()
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("switcher-year-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        // The official CLI hands its page to BROWSER. Ours only writes the address down, so the
        // organization is checked before the page is shown.
        let page = directory.appendingPathComponent("page"), browser = directory.appendingPathComponent("browser")
        try Data("#!/bin/sh\nd=${0%/*}\nprintf '%s\\n' \"$@\" > \"$d/page.part\" && /bin/mv \"$d/page.part\" \"$d/page\"\n".utf8).write(to: browser)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: browser.path)

        var master: Int32 = -1, slave: Int32 = -1
        // Wide enough that the token is never wrapped.
        var size = winsize(ws_row: 60, ws_col: 500, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw failed }
        defer { Darwin.close(master) }
        guard fcntl(master, F_SETFD, FD_CLOEXEC) == 0, fcntl(slave, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK) == 0 else {
            Darwin.close(slave); throw failed
        }
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--setting-sources", "", "--settings",
                             String(decoding: try CLIJSON.encode(["forceLoginOrgUUID": organization]), as: UTF8.self), "setup-token"]
        // Its own empty folder: the account's saved login and settings are neither read nor changed.
        process.environment = environment.merging(["CLAUDE_CONFIG_DIR": directory.appendingPathComponent("config").path,
            "BROWSER": browser.path, "TERM": "xterm-256color", "DISABLE_AUTOUPDATER": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"]) { $1 }
        process.currentDirectoryURL = directory
        process.standardInput = terminal; process.standardOutput = terminal; process.standardError = terminal
        do { try process.run() } catch { Darwin.close(slave); throw failed }
        Darwin.close(slave)
        track(process.processIdentifier, true)
        defer { stop(process); track(process.processIdentifier, false) }

        var screen = Data(), opened = false
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            try Task.checkCancellation()
            let running = process.isRunning
            drain(master, into: &screen)
            if !opened, let address = try? String(contentsOf: page, encoding: .utf8) {
                let url = try authorizationPage(address, organization: organization)
                guard await open(url) else { throw SafetyError("无法打开浏览器，请重试。") }
                opened = true
            }
            if let token = token(in: screen) {
                // Without our page check nothing ties this token to the account.
                guard opened else { throw wrongPage }
                return token
            }
            guard running else { throw failed }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw timedOut }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private static func drain(_ fd: Int32, into data: inout Data) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 { data.append(contentsOf: bytes.prefix(count)); continue }
            if count < 0, errno == EINTR { continue }
            break
        }
        if data.count > 262_144 { data.removeFirst(data.count - 262_144) }
    }

    /// Only the helper started above. It is gone before its folder is removed and before the app may quit.
    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        for _ in 0..<40 where process.isRunning { usleep(50_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}
