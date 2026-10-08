import Foundation
import ISRCResolver

/// Authenticated (developer token + Music User Token) access to the Apple Music API's `/v1/me/...` endpoints.
public actor AppleMusicUserAPI {
    private let authorizer: RequestAuthorizer
    private let transport: HTTPTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    /// Total tries for a request that gets a 5xx (the API is occasionally flaky on large `include=` pages).
    public static let maxAttempts = 3

    public init(authorizer: RequestAuthorizer, transport: HTTPTransport = URLSession.shared, now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.authorizer = authorizer; self.transport = transport; self.now = now; self.sleep = sleep
    }

    /// Developer/CLI mode: a signed developer token plus the Music User Token from the web sign-in.
    public init(developerTokens: DeveloperTokenGenerator, userToken: String,
                            transport: HTTPTransport = URLSession.shared, now: @escaping @Sendable () -> Date = { Date() },
                            sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.init(authorizer: JWTAuthorizer(generator: developerTokens, userToken: userToken, now: now), transport: transport, now: now, sleep: sleep)
    }

    /// GET `path` (e.g. `/v1/me/library/songs`) and return the raw body.
    public func get(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        var c = URLComponents()
        c.scheme = "https"; c.host = "api.music.apple.com"; c.path = path
        if !query.isEmpty { c.queryItems = query }
        let req = try await authorizer.authorize(URLRequest(url: c.url!), needsUser: true)
        var attempt = 1
        var (data, resp) = try await transport.send(req)
        while (500...599).contains(resp.statusCode), attempt < Self.maxAttempts {
            await sleep(Double(attempt) * 2)   // 2s, then 4s
            attempt += 1
            (data, resp) = try await transport.send(req)
        }
        switch resp.statusCode {
        case 200: return data
        case 401: authorizer.tokenRejected(); throw MusicUserError.developerTokenRejected
        case 403: throw MusicUserError.forbidden
        case 429: throw MusicUserError.rateLimited(retryAfter: resp.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        default: throw MusicUserError.server(resp.statusCode)
        }
    }

    /// Follows the API's `next` links (re-applying `query`, since `next` carries only the offset).
    public func getPages(_ path: String, query: [URLQueryItem] = [], maxPages: Int = 50,
                         progress: (@Sendable (_ page: Int, _ offset: String?) -> Void)? = nil) async throws -> [Data] {
        var pages: [Data] = []
        var offset: String?
        for page in 0..<maxPages {
            progress?(page, offset)
            var q = query.filter { $0.name != "offset" }
            if let offset { q.append(URLQueryItem(name: "offset", value: offset)) }
            let data = try await get(path, query: q)
            pages.append(data)
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let next = obj["next"] as? String,
                  let nc = URLComponents(string: "https://x" + next),
                  let o = nc.queryItems?.first(where: { $0.name == "offset" })?.value else { break }
            offset = o
        }
        return pages
    }
}
