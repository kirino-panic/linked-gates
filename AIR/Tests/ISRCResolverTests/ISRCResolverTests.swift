import XCTest
import CryptoKit
import SQLite3
@testable import ISRCResolver

private final class StubTransport: HTTPTransport, @unchecked Sendable {
    var responses: [(Int, String, [String: String])] = []
    private(set) var requests: [URLRequest] = []
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (code, body, headers) = responses.isEmpty ? (500, "", [:]) : responses.removeFirst()
        let r = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        return (Data(body.utf8), r)
    }
}

private final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 1_800_000_000) }

private func songJSON(isrc: String?) -> String {
    let attrs = isrc.map { "{\"isrc\":\"\($0)\",\"name\":\"X\"}" } ?? "{\"name\":\"X\"}"
    return "{\"data\":[{\"id\":\"1\",\"type\":\"songs\",\"attributes\":\(attrs)}]}"
}

private func fullSongJSON(albums: [(String, String)], artists: [String]) -> String {
    let al = albums.map { "{\"id\":\"\($0.0)\",\"type\":\"albums\",\"attributes\":{\"upc\":\"\($0.1)\"}}" }.joined(separator: ",")
    let ar = artists.map { "{\"id\":\"\($0)\",\"type\":\"artists\"}" }.joined(separator: ",")
    return "{\"data\":[{\"id\":\"1\",\"type\":\"songs\",\"attributes\":{\"isrc\":\"USRC17607839\"},\"relationships\":{\"albums\":{\"data\":[\(al)]},\"artists\":{\"data\":[\(ar)]}}}]}"
}

final class DeveloperTokenTests: XCTestCase {
    func testJWTShapeAndSignatureVerify() throws {
        let key = P256.Signing.PrivateKey()   // throwaway test key, never a real one
        let gen = try DeveloperTokenGenerator(privateKeyPEM: key.pemRepresentation, keyID: "KEY1234567", teamID: "TEAM123456")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (token, exp) = try gen.token(now: now, lifetime: 3600)
        XCTAssertEqual(exp, now.addingTimeInterval(3600))

        let parts = token.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        func decode(_ s: String) -> Data {
            var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b.count % 4 != 0 { b += "=" }
            return Data(base64Encoded: b)!
        }
        let header = try JSONSerialization.jsonObject(with: decode(parts[0])) as! [String: Any]
        let claims = try JSONSerialization.jsonObject(with: decode(parts[1])) as! [String: Any]
        XCTAssertEqual(header["alg"] as? String, "ES256")
        XCTAssertEqual(header["kid"] as? String, "KEY1234567")
        XCTAssertEqual(claims["iss"] as? String, "TEAM123456")
        XCTAssertEqual(claims["iat"] as? Int, 1_800_000_000)
        XCTAssertEqual(claims["exp"] as? Int, 1_800_003_600)
        XCTAssertFalse(token.contains("=") || token.contains("+") || token.contains("/"))

        let sig = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }

    func testRejectsGarbageKey() {
        XCTAssertThrowsError(try DeveloperTokenGenerator(privateKeyPEM: "not a key", keyID: "k", teamID: "t"))
    }
}

final class ISRCResolverTests: XCTestCase {
    private func make(_ transport: StubTransport, clock: Clock = Clock(), cache: String = ":memory:", ttl: TimeInterval = 100) throws -> ISRCResolver {
        let gen = try DeveloperTokenGenerator(privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation, keyID: "K", teamID: "T")
        return try ISRCResolver(tokens: gen, cachePath: cache, storefront: "us", negativeTTL: ttl, transport: transport, now: { clock.t })
    }

    func testResolvesAndSendsCorrectRequest() async throws {
        let tr = StubTransport(); tr.responses = [(200, songJSON(isrc: "USRC17607839"), [:])]
        let r = try make(tr)
        let isrc = try await r.resolveISRC("5793510379")
        XCTAssertEqual(isrc, "USRC17607839")
        XCTAssertEqual(tr.requests[0].url?.absoluteString, "https://api.music.apple.com/v1/catalog/us/songs/5793510379?include=albums,artists")
        XCTAssertTrue(tr.requests[0].value(forHTTPHeaderField: "Authorization")!.hasPrefix("Bearer ey"))
    }

    func testFoundISRCIsCachedPermanently() async throws {
        let tr = StubTransport(); tr.responses = [(200, songJSON(isrc: "USRC17607839"), [:])]
        let clock = Clock(); let r = try make(tr, clock: clock)
        _ = try await r.resolveISRC("1")
        clock.t.addTimeInterval(365 * 86400)
        let again = try await r.resolveISRC("1")
        XCTAssertEqual(again, "USRC17607839")
        XCTAssertEqual(tr.requests.count, 1)
    }

    func testNotFoundIsNegativeCachedThenRetriedAfterTTL() async throws {
        let tr = StubTransport(); tr.responses = [(404, "{}", [:]), (200, songJSON(isrc: "GBAAA0000001"), [:])]
        let clock = Clock(); let r = try make(tr, clock: clock, ttl: 100)
        let first = try await r.resolveISRC("9"); XCTAssertNil(first)
        let second = try await r.resolveISRC("9"); XCTAssertNil(second)
        XCTAssertEqual(tr.requests.count, 1)
        clock.t.addTimeInterval(101)
        let third = try await r.resolveISRC("9")
        XCTAssertEqual(third, "GBAAA0000001")
        XCTAssertEqual(tr.requests.count, 2)
    }

    func testSongWithoutISRCAttributeResolvesNil() async throws {
        let tr = StubTransport(); tr.responses = [(200, songJSON(isrc: nil), [:])]
        let r = try make(tr)
        let v = try await r.resolveISRC("1"); XCTAssertNil(v)
    }

    func testSongCarriesAlbumUPCAndArtistIDsAndCachesThem() async throws {
        let tr = StubTransport(); tr.responses = [(200, fullSongJSON(albums: [("500", "0602400000001")], artists: ["70", "71"]), [:])]
        let r = try make(tr)
        let expected = CatalogSong(isrc: "USRC17607839", albumID: "500", upc: "0602400000001", artistIDs: ["70", "71"])
        let first = try await r.catalogSong("1")
        let second = try await r.catalogSong("1")
        XCTAssertEqual(first, expected)
        XCTAssertEqual(second, expected)
        XCTAssertEqual(tr.requests.count, 1)
    }

    func testSeveralAlbumsAreNeverGuessedBetween() async throws {
        let tr = StubTransport(); tr.responses = [(200, fullSongJSON(albums: [("500", "1"), ("501", "2")], artists: ["70"]), [:])]
        let song = try await make(tr).catalogSong("1")
        XCTAssertNil(song?.albumID)
        XCTAssertNil(song?.upc)
        XCTAssertEqual(song?.artistIDs, ["70"])
    }

    func testRowCachedBeforeAlbumIDsExistedIsFetchedAgain() async throws {
        let path = NSTemporaryDirectory() + "isrc-test-\(UUID().uuidString)/cache.sqlite"
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE catalog_isrc (catalog_id TEXT PRIMARY KEY, isrc TEXT, fetched_at REAL NOT NULL); INSERT INTO catalog_isrc VALUES ('1', 'OLD', 1800000000)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let tr = StubTransport(); tr.responses = [(200, fullSongJSON(albums: [("500", "9")], artists: []), [:])]
        let song = try await make(tr, cache: path).catalogSong("1")
        XCTAssertEqual(song?.upc, "9")
        XCTAssertEqual(tr.requests.count, 1)
    }

    func testSongCarriesItsCatalogURL() async throws {
        let url = "https://music.apple.com/us/album/x/500?i=1"
        let body = "{\"data\":[{\"id\":\"1\",\"attributes\":{\"isrc\":\"USRC17607839\",\"url\":\"\(url)\"}}]}"
        let tr = StubTransport(); tr.responses = [(200, body, [:])]
        let r = try make(tr)
        let first = try await r.catalogSong("1")
        let second = try await r.catalogSong("1")
        XCTAssertEqual(first?.url, url)
        XCTAssertEqual(second?.url, url)
        XCTAssertEqual(tr.requests.count, 1)
    }

    func testRowCachedBeforeSongURLsExistedIsFetchedAgain() async throws {
        let path = NSTemporaryDirectory() + "isrc-test-\(UUID().uuidString)/cache.sqlite"
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE catalog_isrc (catalog_id TEXT PRIMARY KEY, isrc TEXT, fetched_at REAL NOT NULL, song_json TEXT); INSERT INTO catalog_isrc VALUES ('1', 'OLD', 1800000000, '{\"isrc\":\"OLD\",\"albumID\":\"500\",\"artistIDs\":[]}')", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let tr = StubTransport(); tr.responses = [(200, "{\"data\":[{\"attributes\":{\"isrc\":\"OLD\",\"url\":\"https://music.apple.com/us/album/x/500?i=1\"}}]}", [:])]
        let song = try await make(tr, cache: path).catalogSong("1")
        XCTAssertNotNil(song?.url)
        XCTAssertEqual(tr.requests.count, 1)
    }

    func testErrorsAreThrownAndNotCached() async throws {
        let tr = StubTransport()
        tr.responses = [(401, "", [:]), (429, "", ["Retry-After": "7"]), (503, "", [:]), (200, songJSON(isrc: "USRC17607839"), [:])]
        let r = try make(tr)
        do { _ = try await r.resolveISRC("1"); XCTFail() } catch { XCTAssertEqual(error as? ISRCError, .unauthorized(401)) }
        do { _ = try await r.resolveISRC("1"); XCTFail() } catch { XCTAssertEqual(error as? ISRCError, .rateLimited(retryAfter: 7)) }
        do { _ = try await r.resolveISRC("1"); XCTFail() } catch { XCTAssertEqual(error as? ISRCError, .server(503)) }
        let ok = try await r.resolveISRC("1")
        XCTAssertEqual(ok, "USRC17607839")
        XCTAssertEqual(tr.requests.count, 4)
    }

    func testMalformedBodyThrows() async throws {
        let tr = StubTransport(); tr.responses = [(200, "<html>", [:])]
        let r = try make(tr)
        do { _ = try await r.resolveISRC("1"); XCTFail() } catch { XCTAssertEqual(error as? ISRCError, .malformedResponse) }
    }

    func testCachePersistsAcrossInstances() async throws {
        let path = NSTemporaryDirectory() + "isrc-test-\(UUID().uuidString)/cache.sqlite"
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let tr1 = StubTransport(); tr1.responses = [(200, songJSON(isrc: "USRC17607839"), [:])]
        _ = try await make(tr1, cache: path).resolveISRC("42")
        let tr2 = StubTransport()
        let v = try await make(tr2, cache: path).resolveISRC("42")
        XCTAssertEqual(v, "USRC17607839")
        XCTAssertTrue(tr2.requests.isEmpty)
    }

    func testEnvironmentConfigReportsMissingVars() {
        XCTAssertThrowsError(try ISRCResolver.fromEnvironment([:])) {
            XCTAssertEqual($0 as? ISRCError, .config("missing env var MELODINIQ_AM_KEY_PATH (or APPLE_MUSIC_KEY_PATH)"))
        }
    }

    func testEnvironmentReadsMelodiniqPrefixFirstThenFallsBack() throws {
        let key = P256.Signing.PrivateKey()
        let path = NSTemporaryDirectory() + "key-\(UUID().uuidString).p8"
        try key.pemRepresentation.write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        // Melodiniq-prefixed path/key id, fallback-prefixed team id → both prefixes are honoured.
        XCTAssertNoThrow(try ISRCResolver.fromEnvironment([
            "MELODINIQ_AM_KEY_PATH": path, "MELODINIQ_AM_KEY_ID": "K", "APPLE_MUSIC_TEAM_ID": "T", "ISRC_CACHE_PATH": ":memory:",
            "MELODINIQ_AM_CACHE_PATH": ":memory:"]))
        XCTAssertThrowsError(try ISRCResolver.fromEnvironment(["MELODINIQ_AM_KEY_PATH": path, "MELODINIQ_AM_KEY_ID": "K"])) {
            XCTAssertEqual($0 as? ISRCError, .config("missing env var MELODINIQ_AM_TEAM_ID (or APPLE_MUSIC_TEAM_ID)"))
        }
    }
}
