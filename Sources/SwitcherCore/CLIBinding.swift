import Foundation
import CryptoKit

public enum CLIBindingChoice: String, Codable, Sendable { case defaultLogin, isolated }

public struct CLIBinding: Codable, Equatable, Sendable {
    public let identity: CLIIdentity
    public let choice: CLIBindingChoice
    public let directory: URL
    public init(identity: CLIIdentity, choice: CLIBindingChoice, directory: URL) {
        self.identity = identity; self.choice = choice; self.directory = directory
    }
    public static func key(_ identity: CLIIdentity) throws -> String {
        guard identity.isComplete else { throw SafetyError("桌面账号身份尚未确认，不能建立 CLI 关联。") }
        func canonical(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return UUID(uuidString: trimmed)?.uuidString.lowercased() ?? trimmed
        }
        let normalized = canonical(identity.accountID!) + "\n" + canonical(identity.organizationID!)
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public static func directory(for choice: CLIBindingChoice, identity: CLIIdentity, home: URL) throws -> URL {
        if choice == .defaultLogin { return home.appendingPathComponent(".claude", isDirectory: true) }
        return home.appendingPathComponent(".claude-switcher-cli", isDirectory: true)
            .appendingPathComponent(try key(identity), isDirectory: true)
    }
    public func validate(home: URL) throws {
        let expected = try Self.directory(for: choice, identity: identity, home: home).standardizedFileURL
        let legacyOwnedDirectory = choice == .isolated
            && directory.deletingLastPathComponent().standardizedFileURL.path == home.appendingPathComponent(".claude-switcher-cli").standardizedFileURL.path
            && ProfileTransaction.validName(directory.lastPathComponent)
            && FileManager.default.fileExists(atPath: directory.path)
        guard directory.isFileURL, directory.standardizedFileURL.path == expected.path || legacyOwnedDirectory else {
            throw SafetyError("CLI 关联目录无法确认，原登录和历史保持原样。")
        }
        let paths = choice == .defaultLogin ? [directory] : [directory.deletingLastPathComponent(), directory]
        for path in paths {
            do {
                let values = try path.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw SafetyError("CLI 目录不是普通目录，未打开或迁移登录。")
                }
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
        }
    }
}

/// Own metadata only: no tokens, login backups or session contents are stored here.
public struct CLIBindingRepository {
    public let file: URL
    public let home: URL
    public init(file: URL, home: URL) { self.file = file; self.home = home }
    private func read() throws -> [String: CLIBinding] {
        do { return try JSONDecoder().decode([String: CLIBinding].self, from: Data(contentsOf: file)) }
        catch let e as CocoaError where e.code == .fileNoSuchFile || e.code == .fileReadNoSuchFile { return [:] }
    }
    /// A directory already assigned to another account stays unavailable, even if the
    /// browser just signed this account into that directory. Never adopt a foreign hash.
    public func permits(_ binding: CLIBinding) throws -> Bool {
        try binding.validate(home: home)
        let path = binding.directory.standardizedFileURL.path
        let key = try CLIBinding.key(binding.identity)
        if binding.choice == .isolated {
            let name = binding.directory.lastPathComponent
            if name.count == 64 && name.allSatisfy({ $0.isHexDigit }) && name != key { return false }
        }
        return try !read().contains { otherKey, other in
            otherKey != key && other.directory.standardizedFileURL.path.caseInsensitiveCompare(path) == .orderedSame
        }
    }

    public func load(_ identity: CLIIdentity) throws -> CLIBinding? {
        guard let result = try read()[CLIBinding.key(identity)] else { return nil }
        guard result.identity.samePrincipal(as: identity) else { throw SafetyError("CLI 关联身份不一致，未打开。") }
        guard try permits(result) else { throw SafetyError("该终端目录已关联其他账号，请检查账号归属。") }
        return result
    }
    public func save(_ binding: CLIBinding) throws {
        guard try permits(binding) else { throw SafetyError("该终端目录已关联其他账号，请检查账号归属。") }
        var bindings = try read()
        bindings[try CLIBinding.key(binding.identity)] = binding
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(bindings).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

public enum CLIBindingStatus: Equatable, Sendable { case matched, notLoggedIn, different, unconfirmed }

/// A local metadata observation. It never proves that saved tokens remain valid.
public enum CLILocalRecord: Equatable, Sendable {
    case sameAccount(CLIBindingChoice)
    case differentAccount
    case notPrepared
    case unconfirmed
}

public enum CLILocalRecordPolicy {
    public static func assess(binding: CLIBinding?, bindingMetadata: CLIIdentity?,
                              defaultMetadata: CLIIdentity?, isolatedMetadata: CLIIdentity?,
                              expected: CLIIdentity, isolatedSignedOut: Bool = false,
                              hasOwnLogin: Bool = false) -> CLILocalRecord {
        guard expected.isComplete else { return .unconfirmed }
        // A signed-out directory can still name the account that used it before. That is
        // leftover text, not another account's login.
        func leftover(_ metadata: CLIIdentity?) -> Bool {
            isolatedSignedOut && metadata?.isComplete == true && metadata?.samePrincipal(as: expected) == false
        }
        if let binding {
            guard binding.identity.samePrincipal(as: expected) else { return .unconfirmed }
            // A one-year login writes no account into its folder.
            if hasOwnLogin, bindingMetadata == nil { return .sameAccount(binding.choice) }
            guard let bindingMetadata, bindingMetadata.isComplete else { return .unconfirmed }
            if binding.choice == .isolated, leftover(bindingMetadata) { return .notPrepared }
            return bindingMetadata.samePrincipal(as: expected) ? .sameAccount(binding.choice) : .differentAccount
        }
        let isolatedMetadata = leftover(isolatedMetadata) ? nil : isolatedMetadata
        // With a login of its own this account never uses the shared folder, so whoever is there does not matter.
        let defaultMetadata = hasOwnLogin && defaultMetadata?.samePrincipal(as: expected) != true ? nil : defaultMetadata
        if isolatedMetadata?.samePrincipal(as: expected) == true { return .sameAccount(.isolated) }
        // The route stops at another account in this account's own folder before it looks at the shared one.
        if hasOwnLogin, isolatedMetadata?.isComplete == true { return .differentAccount }
        if defaultMetadata?.samePrincipal(as: expected) == true { return .sameAccount(.defaultLogin) }
        if isolatedMetadata != nil && isolatedMetadata?.isComplete != true { return .unconfirmed }
        if defaultMetadata != nil && defaultMetadata?.isComplete != true { return .unconfirmed }
        if isolatedMetadata?.isComplete == true || defaultMetadata?.isComplete == true { return .differentAccount }
        return hasOwnLogin ? .sameAccount(.isolated) : .notPrepared
    }
}

public enum CLIBindingPolicy {
    public static func assess(_ report: CLIReportedStatus, binding: CLIBinding, metadata: CLIIdentity?) -> CLIBindingStatus {
        guard report.usesConfigurationDirectory(binding.directory) else { return .unconfirmed }
        guard report.loggedIn else { return ["none", "claude.ai"].contains(report.authMethod) ? .notLoggedIn : .unconfirmed }
        guard report.authMethod == "claude.ai" else { return .unconfirmed }
        let identity = report.savedRecord(matching: metadata) ?? report.identity
        guard identity.isComplete else { return .unconfirmed }
        return identity.samePrincipal(as: binding.identity) ? .matched : .different
    }
}
