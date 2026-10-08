import Foundation
import ISRCResolver

/// Submits to a ListenBrainz-compatible server (`POST {base}/1/submit-listens`, `Authorization: Token <user token>`).
public struct ListenBrainzSubmitter: Submitter {
    public enum ConfigError: Error, Equatable { case notHTTPS(String), badURL(String) }

    public let baseURL: URL
    private let token: String
    private let transport: HTTPTransport

    /// The token is sent on every request, so plain http is refused unless the host is this machine or is named in
    /// `allowHTTPHosts` (exact host names, e.g. a Tailscale machine whose traffic is already encrypted by WireGuard).
    public init(baseURL: URL, token: String, allowHTTPHosts: Set<String> = [], transport: HTTPTransport = URLSession.shared) throws {
        guard let host = baseURL.host?.lowercased(), let scheme = baseURL.scheme?.lowercased() else { throw ConfigError.badURL(baseURL.absoluteString) }
        let trusted = ["localhost", "127.0.0.1", "::1"].contains(host) || Set(allowHTTPHosts.map { $0.lowercased() }).contains(host)
        guard scheme == "https" || (scheme == "http" && trusted) else { throw ConfigError.notHTTPS(baseURL.absoluteString) }
        self.baseURL = baseURL; self.token = token; self.transport = transport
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
        r.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    private func send(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do { return try await transport.send(r) } catch {
            let e = error as NSError
            throw SubmitError.transient("\(e.localizedDescription) [\(e.domain) \(e.code)]")
        }
    }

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
