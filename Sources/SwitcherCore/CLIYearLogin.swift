import Foundation
import LocalAuthentication
import Security

/// The one-year login from the official `claude setup-token`, one per account and organization.
/// The token stays in the user's default keychain, where the official CLI keeps its own login, and reaches only the environment of the `claude` being
/// started. It is never written to a file, a log, a script or a command line.
public enum CLIYearLogin {
    public static let environmentKey = "CLAUDE_CODE_OAUTH_TOKEN"
    static let service = "Claude Switcher One-Year Terminal Login"

    /// Readable without decrypting the token.
    public struct Info: Codable, Equatable, Sendable {
        public let createdAt: Date
        public let expiresAt: Date
        public init(createdAt: Date) {
            self.createdAt = createdAt
            expiresAt = createdAt.addingTimeInterval(365 * 86400)
        }
        public func isUsable(now: Date = Date()) -> Bool { now < expiresAt }
    }

    static func isToken(_ value: String) -> Bool {
        value.range(of: "^sk-ant-oat01-[A-Za-z0-9_-]{40,400}$", options: .regularExpression) != nil
    }

    /// Injected in tests. Shipped code always uses the keychain.
    public struct Store: Sendable {
        public var info: @Sendable (CLIIdentity) throws -> Info?
        public var token: @Sendable (CLIIdentity) throws -> String?
        public var save: @Sendable (CLIIdentity, String, Info) throws -> Void
        /// Throws when there was nothing to remove, so the user is never told that something is gone.
        public var remove: @Sendable (CLIIdentity) throws -> Void
        /// What `info` reports can only be used while this passes.
        public var requireUnlocked: @Sendable () throws -> Void
        public init(info: @escaping @Sendable (CLIIdentity) throws -> Info?,
                    token: @escaping @Sendable (CLIIdentity) throws -> String?,
                    save: @escaping @Sendable (CLIIdentity, String, Info) throws -> Void,
                    remove: @escaping @Sendable (CLIIdentity) throws -> Void,
                    requireUnlocked: @escaping @Sendable () throws -> Void = {}) {
            self.info = info; self.token = token; self.save = save; self.remove = remove
            self.requireUnlocked = requireUnlocked
        }

        public static let none = Store(info: { _ in nil }, token: { _ in nil },
            save: { _, _, _ in throw unavailable }, remove: { _ in throw unavailable })

        public static let keychain = keychain(search: nil)

        /// Tests pass a temporary keychain file; shipped code always uses the user's default one.
        static func keychain(search: SecKeychain?) -> Store {
            let scope = Keychain(file: search)
            return Store(info: { identity in
            try scope.read(identity, returning: kSecReturnAttributes).map { try record(in: $0) }
        }, token: { identity in
            guard let attributes = try scope.read(identity, returning: kSecReturnAttributes),
                  try record(in: attributes).isUsable() else { return nil }
            guard let data = try scope.read(identity, returning: kSecReturnData) as? Data,
                  let token = String(data: data, encoding: .utf8), isToken(token) else { throw unavailable }
            return token
        }, save: { identity, token, info in
            guard isToken(token) else { throw unavailable }
            let values: [String: Any] = [kSecValueData as String: Data(token.utf8),
                                         kSecAttrGeneric as String: try JSONEncoder().encode(info)]
            let query = try scope.query(identity)
            var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound {
                let item = try scope.newItem(identity).merging(values) { $1 }
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw unavailable }
        }, remove: { identity in
            let status = SecItemDelete(try scope.query(identity) as CFDictionary)
            guard status != errSecItemNotFound else { throw missing }
            guard status == errSecSuccess else { throw unavailable }
        }, requireUnlocked: { try scope.requireUnlocked() })
        }
    }

    static let missing = SafetyError("没有找到要移除的授权，请重新打开这个窗口核对。")
    static let unavailable = SafetyError("钥匙串里的一年期授权暂时读写不了，请解锁钥匙串后重试。")

    /// Every operation, including the lock check, names the same single keychain. Searching the whole
    /// list could otherwise read one keychain after checking another.
    private struct Keychain: @unchecked Sendable {
        let file: SecKeychain?

        private func target() throws -> SecKeychain {
            if let file { return file }
            var found: SecKeychain?
            guard SecKeychainCopyDefault(&found) == errSecSuccess, let found else { throw unavailable }
            return found
        }

        private func item(_ identity: CLIIdentity) throws -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
             kSecAttrAccount as String: try CLIBinding.key(identity)]
        }

        func query(_ identity: CLIIdentity) throws -> [String: Any] {
            try item(identity).merging([kSecMatchSearchList as String: [try target()]]) { $1 }
        }

        func newItem(_ identity: CLIIdentity) throws -> [String: Any] {
            try item(identity).merging([kSecAttrLabel as String: service, kSecUseKeychain as String: try target()]) { $1 }
        }

        func requireUnlocked() throws {
            var state = SecKeychainStatus()
            guard SecKeychainGetStatus(try target(), &state) == errSecSuccess, state & kSecUnlockStateStatus != 0 else { throw unavailable }
        }

        /// A launch and a background refresh must never raise a keychain prompt.
        /// The no-interface flags below do not cover a locked keychain, which asks for its password.
        /// Attributes stay readable while it is locked, so an account without a one-year login never depends on it.
        func read(_ identity: CLIIdentity, returning kind: CFString) throws -> CFTypeRef? {
            if kind == kSecReturnData { try requireUnlocked() }
            let context = LAContext()
            context.interactionNotAllowed = true
            var query = try query(identity)
            query[kind as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = context
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let result else { throw unavailable }
            return result
        }
    }

    private static func record(in attributes: CFTypeRef) throws -> Info {
        guard let data = (attributes as? [String: Any])?[kSecAttrGeneric as String] as? Data,
              let info = try? JSONDecoder().decode(Info.self, from: data) else { throw unavailable }
        return info
    }
}
