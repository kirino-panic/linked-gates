import XCTest
import CryptoKit
import ISRCResolver
@testable import MusicUser

private final class StubTransport: HTTPTransport, @unchecked Sendable {
    var responses: [(Int, String)] = []
    private(set) var requests: [URLRequest] = []
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (code, body) = responses.isEmpty ? (500, "") : responses.removeFirst()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

private final class WaitLog: @unchecked Sendable {
    private let lock = NSLock(); private(set) var values: [TimeInterval] = []
    func add(_ v: TimeInterval) { lock.lock(); values.append(v); lock.unlock() }
}

private func gen() throws -> DeveloperTokenGenerator {
    try DeveloperTokenGenerator(privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation, keyID: "K", teamID: "T")
}

final class UserAPITests: XCTestCase {
    func testSendsBothTokens() async throws {
        let tr = StubTransport(); tr.responses = [(200, "{}")]
        let api = AppleMusicUserAPI(developerTokens: try gen(), userToken: "USERTOKEN", transport: tr)
        _ = try await api.get("/v1/me/storefront")
        XCTAssertEqual(tr.requests[0].url?.absoluteString, "https://api.music.apple.com/v1/me/storefront")
        XCTAssertEqual(tr.requests[0].value(forHTTPHeaderField: "Music-User-Token"), "USERTOKEN")
        XCTAssertTrue(tr.requests[0].value(forHTTPHeaderField: "Authorization")!.hasPrefix("Bearer ey"))
    }

    func testPagingReappliesQueryAndStopsWithoutNext() async throws {
        let tr = StubTransport()
        tr.responses = [(200, #"{"data":[{"id":"a"}],"next":"/v1/me/library/songs?offset=100"}"#),
                        (200, #"{"data":[{"id":"b"}],"next":"/v1/me/library/songs?offset=200"}"#),
                        (200, #"{"data":[{"id":"c"}]}"#)]
        let api = AppleMusicUserAPI(developerTokens: try gen(), userToken: "U", transport: tr)
        let pages = try await api.getPages("/v1/me/library/songs", query: [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "include", value: "catalog")])
        XCTAssertEqual(pages.count, 3)
        let urls = tr.requests.map { $0.url!.absoluteString }
        XCTAssertEqual(urls[0], "https://api.music.apple.com/v1/me/library/songs?limit=100&include=catalog")
        XCTAssertTrue(urls[1].contains("offset=100") && urls[1].contains("limit=100") && urls[1].contains("include=catalog"))
        XCTAssertTrue(urls[2].contains("offset=200"))
    }

    func testRetriesTransient5xxThenSucceeds() async throws {
        let tr = StubTransport(); tr.responses = [(500, ""), (502, ""), (200, "{}")]
        let waits = WaitLog()
        let api = AppleMusicUserAPI(developerTokens: try gen(), userToken: "U", transport: tr, sleep: { waits.add($0) })
        _ = try await api.get("/v1/me/library/songs")
        XCTAssertEqual(tr.requests.count, 3)
        XCTAssertEqual(waits.values, [2, 4])
    }

    func testGivesUpAfterMaxAttemptsAndDoesNotRetryClientErrors() async throws {
        let tr = StubTransport(); tr.responses = [(500, ""), (500, ""), (500, ""), (200, "{}")]
        let api = AppleMusicUserAPI(developerTokens: try gen(), userToken: "U", transport: tr, sleep: { _ in })
        do { _ = try await api.get("/v1/x"); XCTFail() } catch { XCTAssertEqual(error as? MusicUserError, .server(500)) }
        XCTAssertEqual(tr.requests.count, AppleMusicUserAPI.maxAttempts)
        let tr2 = StubTransport(); tr2.responses = [(403, ""), (200, "{}")]
        let api2 = AppleMusicUserAPI(developerTokens: try gen(), userToken: "U", transport: tr2, sleep: { _ in })
        do { _ = try await api2.get("/v1/x"); XCTFail() } catch { XCTAssertEqual(error as? MusicUserError, .forbidden) }
        XCTAssertEqual(tr2.requests.count, 1)
    }

    func testMaxPagesCaps() async throws {
        let tr = StubTransport()
        tr.responses = Array(repeating: (200, #"{"data":[],"next":"/v1/x?offset=1"}"#), count: 10)
        let api = AppleMusicUserAPI(developerTokens: try gen(), userToken: "U", transport: tr)
        let pages = try await api.getPages("/v1/x", maxPages: 3)
        XCTAssertEqual(pages.count, 3)
    }

    func testErrorMapping() async throws {
        let tr = StubTransport(); tr.responses = [(403, ""), (401, ""), (429, ""), (503, ""), (503, ""), (503, "")]   // 5xx is retried, so three
        let api = AppleMusicUserAPI(developerTokens: try gen(), userToken: "U", transport: tr, sleep: { _ in })
        for expected in [MusicUserError.forbidden, .developerTokenRejected, .rateLimited(retryAfter: nil), .server(503)] {
            do { _ = try await api.get("/v1/me/x"); XCTFail() } catch { XCTAssertEqual(error as? MusicUserError, expected) }
        }
    }
}

final class AuthRoutesTests: XCTestCase {
    private let routes = AuthRoutes(nonce: "NONCE", developerToken: "DEVTOKEN", port: 5555)
    private func req(_ m: String, _ p: String, host: String = "localhost:5555", extra: [String: String] = [:], body: String = "") -> HTTPRequest {
        var h = ["host": host]; h.merge(extra) { $1 }
        return HTTPRequest(method: m, path: p, headers: h, body: Data(body.utf8))
    }

    func testPageServedWithTokensEmbedded() {
        let r = routes.handle(req("GET", "/")).response
        let html = String(decoding: r.body, as: UTF8.self)
        XCTAssertEqual(r.status, 200)
        XCTAssertTrue(html.contains("DEVTOKEN") && html.contains("NONCE") && html.contains("musickit.js"))
    }

    func testAcceptsTokenWithNonce() {
        let (resp, token) = routes.handle(req("POST", "/token", extra: ["x-melodiniq-nonce": "NONCE", "origin": "http://localhost:5555"], body: #"{"token":"MUT"}"#))
        XCTAssertEqual(resp.status, 200); XCTAssertEqual(token, "MUT")
    }

    func testRejectsWrongOrMissingNonce() {
        XCTAssertNil(routes.handle(req("POST", "/token", extra: ["x-melodiniq-nonce": "nope"], body: #"{"token":"MUT"}"#)).token)
        XCTAssertEqual(routes.handle(req("POST", "/token", body: #"{"token":"MUT"}"#)).response.status, 403)
    }

    func testRejectsForeignHostAndOrigin() {
        XCTAssertEqual(routes.handle(req("GET", "/", host: "evil.example:5555")).response.status, 403)       // DNS rebinding
        XCTAssertEqual(routes.handle(req("GET", "/", host: "localhost:9999")).response.status, 403)
        let cross = routes.handle(req("POST", "/token", extra: ["x-melodiniq-nonce": "NONCE", "origin": "https://evil.example"], body: #"{"token":"MUT"}"#))
        XCTAssertNil(cross.token); XCTAssertEqual(cross.response.status, 403)
    }

    func testRejectsMalformedBodiesAndUnknownRoutes() {
        for body in ["", "not json", #"{"token":""}"#, #"{"nope":1}"#] {
            XCTAssertEqual(routes.handle(req("POST", "/token", extra: ["x-melodiniq-nonce": "NONCE"], body: body)).response.status, 400)
        }
        XCTAssertEqual(routes.handle(req("GET", "/other")).response.status, 404)
    }

    func testHTTPParsingWaitsForFullBody() {
        let head = "POST /token HTTP/1.1\r\nHost: localhost:5555\r\nContent-Length: 15\r\nX-Melodiniq-Nonce: N\r\n\r\n"
        XCTAssertNil(LocalAuthServer.parse(Data((head + #"{"token""#).utf8)))
        let full = LocalAuthServer.parse(Data((head + #"{"token":"abc"}"#).utf8))
        XCTAssertEqual(full?.method, "POST"); XCTAssertEqual(full?.headers["x-melodiniq-nonce"], "N")
        XCTAssertEqual(String(decoding: full!.body, as: UTF8.self), #"{"token":"abc"}"#)
    }
}

final class TokenStoreTests: XCTestCase {
    func testInMemoryStore() throws {
        let s = InMemoryUserTokenStore()
        XCTAssertNil(try s.load()); try s.save("a"); XCTAssertEqual(try s.load(), "a"); try s.delete(); XCTAssertNil(try s.load())
    }

    func testEnvOverridesStoreAndMissingThrows() throws {
        let s = InMemoryUserTokenStore(token: "stored")
        XCTAssertEqual(try UserToken.resolve(env: ["MELODINIQ_AM_USER_TOKEN": "fromenv"], store: s), "fromenv")
        XCTAssertEqual(try UserToken.resolve(env: [:], store: s), "stored")
        XCTAssertThrowsError(try UserToken.resolve(env: [:], store: InMemoryUserTokenStore())) { XCTAssertEqual($0 as? MusicUserError, .noUserToken) }
    }

    func testKeychainRoundTrip() throws {
        let s = KeychainUserTokenStore(service: "com.melodiniq.test.\(UUID().uuidString)", account: "t")
        do { try s.save("secret") } catch { throw XCTSkip("Keychain unavailable in this environment: \(error)") }
        defer { try? s.delete() }
        XCTAssertEqual(try s.load(), "secret")
        try s.save("rotated"); XCTAssertEqual(try s.load(), "rotated")
        try s.delete(); XCTAssertNil(try s.load())
    }
}
