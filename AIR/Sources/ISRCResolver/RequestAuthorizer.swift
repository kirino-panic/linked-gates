import Foundation

/// How a request to the Apple Music API gets its credentials.
/// - `JWTAuthorizer`: signs a developer token from a MusicKit `.p8` key (developer/CLI mode).
/// - `NativeAuthorizer`: adds nothing; Apple's MusicKit framework attaches the developer and user tokens itself (the shipping path).
public protocol RequestAuthorizer: Sendable {
    /// `needsUser` is true for `/v1/me/...` endpoints.
    func authorize(_ request: URLRequest, needsUser: Bool) async throws -> URLRequest
    /// The API said 401: drop any cached credential so the next request mints a fresh one.
    func tokenRejected()
}

public extension RequestAuthorizer { func tokenRejected() {} }

public enum AuthorizationError: Error, Equatable, Sendable { case missingUserToken }

public final class JWTAuthorizer: RequestAuthorizer, @unchecked Sendable {
    private let generator: DeveloperTokenGenerator
    private let userToken: String?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: (value: String, expires: Date)?

    public init(generator: DeveloperTokenGenerator, userToken: String? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.generator = generator; self.userToken = userToken; self.now = now
    }

    private func bearer() throws -> String {
        lock.lock(); defer { lock.unlock() }
        let t = now()
        if let c = cached, c.expires.timeIntervalSince(t) > 3600 { return c.value }
        let fresh = try generator.token(now: t)
        cached = (fresh.token, fresh.expires)
        return fresh.token
    }

    public func authorize(_ request: URLRequest, needsUser: Bool) async throws -> URLRequest {
        var r = request
        r.setValue("Bearer \(try bearer())", forHTTPHeaderField: "Authorization")
        if needsUser {
            guard let userToken, !userToken.isEmpty else { throw AuthorizationError.missingUserToken }
            r.setValue(userToken, forHTTPHeaderField: "Music-User-Token")
        }
        return r
    }

    public func tokenRejected() { lock.lock(); cached = nil; lock.unlock() }
}

public struct NativeAuthorizer: RequestAuthorizer {
    public init() {}
    public func authorize(_ request: URLRequest, needsUser: Bool) async throws -> URLRequest { request }
}
