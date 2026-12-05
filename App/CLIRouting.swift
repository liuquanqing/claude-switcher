import Foundation
import SwitcherCore

/// Directory routing: the only state Switcher writes when the desktop account changes is a
/// one-line file naming the current account's CLI directory. The user's shell hook
/// (~/.zshenv) exports CLAUDE_CONFIG_DIR from it for new `claude` processes.
@MainActor extension Store {
    var cliRoutingEnabled: Bool { !isDemo }
    var cliRouteFile: URL { protection.files.directory.appendingPathComponent("current-cli-dir") }

    func currentCLIRoute() -> CLIRoute.Resolution? {
        guard protection.desktopScope == .subscription,
              let identity = active?.snapshot?.identity, identity.isComplete else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let keyed = try? CLIBinding.directory(for: .isolated, identity: identity, home: home) else { return nil }
        let repository = CLIBindingRepository(file: protection.files.directory.appendingPathComponent("cli-bindings.json"), home: home)
        let legacy = ProfileTransaction.validName(current)
            ? home.appendingPathComponent(".claude-switcher-cli", isDirectory: true).appendingPathComponent(current, isDirectory: true) : nil
        func metadata(_ url: URL) -> CLIIdentity? {
            (try? Data(contentsOf: url)).flatMap { try? CLIIdentity.metadata(CLIJSON.field($0, key: "oauthAccount")) }
        }
        let fm = FileManager.default
        let keyedExists = fm.fileExists(atPath: keyed.path)
        let legacyExists = legacy.map { fm.fileExists(atPath: $0.path) } ?? false
        let isolatedDirectory = keyedExists ? keyed : (legacyExists ? legacy : nil)
        return CLIRoute.resolve(identity: identity, binding: try? repository.load(identity), home: home,
                                keyedIsolated: keyed, keyedExists: keyedExists,
                                legacyIsolated: legacy, legacyExists: legacyExists,
                                isolatedMetadata: isolatedDirectory.flatMap { metadata($0.appendingPathComponent(".claude.json")) },
                                defaultMetadata: metadata(claudeJSON))
    }

    /// Writes the route only when it changes. Without a confirmed current identity, or when a
    /// directory fails validation, the route falls back to the default directory so new processes
    /// never keep using the previous account's own directory.
    @discardableResult
    func updateCLIRoute() -> CLIRoute.Resolution? {
        guard cliRoutingEnabled else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultContents = home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL.path
        var contents = defaultContents
        var route: CLIRoute.Resolution?
        if protection.desktopScope == .subscription, let resolved = currentCLIRoute(),
           let identity = active?.snapshot?.identity {
            let candidate = CLIBinding(identity: identity, choice: resolved.choice, directory: resolved.directory)
            if (try? candidate.validate(home: home)) != nil {
                if resolved.choice == .isolated, !FileManager.default.fileExists(atPath: resolved.directory.path) {
                    try? FileManager.default.createDirectory(at: resolved.directory, withIntermediateDirectories: true,
                                                             attributes: [.posixPermissions: 0o700])
                }
                if resolved.choice == .defaultLogin || (try? candidate.validate(home: home)) != nil {
                    route = resolved
                    contents = resolved.fileContents
                }
            }
        }
        let existing = try? String(contentsOf: cliRouteFile, encoding: .utf8)
        if existing != contents {
            try? FileManager.default.createDirectory(at: cliRouteFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? CLIPrivateFile.write(Data(contents.utf8), to: cliRouteFile)
        }
        return route
    }
}
