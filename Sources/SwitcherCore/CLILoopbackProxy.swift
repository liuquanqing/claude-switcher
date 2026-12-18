import Foundation
import Darwin

/// Shared proxy policy for subscription launches and usage checks.
public struct CLILoopbackProxy: Equatable, Sendable {
    public let host: String
    public let port: Int
    public var url: String { "http://\(host):\(port)" }
    public init(host: String, port: Int) throws {
        guard host == "127.0.0.1", (1...65535).contains(port) else {
            throw SafetyError("需要有效的本机 HTTP 代理。")
        }
        self.host = host; self.port = port
    }
    public static func system(_ text: String) throws -> Self {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let pair = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2 { fields[pair[0]] = pair[1] }
        }
        for prefix in ["HTTPS", "HTTP"] where fields[prefix + "Enable"] == "1" {
            guard let host = fields[prefix + "Proxy"], let port = fields[prefix + "Port"].flatMap(Int.init) else {
                throw SafetyError("系统代理地址或端口不完整。")
            }
            return try Self(host: host == "localhost" ? "127.0.0.1" : host, port: port)
        }
        throw SafetyError("未发现本机 HTTP 代理。")
    }
    public func environment(_ inherited: [String: String], bypass: String = "", includeAllProxy: Bool = true) -> [String: String] {
        var env = inherited
        let keys = includeAllProxy
            ? ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"]
            : ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"]
        if !includeAllProxy { for key in Self.removedCLIKeys { env.removeValue(forKey: key) } }
        for key in keys { env[key] = url }
        for key in ["NO_PROXY", "no_proxy"] { env[key] = bypass }
        return env
    }

    public static let removedCLIKeys = ["ALL_PROXY", "all_proxy"]

    public func cliEnvironment(_ inherited: [String: String]) -> [String: String] {
        environment(inherited, bypass: "localhost,127.0.0.1,::1", includeAllProxy: false)
    }

    public static func current() throws -> Self {
        let (status, text) = try LocalCommand.run("/usr/sbin/scutil", ["--proxy"])
        guard status == 0 else { throw SafetyError("无法读取系统代理。") }
        return try system(text)
    }

    /// A local TCP handshake only. No credentials or application data are sent.
    /// The CLI route watchdog bounds the entire preflight, including both reads.
    static func checked() throws -> Self {
        let endpoint = try current()
        try endpoint.checkListener()
        return endpoint
    }

    func checkListener() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SafetyError("无法检查本机代理。") }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw SafetyError("无法检查本机代理。")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = UInt16(port).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return }
        // A dropped local SYN must not consume the route's five-second identity-check budget.
        let pending = errno == EINPROGRESS
        var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard pending, poll(&wait, 1, 350) == 1, wait.revents & Int16(POLLOUT) != 0,
              getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
            throw SafetyError("本机系统代理未连接，请检查代理后重试。")
        }
    }
}
