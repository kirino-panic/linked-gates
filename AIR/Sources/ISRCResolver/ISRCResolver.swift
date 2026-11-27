import Foundation

public enum ISRCError: Error, Equatable {
    /// 401/403: bad or expired developer token, or key/team mismatch. Never cached.
    case unauthorized(Int)
    case rateLimited(retryAfter: TimeInterval?)
    case server(Int)
    case malformedResponse
    case cache(String)
    case config(String)
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (d, r) = try await data(for: request)
        guard let h = r as? HTTPURLResponse else { throw ISRCError.malformedResponse }
        return (d, h)
    }
}

/// The identifiers Apple's catalog holds for one song.
public struct CatalogSong: Equatable, Codable, Sendable {
    public var isrc: String?
    /// Album ID and the album's barcode. Both nil unless the song names exactly one album: picking one of several would be a guess.
    public var albumID: String?
    public var upc: String?
    public var artistIDs: [String]
    /// Apple's own link to the song, in album form (`/album/<name>/<albumid>?i=<songid>`).
    public var url: String?

    public init(isrc: String?, albumID: String? = nil, upc: String? = nil, artistIDs: [String] = [], url: String? = nil) {
        self.isrc = isrc; self.albumID = albumID; self.upc = upc; self.artistIDs = artistIDs; self.url = url
    }
}

/// Resolves Apple Music catalog song IDs to ISRCs (and the song URL, album, UPC and artist IDs) via `GET /v1/catalog/{storefront}/songs/{id}`.
///
/// Caching: a found ISRC is cached permanently (the mapping is stable). "Not found / no ISRC" is cached
/// for `negativeTTL` so a bad ID isn't re-fetched on every listen. Errors (auth, rate limit, network, 5xx) are never cached.
public actor ISRCResolver {
    private let authorizer: RequestAuthorizer
    private let transport: HTTPTransport
    private let cache: ISRCCache
    private let storefront: String
    private let negativeTTL: TimeInterval
    private let now: @Sendable () -> Date

    public init(authorizer: RequestAuthorizer, cachePath: String, storefront: String = "us",
                negativeTTL: TimeInterval = 24 * 3600, transport: HTTPTransport = URLSession.shared,
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.authorizer = authorizer; self.transport = transport; self.storefront = storefront
        self.negativeTTL = negativeTTL; self.now = now
        self.cache = try ISRCCache(path: cachePath)
    }

    /// Developer/CLI mode: sign developer tokens from a `.p8` key.
    public init(tokens: DeveloperTokenGenerator, cachePath: String, storefront: String = "us",
                            negativeTTL: TimeInterval = 24 * 3600, transport: HTTPTransport = URLSession.shared,
                            now: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(authorizer: JWTAuthorizer(generator: tokens, now: now), cachePath: cachePath, storefront: storefront,
                      negativeTTL: negativeTTL, transport: transport, now: now)
    }

    public func resolveISRC(_ catalogID: String) async throws -> String? {
        if let hit = try cache.get(catalogID) {
            if hit.song.isrc != nil || now().timeIntervalSince(hit.fetchedAt) < negativeTTL { return hit.song.isrc }
        }
        return try await fetch(catalogID)?.isrc
    }

    /// Everything the catalog knows about the song's identifiers; nil when the catalog has no such song.
    public func catalogSong(_ catalogID: String) async throws -> CatalogSong? {
        if let hit = try cache.get(catalogID), hit.complete {
            if hit.song.isrc != nil || now().timeIntervalSince(hit.fetchedAt) < negativeTTL { return hit.song }
        }
        return try await fetch(catalogID)
    }

    private func fetch(_ catalogID: String) async throws -> CatalogSong? {
        var comps = URLComponents()
        comps.scheme = "https"; comps.host = "api.music.apple.com"
        comps.path = "/v1/catalog/\(storefront)/songs/\(catalogID)"
        comps.queryItems = [URLQueryItem(name: "include", value: "albums,artists")]   // the UPC lives on the album
        let req = try await authorizer.authorize(URLRequest(url: comps.url!), needsUser: false)

        let (data, resp) = try await transport.send(req)
        switch resp.statusCode {
        case 200:
            let song = try Self.parseSong(data)
            try cache.put(catalogID, song: song ?? CatalogSong(isrc: nil), at: now())
            return song
        case 404:
            try cache.put(catalogID, song: CatalogSong(isrc: nil), at: now())
            return nil
        case 401, 403:
            authorizer.tokenRejected()
            throw ISRCError.unauthorized(resp.statusCode)
        case 429:
            throw ISRCError.rateLimited(retryAfter: resp.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        default:
            throw ISRCError.server(resp.statusCode)
        }
    }

    static func parseSong(_ data: Data) throws -> CatalogSong? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["data"] as? [[String: Any]] else { throw ISRCError.malformedResponse }
        guard let first = arr.first else { return nil }
        func related(_ name: String) -> [[String: Any]] {
            ((first["relationships"] as? [String: Any])?[name] as? [String: Any])?["data"] as? [[String: Any]] ?? []
        }
        let albums = related("albums")
        let album = albums.count == 1 ? albums.first : nil
        let attributes = first["attributes"] as? [String: Any]
        return CatalogSong(isrc: attributes?["isrc"] as? String,
                           albumID: album?["id"] as? String,
                           upc: (album?["attributes"] as? [String: Any])?["upc"] as? String,
                           artistIDs: related("artists").compactMap { $0["id"] as? String },
                           url: attributes?["url"] as? String)
    }
}

/// Settings come from the environment so secrets stay out of the repo. Each name is read with the
/// `MELODINIQ_AM_` prefix first, then `APPLE_MUSIC_` (see `MelodiniqEnv`):
///   *_KEY_PATH    path to AuthKey_XXXXXXXXXX.p8
///   *_KEY_ID      the key's 10-char ID
///   *_TEAM_ID     the developer team ID
///   *_STOREFRONT  optional, default "us"
///   *_CACHE_PATH  optional, default ~/Library/Application Support/melodiniq/isrc.sqlite
public enum MelodiniqEnv {
    public static let prefixes = ["MELODINIQ_AM_", "APPLE_MUSIC_"]
    public static func get(_ suffix: String, _ env: [String: String]) -> String? {
        for p in prefixes { if let v = env[p + suffix], !v.isEmpty { return v } }
        return nil
    }
    public static func need(_ suffix: String, _ env: [String: String]) throws -> String {
        guard let v = get(suffix, env) else {
            throw ISRCError.config("missing env var \(prefixes[0])\(suffix) (or \(prefixes[1])\(suffix))")
        }
        return v
    }
}

public extension DeveloperTokenGenerator {
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) throws -> DeveloperTokenGenerator {
        let keyPath = (try MelodiniqEnv.need("KEY_PATH", env) as NSString).expandingTildeInPath
        guard let pem = try? String(contentsOfFile: keyPath, encoding: .utf8) else {
            throw ISRCError.config("cannot read key file at \(keyPath)")
        }
        return try DeveloperTokenGenerator(privateKeyPEM: pem, keyID: try MelodiniqEnv.need("KEY_ID", env),
                                           teamID: try MelodiniqEnv.need("TEAM_ID", env))
    }
}

public extension ISRCResolver {
    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) throws -> ISRCResolver {
        func get(_ suffix: String) -> String? { MelodiniqEnv.get(suffix, env) }
        let gen = try DeveloperTokenGenerator.fromEnvironment(env)
        let cache = get("CACHE_PATH") ?? (NSHomeDirectory() + "/Library/Application Support/melodiniq/isrc.sqlite")
        return try ISRCResolver(tokens: gen, cachePath: cache, storefront: get("STOREFRONT") ?? "us")
    }
}
