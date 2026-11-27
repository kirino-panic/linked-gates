import Foundation
import Network

public struct HTTPRequest {
    public var method: String
    public var path: String
    public var headers: [String: String]   // lowercased names
    public var body: Data
    public init(method: String, path: String, headers: [String: String], body: Data = Data()) {
        self.method = method; self.path = path; self.headers = headers; self.body = body
    }
}

public struct HTTPResponse {
    public var status: Int
    public var contentType: String
    public var body: Data
}

/// Routing for the one-shot sign-in page. Pure, so the security checks are unit-testable.
///  - GET /       → page that runs MusicKit JS `authorize()` (needs a click) and POSTs the Music User Token back.
///  - POST /token → accepted only with the per-run nonce header, a localhost Host, and no foreign Origin.
public struct AuthRoutes {
    public let nonce: String
    public let developerToken: String
    public let port: UInt16

    public init(nonce: String, developerToken: String, port: UInt16) {
        self.nonce = nonce; self.developerToken = developerToken; self.port = port
    }

    private var allowedHosts: Set<String> { ["localhost:\(port)", "127.0.0.1:\(port)"] }

    public func handle(_ req: HTTPRequest) -> (response: HTTPResponse, token: String?) {
        func text(_ status: Int, _ s: String, _ type: String = "text/plain") -> (HTTPResponse, String?) {
            (HTTPResponse(status: status, contentType: type, body: Data(s.utf8)), nil)
        }
        // DNS-rebinding guard: only our own loopback origins.
        guard let host = req.headers["host"], allowedHosts.contains(host) else { return text(403, "bad host") }
        if let origin = req.headers["origin"], !allowedHosts.contains(where: { origin == "http://\($0)" }) {
            return text(403, "bad origin")
        }
        switch (req.method, req.path) {
        case ("GET", "/"):
            return text(200, page, "text/html; charset=utf-8")
        case ("POST", "/token"):
            guard req.headers["x-lgair-nonce"] == nonce else { return text(403, "bad nonce") }
            guard req.body.count < 8192,
                  let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let token = obj["token"] as? String, !token.isEmpty else { return text(400, "bad body") }
            return (HTTPResponse(status: 200, contentType: "text/plain", body: Data("ok".utf8)), token)
        default:
            return text(404, "not found")
        }
    }

    var page: String {
        """
        <!doctype html><meta charset="utf-8"><title>Linked Gate AIR sign-in</title>
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{font:16px -apple-system,system-ui;max-width:32rem;margin:4rem auto;padding:0 1rem}
        button{font:inherit;padding:.6rem 1.2rem}</style>
        <h1>Linked Gate AIR</h1>
        <p>Sign in with Apple Music so Linked Gate AIR can look up exact catalog IDs for songs in your library.
        The token goes straight from this page to your own Mac (localhost) and is stored in your Keychain.</p>
        <button id="go" disabled>Sign in with Apple Music</button>
        <p id="status">Loading MusicKit…</p>
        <script src="https://js-cdn.music.apple.com/musickit/v3/musickit.js" async></script>
        <script>
        const status = document.getElementById('status'), btn = document.getElementById('go');
        document.addEventListener('musickitloaded', async () => {
          try {
            await MusicKit.configure({developerToken: '\(developerToken)', app: {name: 'Linked Gate AIR', build: '0.0.1'}});
            btn.disabled = false; status.textContent = 'Ready.';
          } catch (e) { status.textContent = 'MusicKit failed to load: ' + e; }
        });
        btn.onclick = async () => {
          try {
            const t = await MusicKit.getInstance().authorize();
            if (!t) { status.textContent = 'No token returned.'; return; }
            const r = await fetch('/token', {method: 'POST',
              headers: {'Content-Type': 'application/json', 'X-LGAIR-Nonce': '\(nonce)'},
              body: JSON.stringify({token: t})});
            status.textContent = r.ok ? 'Done. You can close this tab and return to the terminal.' : 'Server rejected the token: ' + r.status;
          } catch (e) { status.textContent = 'Sign-in failed: ' + e; }
        };
        </script>
        """
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock(); private var done = false
    /// True the first time only.
    func set() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

/// Minimal loopback-only HTTP server around `AuthRoutes`; stops after the first accepted token.
public final class LocalAuthServer: @unchecked Sendable {
    public let nonce: String
    private let developerToken: String
    private var listener: NWListener?
    private var routes: AuthRoutes?
    private let queue = DispatchQueue(label: "linkedgates.air.auth")
    private var continuation: CheckedContinuation<String, Error>?
    private var finished = false

    public init(developerToken: String) {
        self.developerToken = developerToken
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        nonce = bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Starts listening on a random loopback port and returns the URL to open.
    public func start() async throws -> URL {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let l = try NWListener(using: params, on: .any)
        listener = l
        let port: UInt16 = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            let resumed = OnceFlag()
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: if resumed.set() { c.resume(returning: l.port?.rawValue ?? 0) }
                case .failed(let e): if resumed.set() { c.resume(throwing: e) }
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.start(queue: queue)
        }
        routes = AuthRoutes(nonce: nonce, developerToken: developerToken, port: port)
        return URL(string: "http://localhost:\(port)/")!
    }

    /// Waits for the Music User Token (or throws on timeout).
    public func waitForToken(timeout: TimeInterval = 300) async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
            queue.async {
                if self.finished { c.resume(throwing: MusicUserError.noUserToken); return }
                self.continuation = c
                self.queue.asyncAfter(deadline: .now() + timeout) { self.finish(.failure(MusicUserError.noUserToken)) }
            }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard !finished, let c = continuation else { return }
        finished = true; continuation = nil
        listener?.cancel()
        c.resume(with: result)
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        var buffer = Data()
        func readMore() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data { buffer.append(data) }
                if let req = Self.parse(buffer) {
                    let (resp, token) = self.routes?.handle(req) ?? (HTTPResponse(status: 503, contentType: "text/plain", body: Data()), nil)
                    let head = "HTTP/1.1 \(resp.status) \(resp.status == 200 ? "OK" : "Error")\r\nContent-Type: \(resp.contentType)\r\nContent-Length: \(resp.body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(head.utf8) + resp.body, completion: .contentProcessed { _ in
                        conn.cancel()
                        if let token { self.finish(.success(token)) }
                    })
                } else if isComplete || error != nil || buffer.count > 65536 {
                    conn.cancel()
                } else {
                    readMore()
                }
            }
        }
        readMore()
    }

    /// Returns a request once headers and the full body have arrived.
    static func parse(_ data: Data) -> HTTPRequest? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<sep.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            if let i = line.firstIndex(of: ":") {
                headers[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let body = data[sep.upperBound...]
        let need = Int(headers["content-length"] ?? "0") ?? 0
        guard body.count >= need else { return nil }
        return HTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(need)))
    }
}
