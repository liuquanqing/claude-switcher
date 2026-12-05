import Foundation

/// Each account's CLI login lives in exactly one directory. Switching accounts only changes which
/// directory new `claude` processes use; no OAuth credential is ever copied, backed up or moved.
/// Refresh credentials rotate on use, so any second copy would be invalidated by the first refresh.
public enum CLIRoute {
    public struct Resolution: Equatable, Sendable {
        public let choice: CLIBindingChoice
        public let directory: URL
        public init(choice: CLIBindingChoice, directory: URL) { self.choice = choice; self.directory = directory }
        /// Exact text written to the route file read by the shell hook.
        public var fileContents: String { directory.standardizedFileURL.path }
    }

    /// Pure resolution from local, non-secret observations.
    /// Order: explicit binding; an isolated directory already holding this account; the default
    /// directory already holding this account; an existing isolated directory; a new isolated directory.
    public static func resolve(identity: CLIIdentity, binding: CLIBinding?, home: URL,
                               keyedIsolated: URL, keyedExists: Bool,
                               legacyIsolated: URL?, legacyExists: Bool,
                               isolatedMetadata: CLIIdentity?, defaultMetadata: CLIIdentity?) -> Resolution {
        let defaultDirectory = home.appendingPathComponent(".claude", isDirectory: true)
        if let binding, binding.identity.samePrincipal(as: identity) {
            return Resolution(choice: binding.choice,
                              directory: binding.choice == .defaultLogin ? defaultDirectory : binding.directory)
        }
        let existingIsolated: URL? = keyedExists ? keyedIsolated : (legacyExists ? legacyIsolated : nil)
        if let existingIsolated, isolatedMetadata?.samePrincipal(as: identity) == true {
            return Resolution(choice: .isolated, directory: existingIsolated)
        }
        if defaultMetadata?.samePrincipal(as: identity) == true {
            return Resolution(choice: .defaultLogin, directory: defaultDirectory)
        }
        return Resolution(choice: .isolated, directory: existingIsolated ?? keyedIsolated)
    }
}
