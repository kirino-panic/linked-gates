import Foundation
import ISRCResolver

/// Submits to a ListenBrainz-compatible server (`POST {base}/1/submit-listens`, `Authorization: Token <user token>`).
public struct ListenBrainzSubmitter: Submitter {
    public enum ConfigError: Error, Equatable { case notHTTPS(String), badURL(String), bothTimeBounds }

    public let baseURL: URL
    /// Nil only for the public, read-only reader: it must never carry the user's token to a server the token wasn't made for.
    private let token: String?
    private let transport: HTTPTransport

    /// The token is sent on every request, so plain http is refused unless the host is this machine or is named in
    /// `allowHTTPHosts` (exact host names, e.g. a Tailscale machine whose traffic is already encrypted by WireGuard).
    public init(baseURL: URL, token: String, allowHTTPHosts: Set<String> = [], transport: HTTPTransport = URLSession.shared) throws {
        guard let host = baseURL.host?.lowercased(), let scheme = baseURL.scheme?.lowercased() else { throw ConfigError.badURL(baseURL.absoluteString) }
        let trusted = ["localhost", "127.0.0.1", "::1"].contains(host) || Set(allowHTTPHosts.map { $0.lowercased() }).contains(host)
        guard scheme == "https" || (scheme == "http" && trusted) else { throw ConfigError.notHTTPS(baseURL.absoluteString) }
        self.baseURL = baseURL; self.token = token; self.transport = transport
    }

    private init(publicBaseURL: URL, transport: HTTPTransport) { baseURL = publicBaseURL; token = nil; self.transport = transport }

    /// Reads public listens from listenbrainz.org with no token at all (listens are public there).
    public static func publicReader(transport: HTTPTransport = URLSession.shared) -> ListenBrainzSubmitter {
        ListenBrainzSubmitter(publicBaseURL: URL(string: "https://api.listenbrainz.org")!, transport: transport)
    }

    /// Accepts `https://host`, `https://host/`, or `https://host/1`.
    func endpoint(_ name: String) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        var parts = comps.path.split(separator: "/").map(String.init)
        if parts.last == "1" { parts.removeLast() }
        comps.path = "/" + (parts + ["1", name]).joined(separator: "/")
        return comps.url!
    }

    private func request(_ name: String, method: String, body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: endpoint(name), timeoutInterval: 30)
        r.httpMethod = method
        if let token { r.setValue("Token \(token)", forHTTPHeaderField: "Authorization") }
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    private func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do { return try await transport.send(r) } catch {
            let e = error as NSError
            throw SubmitError.transient("\(e.localizedDescription) [\(e.domain) \(e.code)]")
        }
    }

    /// Like `send`, but hands back the response so callers can interpret status codes themselves.
    fileprivate func sendRaw(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) { try await send(r) }

    public func submit(kind: String, body: Data) async throws {
        let (data, resp) = try await send(request("submit-listens", method: "POST", body: body))
        switch resp.statusCode {
        case 200...299: return
        case 401, 403: throw SubmitError.unauthorized
        case 429: throw SubmitError.rateLimited(retryAfter: resp.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        case 500...599, 408: throw SubmitError.transient("HTTP \(resp.statusCode)")
        default: throw SubmitError.rejected(resp.statusCode, String(decoding: data, as: UTF8.self))
        }
    }

    public enum TokenCheck: Equatable { case valid(userName: String?), invalid, unsupported }

    /// `GET /1/validate-token`. `.unsupported` when a compatible server does not implement it.
    public func validateToken() async throws -> TokenCheck {
        let (data, resp) = try await send(request("validate-token", method: "GET"))
        switch resp.statusCode {
        case 404, 405: return .unsupported
        case 401, 403: return .invalid
        case 200:
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return (obj?["valid"] as? Bool) == false ? .invalid : .valid(userName: obj?["user_name"] as? String)
        default: throw SubmitError.transient("HTTP \(resp.statusCode)")
        }
    }

    /// Hosts allowed over plain http: comma-separated `MELODINIQ_LB_ALLOW_HTTP_HOST`.
    public static func allowedHTTPHosts(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Set<String> {
        Set((env["MELODINIQ_LB_ALLOW_HTTP_HOST"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// True when this server is reached over plain http (so callers can say so out loud).
    public var usesPlainHTTP: Bool { baseURL.scheme?.lowercased() == "http" }

    /// Settings: `MELODINIQ_LB_URL` (required), token from `MELODINIQ_LB_TOKEN`, else the Keychain item written by `melodiniq-auth listenbrainz`.
    public static let keychainService = "com.melodiniq.listenbrainz"
}

// MARK: reading listens back (collision checks, catch-up de-duplication, diagnostics)

/// A listen as the server returns it. `additionalInfo` keeps scalar values only (strings, numbers, bools), stringified: enough to
/// read our own keys (`isrc`, `apple_music_id`, `melodiniq_*`) back without carrying arbitrary JSON around.
public struct RemoteListen: Equatable, Sendable {
    public var listenedAt: Int
    public var recordingMSID: String?
    public var trackName: String
    public var artistName: String
    public var additionalInfo: [String: String]
}

public extension ListenBrainzSubmitter {
    /// `GET /1/user/<user>/listens`. The API allows `max_ts` **or** `min_ts`, never both, and always returns newest first, so to look at the
    /// listens around a time *t* ask for `maxTimestamp: t + slack` with a modest `count` and filter the result yourself.
    func recentListens(user: String, count: Int = 25, maxTimestamp: Int? = nil, minTimestamp: Int? = nil) async throws -> [RemoteListen] {
        guard maxTimestamp == nil || minTimestamp == nil else { throw ConfigError.bothTimeBounds }
        var comps = URLComponents(url: endpoint("user"), resolvingAgainstBaseURL: false)!
        comps.path += "/" + user + "/listens"     // URLComponents percent-encodes the path
        var items = [URLQueryItem(name: "count", value: String(min(max(count, 1), 1000)))]
        if let m = maxTimestamp { items.append(URLQueryItem(name: "max_ts", value: String(m))) }
        if let m = minTimestamp { items.append(URLQueryItem(name: "min_ts", value: String(m))) }
        comps.queryItems = items
        var req = URLRequest(url: comps.url!, timeoutInterval: 30)
        req.httpMethod = "GET"
        if let token { req.setValue("Token \(token)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await sendRaw(req)
        switch resp.statusCode {
        case 200: return try Self.parseListens(data)
        case 204: return []
        case 401, 403: throw SubmitError.unauthorized
        case 429: throw SubmitError.rateLimited(retryAfter: resp.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        case 500...599, 408: throw SubmitError.transient("HTTP \(resp.statusCode)")
        default: throw SubmitError.rejected(resp.statusCode, String(decoding: data, as: UTF8.self))
        }
    }

    static func parseListens(_ data: Data) throws -> [RemoteListen] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["payload"] as? [String: Any],
              let listens = payload["listens"] as? [[String: Any]] else { throw SubmitError.transient("unexpected response shape") }
        return listens.compactMap { l in
            guard let at = (l["listened_at"] as? NSNumber)?.intValue, let tm = l["track_metadata"] as? [String: Any] else { return nil }
            var info: [String: String] = [:]
            for (k, v) in (tm["additional_info"] as? [String: Any]) ?? [:] {
                switch v {
                case let s as String: info[k] = s
                case let n as NSNumber: info[k] = n.stringValue
                default: break
                }
            }
            return RemoteListen(listenedAt: at, recordingMSID: l["recording_msid"] as? String,
                                trackName: tm["track_name"] as? String ?? "", artistName: tm["artist_name"] as? String ?? "", additionalInfo: info)
        }
    }
}
