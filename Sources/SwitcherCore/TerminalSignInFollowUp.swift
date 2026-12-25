import Foundation

/// Decides when a new desktop sign-in should continue with the terminal's own official sign-in.
/// Holds account IDs only. It never carries, copies or derives a credential.
public struct TerminalSignInFollowUp: Equatable, Sendable {
    /// Opening a browser long after the desktop sign-in would be a surprise, so an unmet request lapses.
    public static let lifetime: TimeInterval = 15 * 60

    public enum Terminal: Equatable, Sendable { case signedOut, signedIn, unknown, notOurs }
    public enum Step: Equatable, Sendable { case none, wait, start }

    public private(set) var pending: String?
    /// Last readable desktop state. Unreadable files leave it untouched.
    private var desktop: Desktop?
    private struct Desktop: Equatable, Sendable { let account: String?; let signedIn: Bool }
    private var pendingSince = Date.distantPast
    /// A saved identity may name an organization the desktop has since left, even when the account ID
    /// is unchanged. It counts only for the exact desktop login that confirmed it after the event.
    private var verifiedRevision: String?
    public var awaitsDesktopIdentity: Bool { pending != nil && verifiedRevision == nil }
    /// Accounts already offered automatic sign-in. Cleared by a verified terminal login,
    /// so an ignored or cancelled page is never reopened by itself.
    public private(set) var offered: Set<String>

    public init(offered: Set<String> = []) { self.offered = Set(offered.map(Self.key)) }

    private static func key(_ account: String) -> String { account.lowercased() }

    /// The first observation after launch is existing state, not a new sign-in.
    /// `signedIn` is nil when the desktop configuration could not be read. `switched` marks a switch
    /// completed by this app, which is an event even when nothing readable came before it.
    public mutating func observeDesktop(account: String?, signedIn: Bool?, switched: Bool = false, now: Date = Date()) {
        guard let signedIn else { return }
        let previous = desktop ?? (switched ? Desktop(account: nil, signedIn: true) : nil)
        let current = account.flatMap { $0.isEmpty ? nil : Self.key($0) }
        desktop = Desktop(account: current, signedIn: signedIn)
        guard let previous else { return }
        guard let id = current, signedIn else { pending = nil; return }
        if let pending, pending != id { self.pending = nil }
        guard !previous.signedIn || previous.account != id, !offered.contains(id) else { return }
        pending = id
        pendingSince = now
        verifiedRevision = nil
    }

    /// The desktop login identified by `revision` was just confirmed to belong to `account`.
    public mutating func didVerifyDesktop(account: String, revision: String) {
        if pending == Self.key(account) { verifiedRevision = revision }
    }

    /// Whether the request still rests on the desktop login that is on disk right now.
    public func isVerified(account: String?, revision: String?) -> Bool {
        guard let account, let revision else { return false }
        return pending == Self.key(account) && verifiedRevision == revision
    }

    /// `revision` identifies the desktop login on disk right now.
    public mutating func next(account: String?, revision: String?, terminal: Terminal, now: Date = Date()) -> Step {
        guard let pending else { return .none }
        guard now.timeIntervalSince(pendingSince) <= Self.lifetime else { self.pending = nil; return .none }
        // The verified desktop identity can lag behind the sign-in that produced it.
        if verifiedRevision != revision { verifiedRevision = nil }
        guard let account, Self.key(account) == pending, verifiedRevision != nil else { return .wait }
        switch terminal {
        case .unknown: return .wait
        case .signedOut: return .start
        case .signedIn, .notOurs: self.pending = nil; return .none
        }
    }

    /// Settles this account's request only; a late result never drops a newer account's request.
    public mutating func didAttempt(account: String, opened: Bool) {
        let id = Self.key(account)
        if pending == id { pending = nil }
        if opened { offered.insert(id) }
    }

    public mutating func didVerifyTerminal(account: String) {
        let id = Self.key(account)
        offered.remove(id)
        if pending == id { pending = nil }
    }
}
