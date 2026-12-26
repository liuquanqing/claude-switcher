import Foundation
@_spi(LaunchFixture) import SwitcherCore

// The fixture never queries Launch Services, running applications or system policy files.
let env = ProcessInfo.processInfo.environment
guard CommandLine.arguments.dropFirst().first == "--switcher-cli-route",
      let home = env["HOME"], env["FIXTURE_HOME"] == home,
      [home + "/.local/bin/claude", home + "/my launcher"].contains(CommandLine.arguments.dropFirst(2).first) else { exit(78) }
CLILaunchRoute.run(version: {
    if env["FIXTURE_WINDOWS"] == "2" { throw SafetyError("桌面实例冲突") }
    return env["FIXTURE_VERSION"] ?? "19.9903.1"
}, settings: URL(fileURLWithPath: home).appendingPathComponent("policy.json"), proxy: {
    let path = URL(fileURLWithPath: home).appendingPathComponent("proxy")
    if FileManager.default.fileExists(atPath: path.path) {
        return try CLILoopbackProxy.system(String(contentsOf: path, encoding: .utf8))
    }
    return try CLILoopbackProxy(host: "127.0.0.1", port: 9876)
}, yearLogin: { identity in
    // Stands in for the keychain: one file per account and organization in the temporary HOME.
    let name = "year-\(identity.accountID ?? "")-\(identity.organizationID ?? "")"
    guard let text = try? String(contentsOf: URL(fileURLWithPath: home).appendingPathComponent(name), encoding: .utf8) else { return nil }
    if text == "locked" { throw SafetyError("钥匙串暂不可读") }
    return text
})
