import Foundation
import Security
import ISRCResolver

public enum MusicUserError: Error, Equatable {
    case noUserToken
    case keychain(Int32)
    /// 403 from the Apple Music API: Music-User-Token missing/expired/revoked, or no active subscription.
    case forbidden
    case developerTokenRejected
    case rateLimited(retryAfter: TimeInterval?)
    case server(Int)
    case malformedResponse
}

/// Where the Music User Token lives. It is a credential: Keychain, never a file in the repo.
public protocol UserTokenStore: Sendable {
    func load() throws -> String?
    func save(_ token: String) throws
    func delete() throws
    /// Is something stored? Must not read the secret itself: reading another program's Keychain item makes macOS ask for the login password.
    func exists() -> Bool
}

public extension UserTokenStore {
    func exists() -> Bool { ((try? load()) ?? nil).map { !$0.isEmpty } ?? false }
}

public struct KeychainUserTokenStore: UserTokenStore {
    public let service: String
    public let account: String

    public init(service: String = "com.melodiniq.musickit", account: String = "music-user-token") {
        self.service = service; self.account = account
    }

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() throws -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        guard st == errSecSuccess, let d = out as? Data else { throw MusicUserError.keychain(st) }
        return String(data: d, encoding: .utf8)
    }

    /// Attributes only (no `kSecReturnData`): never triggers an access prompt.
    public func exists() -> Bool {
        var q = base
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    public func save(_ token: String) throws {
        try delete()
        var q = base
        q[kSecValueData as String] = Data(token.utf8)
        let st = SecItemAdd(q as CFDictionary, nil)
        guard st == errSecSuccess else { throw MusicUserError.keychain(st) }
    }

    public func delete() throws {
        let st = SecItemDelete(base as CFDictionary)
        guard st == errSecSuccess || st == errSecItemNotFound else { throw MusicUserError.keychain(st) }
    }
}

/// Remembers a successfully loaded secret for the life of the process, so each secret costs at most one Keychain read
/// (and so at most one permission prompt, ever, if the user has not chosen "Always Allow").
public final class CachedUserTokenStore: UserTokenStore, @unchecked Sendable {
    private let base: UserTokenStore
    private let lock = NSLock()
    private var cached: String?

    public init(_ base: UserTokenStore) { self.base = base }

    public func load() throws -> String? {
        lock.lock(); let hit = cached; lock.unlock()
        if let hit { return hit }
        let value = try base.load()
        if let value { lock.lock(); cached = value; lock.unlock() }
        return value
    }

    public func save(_ token: String) throws { try base.save(token); lock.lock(); cached = token; lock.unlock() }
    public func delete() throws { try base.delete(); lock.lock(); cached = nil; lock.unlock() }
    public func exists() -> Bool { lock.lock(); let hit = cached != nil; lock.unlock(); return hit || base.exists() }
}

public final class InMemoryUserTokenStore: UserTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    public init(token: String? = nil) { self.token = token }
    public func load() throws -> String? { lock.lock(); defer { lock.unlock() }; return token }
    public func save(_ token: String) throws { lock.lock(); self.token = token; lock.unlock() }
    public func delete() throws { lock.lock(); token = nil; lock.unlock() }
}

public enum UserToken {
    /// `MELODINIQ_AM_USER_TOKEN` (or `APPLE_MUSIC_USER_TOKEN`) overrides the Keychain, for debugging.
    public static func resolve(env: [String: String] = ProcessInfo.processInfo.environment,
                               store: UserTokenStore = KeychainUserTokenStore()) throws -> String {
        if let t = MelodiniqEnv.get("USER_TOKEN", env) { return t }
        if let t = try store.load(), !t.isEmpty { return t }
        throw MusicUserError.noUserToken
    }
}
