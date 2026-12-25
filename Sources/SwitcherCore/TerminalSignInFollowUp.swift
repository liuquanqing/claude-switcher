import Foundation

/// Decides when a new desktop sign-in should continue with the terminal's own official sign-in.
/// Holds account IDs only. It never carries, copies or derives a credential.
public struct TerminalSignInFollowUp: Equatable, Sendable {
    /// Opening a browser long after the desktop sign-in would be a surprise, so an unmet request lapses.
    public static let lifetime: TimeInterval = 15 * 60

    public enum Terminal: Equatable, Sendable { case signedOut, signedIn, unknown, notOurs }
    public enum Step: Equatable, Sendable { case none, wait, start }

    public private(set) var pending: String?
    private var pendingSince = Date.distantPast
    /// Accounts already offered automatic sign-in. Cleared by a verified terminal login,
    /// so an ignored or cancelled page is never reopened by itself.
    public private(set) var offered: Set<String>

    public init(offered: Set<String> = []) { self.offered = Set(offered.map(Self.key)) }

    private static func key(_ account: String) -> String { account.lowercased() }

    /// `previous` is nil for the first observation after launch, which is existing state rather than a new sign-in.
    public mutating func observeDesktop(previous: (account: String?, signedIn: Bool)?,
                                        account: String?, signedIn: Bool, now: Date = Date()) {
        guard let previous else { return }
        guard let account, !account.isEmpty, signedIn else { pending = nil; return }
        let id = Self.key(account)
        if let pending, pending != id { self.pending = nil }
        guard !previous.signedIn || previous.account.map(Self.key) != id, !offered.contains(id) else { return }
        pending = id
        pendingSince = now
    }

    public mutating func next(account: String?, terminal: Terminal, now: Date = Date()) -> Step {
        guard let pending else { return .none }
        guard now.timeIntervalSince(pendingSince) <= Self.lifetime else { self.pending = nil; return .none }
        // The verified desktop identity can lag behind the sign-in that produced it.
        guard let account, Self.key(account) == pending else { return .wait }
        switch terminal {
        case .unknown: return .wait
        case .signedOut: return .start
        case .signedIn, .notOurs: self.pending = nil; return .none
        }
    }

    /// One attempt per request. Only a page that really opened counts as offered.
    public mutating func didAttempt(account: String, opened: Bool) {
        pending = nil
        if opened { offered.insert(Self.key(account)) }
    }

    public mutating func didVerifyTerminal(account: String) {
        let id = Self.key(account)
        offered.remove(id)
        if pending == id { pending = nil }
    }
}
