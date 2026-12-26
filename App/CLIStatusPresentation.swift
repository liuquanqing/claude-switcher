import Foundation
import SwitcherCore

/// Last completed observation of the default saved login; never a launch or sync authorization.
struct CLIStatusPresentation: Equatable, Sendable {
    var status: CLILoginStatus = .unverified
    var profile: String?
    var email: String?
    var identity: CLIIdentity?
    var detail: String?
    var expectedEnd: Date?
    /// Signed in with the one-year authorization kept in the keychain.
    var usesYearLogin = false
    var checkedBinding: CLIBinding?
    var originalRoute: CLIRoute.Resolution?
    /// Where the official CLI reported nobody signed in.
    var signedOutDirectory: URL?
    var standaloneVerified = false
    /// Saved identity metadata alone is not a completed login check.
    var metadataOnly = false
    /// The local report could not be read this round; keep the last completed observation.
    var transientFailure = false
}

/// Only interprets the official CLI's local report. No token, Keychain or network
/// dependency belongs here; this result cannot authorize a linked switch.
extension CLIStatusPresentation {
    static func localReport(_ report: CLIReportedStatus, expectedDirectory: URL,
                            configuration: AuthenticationConfiguration) -> (presentation: Self, defaultSubscription: Bool) {
        var result = Self()
        guard !configuration.malformed else {
            result.detail = "默认 CLI 配置无法读取。"; return (result, false)
        }
        guard report.usesConfigurationDirectory(expectedDirectory), !configuration.customDirectory else {
            result.status = .unsupportedStorage; result.detail = "CLI 使用其他配置目录。"; return (result, false)
        }
        guard report.loggedIn else {
            guard report.authMethod == "none" || report.authMethod == "claude.ai" else {
                result.status = .otherAuthentication; return (result, false)
            }
            result.status = .needsLogin; result.detail = "当前账号的终端未登录。"; return (result, false)
        }
        guard report.authMethod == "claude.ai", !configuration.otherAuthentication else {
            result.status = .otherAuthentication; result.detail = "CLI 使用 API 或其他认证来源。"; return (result, false)
        }
        result.status = .reported; result.email = report.identity.email; result.identity = report.identity
        result.detail = "官方 CLI 报告已登录；尚未验证在线有效性。"
        return (result, true)
    }
}
