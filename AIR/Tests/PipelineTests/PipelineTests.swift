import XCTest
import Tracker
import ISRCResolver
import MusicUser
@testable import Pipeline

// MARK: fakes

private final class Clock: @unchecked Sendable {
    var t = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ s: TimeInterval) { t.addTimeInterval(s) }
}

private final class FakeISRC: ISRCLookup, @unchecked Sendable {
    var table: [String: String] = [:]
    var failing = false
    var calls = 0
    var details: [String: CatalogSong] = [:]
    var detailsFailing = false
    func catalogSong(_ id: String) async throws -> CatalogSong? {
        if detailsFailing { throw ISRCError.server(503) }
        return details[id]
    }
    func resolveISRC(_ id: String) async throws -> String? {
        calls += 1
        if failing { throw ISRCError.server(503) }
        return table[id]
    }
}

private final class FakeLibrary: LibraryProviding, @unchecked Sendable {
    var current: LibraryIndex
    var afterRefresh: LibraryIndex?
    var refreshCalls = 0
    var throwOnIndex: Error?
    init(_ songs: [LibrarySong] = []) { current = LibraryIndex(songs: songs) }
    func index() async throws -> LibraryIndex { if let e = throwOnIndex { throw e }; return current }
    func refresh() async throws -> LibraryIndex? {
        refreshCalls += 1
        guard let n = afterRefresh else { return nil }
        current = n; return n
    }
}

private struct FakeHistory: HistoryProviding {
    var ids: [String]
    func recentCatalogIDs() async throws -> [String] { ids }
}

private final class FakeSubmitter: Submitter, @unchecked Sendable {
    var sent: [(kind: String, json: [String: Any])] = []
    var failNext = 0
    func submit(kind: String, body: Data) async throws {
        if failNext > 0 { failNext -= 1; throw ISRCError.server(500) }
        sent.append((kind, try JSONSerialization.jsonObject(with: body) as! [String: Any]))
    }
    func info(_ i: Int) -> [String: Any] {
        (((sent[i].json["payload"] as! [[String: Any]])[0]["track_metadata"] as! [String: Any])["additional_info"] as! [String: Any])
    }
}

private func song(_ lib: String, _ cat: String?, _ name: String, _ isrc: String? = nil) -> LibrarySong {
    LibrarySong(libraryID: lib, catalogID: cat, isrc: isrc, name: name, artist: "Artist", album: "Album", durationMs: 200_000)
}
private func libTrack(_ name: String = "Song") -> TrackInfo {
    TrackInfo(title: name, artist: "Artist", album: "Album", durationSeconds: 200, catalogID: nil, libraryID: "-123")
}
private func catalogTrack() -> TrackInfo {
    TrackInfo(title: "Streamed", artist: "Artist", album: "Album", durationSeconds: 200, catalogID: "900", libraryID: nil)
}

private struct Rig {
    let clock = Clock()
    let isrc = FakeISRC()
    let library: FakeLibrary
    let sub = FakeSubmitter()
    let store: PipelineStore
    let resolver: ListenResolver
    let pipeline: ScrobblePipeline

    init(songs: [LibrarySong] = [], history: [String]? = nil, submitUnmatched: Bool = true, dbPath: String = ":memory:", store existing: PipelineStore? = nil) throws {
        library = FakeLibrary(songs)
        store = try existing ?? PipelineStore(path: dbPath)
        let c = clock
        resolver = ListenResolver(isrc: isrc, library: library, history: history.map { FakeHistory(ids: $0) }, store: store)
        pipeline = ScrobblePipeline(config: PipelineConfig(submitUnmatched: submitUnmatched), resolver: resolver, submitter: sub, store: store,
                                    now: { c.t })
    }
}

// MARK: resolver

final class ListenResolverTests: XCTestCase {
    func testCatalogIDResolvesDirectlyAndNeverTouchesTheLibrary() async throws {
        let r = try Rig(); r.isrc.table["900"] = "ISRC900"
        let res = await r.resolver.resolve(catalogTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(res, .resolved(catalogID: "900", isrc: "ISRC900"))
    }

    func testCatalogSongWithoutISRCIsUnmatchedButKeepsItsCatalogID() async throws {
        let r = try Rig()
        let res = await r.resolver.resolve(catalogTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(res, .unmatched(.noISRC, catalogID: "900"))
    }

    func testLibraryMatchUsesInlineISRCAndPopulatesTheCache() async throws {
        let r = try Rig(songs: [song("i.1", "10", "Song", "INLINE")])
        let first = await r.resolver.resolve(libTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(first, .resolved(catalogID: "10", isrc: "INLINE"))
        XCTAssertEqual(r.isrc.calls, 0)
        // second time: served from the cache even if the library no longer answers
        r.library.throwOnIndex = MusicUserError.forbidden
        let second = await r.resolver.resolve(libTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(second, .resolved(catalogID: "10", isrc: "INLINE"))
    }

    func testLibraryMatchWithoutInlineISRCFallsBackToTheResolver() async throws {
        let r = try Rig(songs: [song("i.1", "10", "Song")]); r.isrc.table["10"] = "FROMAPI"
        let res = await r.resolver.resolve(libTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(res, .resolved(catalogID: "10", isrc: "FROMAPI"))
    }

    func testAmbiguousIsSettledByHistoryOnlyWhenExactlyOneCandidateAppears() async throws {
        let songs = [song("i.1", "10", "Song"), song("i.2", "11", "Song")]
        let one = try Rig(songs: songs, history: ["77", "11", "5"]); one.isrc.table["11"] = "I11"
        let a = await one.resolver.resolve(libTrack(), listenedAt: one.clock.t, now: one.clock.t)
        XCTAssertEqual(a, .resolved(catalogID: "11", isrc: "I11"))
        let both = try Rig(songs: songs, history: ["10", "11"])
        let b = await both.resolver.resolve(libTrack(), listenedAt: both.clock.t, now: both.clock.t)
        XCTAssertEqual(b, .unmatched(.ambiguous, catalogID: nil))
        let none = try Rig(songs: songs, history: ["77"])
        let c = await none.resolver.resolve(libTrack(), listenedAt: none.clock.t, now: none.clock.t)
        XCTAssertEqual(c, .unmatched(.ambiguous, catalogID: nil))
        let noHistory = try Rig(songs: songs, history: nil)
        let d = await noHistory.resolver.resolve(libTrack(), listenedAt: noHistory.clock.t, now: noHistory.clock.t)
        XCTAssertEqual(d, .unmatched(.ambiguous, catalogID: nil))
    }

    func testTiebreakIsNotCached() async throws {
        let r = try Rig(songs: [song("i.1", "10", "Song"), song("i.2", "11", "Song")], history: ["11"]); r.isrc.table["11"] = "I11"
        _ = await r.resolver.resolve(libTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertNil(try r.store.matchCache.get(libTrack()))
    }

    func testNotLinkedIsUnmatched() async throws {
        let r = try Rig(songs: [song("i.1", nil, "Song")])
        let res = await r.resolver.resolve(libTrack(), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(res, .unmatched(.noCatalogLink, catalogID: nil))
    }

    func testNotFoundRefreshesThenWaitsOutTheGracePeriodThenGivesUp() async throws {
        let r = try Rig()
        r.library.afterRefresh = LibraryIndex(songs: [song("i.9", "99", "Brand New", "NEWISRC")])
        // refresh brings the song in → resolved
        let found = await r.resolver.resolve(libTrack("Brand New"), listenedAt: r.clock.t, now: r.clock.t)
        XCTAssertEqual(found, .resolved(catalogID: "99", isrc: "NEWISRC"))
        // genuinely absent: retry while young, definitive once old
        r.library.afterRefresh = nil
        let young = await r.resolver.resolve(libTrack("Ghost"), listenedAt: r.clock.t, now: r.clock.t.addingTimeInterval(60))
        XCTAssertEqual(young, .retryLater("not in library index yet"))
        let old = await r.resolver.resolve(libTrack("Ghost"), listenedAt: r.clock.t, now: r.clock.t.addingTimeInterval(ListenResolver.newSongGrace + 1))
        XCTAssertEqual(old, .unmatched(.notInLibrary, catalogID: nil))
    }

    func testTransientFailuresAreRetryNotUnmatched() async throws {
        let r = try Rig(); r.isrc.failing = true
        let a = await r.resolver.resolve(catalogTrack(), listenedAt: r.clock.t, now: r.clock.t)
        guard case .retryLater = a else { return XCTFail("\(a)") }
        let r2 = try Rig(); r2.library.throwOnIndex = MusicUserError.noUserToken
        let b = await r2.resolver.resolve(libTrack(), listenedAt: r2.clock.t, now: r2.clock.t)
        XCTAssertEqual(b, .retryLater("not signed in to Apple Music"))
    }
}

// MARK: pipeline

final class ScrobblePipelineTests: XCTestCase {
    func testResolvedListenIsSubmittedWithItsOriginalTimestampAndIDs() async throws {
        let r = try Rig(songs: [song("i.1", "10", "Song", "ISRC10")])
        let started = r.clock.t.addingTimeInterval(-600)
        try await r.pipeline.enqueue(track: libTrack(), listenedAt: started, played: 100)
        let reports = await r.pipeline.processDue()
        XCTAssertEqual(reports.map(\.outcome), ["submitted (ISRC ISRC10)"])
        XCTAssertEqual(r.sub.sent.count, 1)
        XCTAssertEqual(r.sub.sent[0].kind, "single")
        XCTAssertEqual((r.sub.sent[0].json["payload"] as! [[String: Any]])[0]["listened_at"] as? Int, Int(started.timeIntervalSince1970))
        XCTAssertEqual(r.sub.info(0)["isrc"] as? String, "ISRC10")
        XCTAssertEqual(r.sub.info(0)["apple_music_id"] as? String, "10")
        let c = try await r.pipeline.counts(); XCTAssertEqual(c.done, 1); XCTAssertEqual(c.pending, 0)
    }

    func testSubmittedListenCarriesUPCAndAppleCatalogIDs() async throws {
        // The library supplies the ISRC inline, so the album details need their own lookup.
        let r = try Rig(songs: [song("i.1", "10", "Song", "ISRC10")])
        r.isrc.details["10"] = CatalogSong(isrc: "ISRC10", albumID: "500", upc: "0602400000001", artistIDs: ["70"])
        try await r.pipeline.enqueue(track: libTrack(), listenedAt: r.clock.t, played: 100)
        _ = await r.pipeline.processDue()
        XCTAssertEqual(r.sub.info(0)["apple_music_id"] as? String, "10")
        XCTAssertEqual(r.sub.info(0)["apple_music_album_id"] as? String, "500")
        XCTAssertEqual(r.sub.info(0)["apple_music_artist_ids"] as? [String], ["70"])
        XCTAssertEqual(r.sub.info(0)["upc"] as? String, "0602400000001")
    }

    func testSubmittedListenUsesTheCatalogSongURL() async throws {
        let r = try Rig(songs: [song("i.1", "10", "Song", "ISRC10")])
        let url = "https://music.apple.com/us/album/x/500?i=10"
        r.isrc.details["10"] = CatalogSong(isrc: "ISRC10", url: url)
        try await r.pipeline.enqueue(track: libTrack(), listenedAt: r.clock.t, played: 100)
        _ = await r.pipeline.processDue()
        XCTAssertEqual(r.sub.info(0)["origin_url"] as? String, url)
    }

    func testFailedDetailLookupKeepsTheListenQueued() async throws {
        // The server has no edit endpoint, so a listen sent now would never get its UPC.
        let r = try Rig(songs: [song("i.1", "10", "Song", "ISRC10")]); r.isrc.detailsFailing = true
        try await r.pipeline.enqueue(track: libTrack(), listenedAt: r.clock.t, played: 100)
        _ = await r.pipeline.processDue()
        XCTAssertTrue(r.sub.sent.isEmpty)
        let c = try await r.pipeline.counts(); XCTAssertEqual(c.pending, 1)
        r.isrc.detailsFailing = false; r.clock.advance(3600)
        _ = await r.pipeline.processDue()
        XCTAssertEqual(r.sub.sent.count, 1)
        XCTAssertNil(r.sub.info(0)["upc"])
    }

    func testUnmatchedToggleOnSubmitsWithoutISRC() async throws {
        let r = try Rig(songs: [song("i.1", nil, "Song")], submitUnmatched: true)
        try await r.pipeline.enqueue(track: libTrack(), listenedAt: r.clock.t, played: 100)
        let reports = await r.pipeline.processDue()
        XCTAssertEqual(reports.map(\.outcome), ["submitted WITHOUT ISRC (noCatalogLink)"])
        XCTAssertNil(r.sub.info(0)["isrc"])
    }

    func testUnmatchedToggleOffSkips() async throws {
        let r = try Rig(songs: [song("i.1", nil, "Song")], submitUnmatched: false)
        try await r.pipeline.enqueue(track: libTrack(), listenedAt: r.clock.t, played: 100)
        _ = await r.pipeline.processDue()
        XCTAssertTrue(r.sub.sent.isEmpty)
        let c = try await r.pipeline.counts(); XCTAssertEqual(c.skipped, 1); XCTAssertEqual(c.pending, 0)
    }

    func testToggleNeverAppliesToTransientFailures() async throws {
        // Even with submit-unmatched ON, an outage must not push a listen out without its ISRC.
        let r = try Rig(submitUnmatched: true); r.isrc.failing = true
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100)
        let first = await r.pipeline.processDue()
        XCTAssertTrue(first[0].outcome.hasPrefix("will retry"))
        XCTAssertTrue(r.sub.sent.isEmpty)
        // not due again until the backoff passes
        let tooSoon = await r.pipeline.processDue(); XCTAssertTrue(tooSoon.isEmpty)
        r.clock.advance(31); r.isrc.failing = false; r.isrc.table["900"] = "ISRC900"
        let second = await r.pipeline.processDue()
        XCTAssertEqual(second.map(\.outcome), ["submitted (ISRC ISRC900)"])
        XCTAssertEqual(r.sub.sent.count, 1)
    }

    func testSubmitterFailureKeepsTheListenQueued() async throws {
        let r = try Rig(); r.isrc.table["900"] = "ISRC900"; r.sub.failNext = 1
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100)
        let a = await r.pipeline.processDue(); XCTAssertTrue(a[0].outcome.hasPrefix("will retry: submit failed"))
        r.clock.advance(31)
        let b = await r.pipeline.processDue(); XCTAssertEqual(b.map(\.outcome), ["submitted (ISRC ISRC900)"])
        XCTAssertEqual(r.sub.sent.count, 1)   // exactly once
    }

    func testBackoffGrowsAndCaps() async throws {
        let r = try Rig(); r.isrc.failing = true
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100)
        var gaps: [TimeInterval] = []
        for _ in 0..<6 {
            _ = await r.pipeline.processDue()
            let before = r.clock.t
            while (await r.pipeline.processDue()).isEmpty { r.clock.advance(10) }
            gaps.append(r.clock.t.timeIntervalSince(before))
        }
        XCTAssertEqual(gaps.prefix(4).map { Int($0) }, [30, 120, 600, 3600])
        XCTAssertEqual(Int(gaps[4]), 3600)   // capped
    }

    func testQueueSurvivesRestartAndProcessesOldestFirst() async throws {
        let path = NSTemporaryDirectory() + "pipeline-\(UUID().uuidString)/q.sqlite"
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        do {
            let r = try Rig(dbPath: path)
            try await r.pipeline.enqueue(track: libTrack("Second"), listenedAt: r.clock.t, played: 100)
            try await r.pipeline.enqueue(track: libTrack("First"), listenedAt: r.clock.t.addingTimeInterval(-3600), played: 100)
        }
        let r2 = try Rig(songs: [song("i.1", "10", "First", "I1"), song("i.2", "11", "Second", "I2")], dbPath: path)
        let reports = await r2.pipeline.processDue()
        XCTAssertEqual(reports.map(\.title), ["First", "Second"])
        XCTAssertEqual(r2.sub.sent.count, 2)
    }

    func testPlayingNowIsBestEffortAndNeverQueued() async throws {
        let r = try Rig(); r.isrc.table["900"] = "ISRC900"
        await r.pipeline.playingNow(catalogTrack())
        XCTAssertEqual(r.sub.sent[0].kind, "playing_now")
        XCTAssertEqual(r.sub.info(0)["isrc"] as? String, "ISRC900")
        r.isrc.failing = true
        await r.pipeline.playingNow(TrackInfo(title: "X", artist: "A", durationSeconds: 1, catalogID: "901"))
        XCTAssertEqual(r.sub.sent.count, 2)               // sent anyway, without ISRC
        XCTAssertNil(r.sub.info(1)["isrc"])
        let c = try await r.pipeline.counts(); XCTAssertEqual(c.pending + c.done + c.skipped, 0)
    }
}

// MARK: ListenBrainz submitter

private final class HTTPStub: HTTPTransport, @unchecked Sendable {
    var responses: [(Int, String, [String: String])] = []
    var throwing: Error?
    private(set) var requests: [URLRequest] = []
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if let throwing { throw throwing }
        let (code, body, headers) = responses.isEmpty ? (200, "", [:]) : responses.removeFirst()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!)
    }
}

final class ListenBrainzSubmitterTests: XCTestCase {
    private func make(_ url: String = "https://lb.example.com", _ stub: HTTPStub = HTTPStub()) throws -> (ListenBrainzSubmitter, HTTPStub) {
        (try ListenBrainzSubmitter(baseURL: URL(string: url)!, token: "SECRET", transport: stub), stub)
    }

    func testEndpointNormalization() throws {
        for base in ["https://lb.example.com", "https://lb.example.com/", "https://lb.example.com/1", "https://lb.example.com/1/"] {
            XCTAssertEqual(try make(base).0.endpoint("submit-listens").absoluteString, "https://lb.example.com/1/submit-listens", base)
        }
        XCTAssertEqual(try make("https://example.com/lb").0.endpoint("validate-token").absoluteString, "https://example.com/lb/1/validate-token")
    }

    func testPlainHTTPOnlyForLoopback() throws {
        XCTAssertThrowsError(try make("http://lb.example.com")) { XCTAssertEqual($0 as? ListenBrainzSubmitter.ConfigError, .notHTTPS("http://lb.example.com")) }
        XCTAssertNoThrow(try make("http://localhost:8080"))
        XCTAssertNoThrow(try make("http://127.0.0.1:8080"))
        XCTAssertThrowsError(try make("ftp://lb.example.com"))
        XCTAssertThrowsError(try make("not a url"))
    }

    func testPlainHTTPAllowedOnlyForExplicitlyNamedHosts() throws {
        let allowed: Set<String> = ["mac-mini.tail1234.ts.net", "100.101.102.103"]
        func attempt(_ url: String, _ hosts: Set<String>) throws { _ = try ListenBrainzSubmitter(baseURL: URL(string: url)!, token: "t", allowHTTPHosts: hosts, transport: HTTPStub()) }
        XCTAssertNoThrow(try attempt("http://mac-mini.tail1234.ts.net:8000", allowed))
        XCTAssertNoThrow(try attempt("http://MAC-MINI.tail1234.ts.net:8000", allowed))      // case-insensitive
        XCTAssertNoThrow(try attempt("http://100.101.102.103:8000", allowed))
        // no auto-trust by name or range
        XCTAssertThrowsError(try attempt("http://mac-mini.tail1234.ts.net:8000", []))
        XCTAssertThrowsError(try attempt("http://100.101.102.104:8000", allowed))
        XCTAssertThrowsError(try attempt("http://other.ts.net:8000", allowed))
        XCTAssertThrowsError(try attempt("http://100.64.0.1", []))
    }

    func testAllowedHostsParsing() {
        XCTAssertEqual(ListenBrainzSubmitter.allowedHTTPHosts(["LGAIR_LB_ALLOW_HTTP_HOST": " a.ts.net , 100.1.2.3,,"]), ["a.ts.net", "100.1.2.3"])
        XCTAssertTrue(ListenBrainzSubmitter.allowedHTTPHosts([:]).isEmpty)
    }

    func testSubmitSendsTokenHeaderAndBodyUnchanged() async throws {
        let (s, stub) = try make()
        let body = Data(#"{"listen_type":"single","payload":[]}"#.utf8)
        try await s.submit(kind: "single", body: body)
        let r = stub.requests[0]
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.url?.absoluteString, "https://lb.example.com/1/submit-listens")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Token SECRET")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(r.httpBody, body)
    }

    func testStatusMapping() async throws {
        let cases: [(Int, [String: String], SubmitError?)] = [
            (200, [:], nil), (401, [:], .unauthorized), (403, [:], .unauthorized),
            (429, ["Retry-After": "42"], .rateLimited(retryAfter: 42)), (429, [:], .rateLimited(retryAfter: nil)),
            (503, [:], .transient("HTTP 503")), (400, [:], .rejected(400, "bad")), (422, [:], .rejected(422, "bad")),
        ]
        for (code, headers, expected) in cases {
            let (s, stub) = try make(); stub.responses = [(code, "bad", headers)]
            do { try await s.submit(kind: "single", body: Data()); XCTAssertNil(expected, "HTTP \(code)") }
            catch { XCTAssertEqual(error as? SubmitError, expected, "HTTP \(code)") }
        }
    }

    func testNetworkErrorIsTransient() async throws {
        let (s, stub) = try make(); stub.throwing = URLError(.notConnectedToInternet)
        do { try await s.submit(kind: "single", body: Data()); XCTFail() }
        catch { guard case .transient = error as? SubmitError else { return XCTFail("\(error)") } }
    }

    func testValidateToken() async throws {
        let (s, stub) = try make()
        stub.responses = [(200, #"{"code":200,"message":"Token valid.","valid":true,"user_name":"alice"}"#, [:])]
        let valid = try await s.validateToken(); XCTAssertEqual(valid, .valid(userName: "alice"))
        XCTAssertEqual(stub.requests[0].url?.absoluteString, "https://lb.example.com/1/validate-token")
        XCTAssertEqual(stub.requests[0].httpMethod, "GET")
        stub.responses = [(200, #"{"valid":false}"#, [:])]; let a = try await s.validateToken(); XCTAssertEqual(a, .invalid)
        stub.responses = [(401, "", [:])]; let b = try await s.validateToken(); XCTAssertEqual(b, .invalid)
        stub.responses = [(404, "", [:])]; let c = try await s.validateToken(); XCTAssertEqual(c, .unsupported)
    }
}

// MARK: pipeline reaction to submit errors

private final class ErrorSubmitter: Submitter, @unchecked Sendable {
    var script: [SubmitError?] = []
    private(set) var attempts: [String] = []
    func submit(kind: String, body: Data) async throws {
        let title = ((try JSONSerialization.jsonObject(with: body) as! [String: Any])["payload"] as! [[String: Any]])[0]["track_metadata"] as! [String: Any]
        attempts.append(title["track_name"] as! String)
        if !script.isEmpty, let e = script.removeFirst() { throw e }
    }
}

final class PipelineSubmitErrorTests: XCTestCase {
    private func rig(_ errors: [SubmitError?]) throws -> (ScrobblePipeline, ErrorSubmitter, Clock) {
        let clock = Clock(), isrc = FakeISRC(), sub = ErrorSubmitter(); sub.script = errors
        isrc.table = ["901": "I1", "902": "I2", "903": "I3"]
        let store = try PipelineStore(path: ":memory:")
        let resolver = ListenResolver(isrc: isrc, library: FakeLibrary(), history: nil, store: store)
        return (ScrobblePipeline(config: PipelineConfig(), resolver: resolver, submitter: sub, store: store, now: { clock.t }), sub, clock)
    }
    private func t(_ n: Int) -> TrackInfo { TrackInfo(title: "T\(n)", artist: "A", durationSeconds: 100, catalogID: "90\(n)") }

    func testPermanentRejectionFailsThatListenOnlyAndNeverRetriesIt() async throws {
        let (p, sub, clock) = try rig([.rejected(400, "missing artist_name"), nil])
        try await p.enqueue(track: t(1), listenedAt: clock.t, played: 50)
        try await p.enqueue(track: t(2), listenedAt: clock.t.addingTimeInterval(1), played: 50)
        let reports = await p.processDue()
        XCTAssertTrue(reports[0].outcome.hasPrefix("FAILED permanently"))
        XCTAssertEqual(reports[1].outcome, "submitted (ISRC I2)")
        clock.advance(7200)
        let none = await p.processDue(); XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(sub.attempts, ["T1", "T2"])
        let c = try await p.counts(); XCTAssertEqual(c.failed, 1); XCTAssertEqual(c.done, 1); XCTAssertEqual(c.pending, 0)
    }

    func testRateLimitHaltsThePassAndHonoursRetryAfter() async throws {
        let (p, sub, clock) = try rig([.rateLimited(retryAfter: 900), nil, nil])
        try await p.enqueue(track: t(1), listenedAt: clock.t, played: 50)
        try await p.enqueue(track: t(2), listenedAt: clock.t.addingTimeInterval(1), played: 50)
        let first = await p.processDue()
        XCTAssertEqual(first.count, 1)                       // second listen not even attempted
        XCTAssertEqual(sub.attempts, ["T1"])
        clock.advance(600)                                   // beyond the 30s backoff, short of Retry-After
        let early = await p.processDue(); XCTAssertTrue(early.isEmpty)
        clock.advance(301)
        let later = await p.processDue()
        XCTAssertEqual(later.map(\.outcome), ["submitted (ISRC I1)", "submitted (ISRC I2)"])
    }

    func testBadTokenIsReportedLoudlyAndRetriedSlowly() async throws {
        let (p, sub, clock) = try rig([.unauthorized, nil])
        try await p.enqueue(track: t(1), listenedAt: clock.t, played: 50)
        let r = await p.processDue()
        XCTAssertTrue(r[0].outcome.contains("rejected the ListenBrainz token"))
        XCTAssertTrue(r[0].outcome.contains("air-auth listenbrainz"))
        clock.advance(31)
        let again = await p.processDue(); XCTAssertEqual(again.map(\.outcome), ["submitted (ISRC I1)"])   // fixed token → goes through
        XCTAssertEqual(sub.attempts, ["T1", "T1"])
    }
}

// MARK: duplicate submission (regression: concurrent processDue passes re-sent the same row)

private final class SlowSubmitter: Submitter, @unchecked Sendable {
    private let lock = NSLock()
    private var titles: [String] = []
    var sentTitles: [String] { lock.lock(); defer { lock.unlock() }; return titles }
    func submit(kind: String, body: Data) async throws {
        try await Task.sleep(nanoseconds: 80_000_000)   // a real network round trip: the actor is free to re-enter here
        let md = ((try JSONSerialization.jsonObject(with: body) as! [String: Any])["payload"] as! [[String: Any]])[0]["track_metadata"] as! [String: Any]
        lock.lock(); titles.append(md["track_name"] as! String); lock.unlock()
    }
}

final class DuplicateSubmissionTests: XCTestCase {
    private func pipeline(store: PipelineStore, sub: Submitter, clock: Clock) -> ScrobblePipeline {
        let isrc = FakeISRC(); isrc.table = ["900": "ISRC900"]
        let resolver = ListenResolver(isrc: isrc, library: FakeLibrary(), history: nil, store: store)
        return ScrobblePipeline(config: PipelineConfig(), resolver: resolver, submitter: sub, store: store, now: { clock.t })
    }

    func testConcurrentPassesOnOnePipelineSubmitOnce() async throws {
        let clock = Clock(), sub = SlowSubmitter(), store = try PipelineStore(path: ":memory:")
        let p = pipeline(store: store, sub: sub, clock: clock)
        try await p.enqueue(track: catalogTrack(), listenedAt: clock.t, played: 100)
        async let a = p.processDue()      // e.g. the "just crossed the threshold" pass
        async let b = p.processDue()      // e.g. the 5-second timer pass
        _ = await (a, b)
        XCTAssertEqual(sub.sentTitles, ["Streamed"])
        let c = try await p.counts(); XCTAssertEqual(c.done, 1); XCTAssertEqual(c.pending, 0)
    }

    func testTwoPipelinesSharingOneDatabaseSubmitOnce() async throws {
        let clock = Clock(), sub = SlowSubmitter(), store = try PipelineStore(path: ":memory:")
        let p1 = pipeline(store: store, sub: sub, clock: clock), p2 = pipeline(store: store, sub: sub, clock: clock)   // stands in for two processes
        try await p1.enqueue(track: catalogTrack(), listenedAt: clock.t, played: 100)
        async let a = p1.processDue()
        async let b = p2.processDue()
        _ = await (a, b)
        XCTAssertEqual(sub.sentTitles, ["Streamed"])
    }

    func testListenQueuedDuringARunningPassIsStillSentPromptly() async throws {
        let clock = Clock(), sub = SlowSubmitter(), store = try PipelineStore(path: ":memory:")
        let p = pipeline(store: store, sub: sub, clock: clock)
        try await p.enqueue(track: TrackInfo(title: "First", artist: "A", durationSeconds: 100, catalogID: "900"), listenedAt: clock.t, played: 50)
        async let running = p.processDue()
        try await Task.sleep(nanoseconds: 20_000_000)
        try await p.enqueue(track: TrackInfo(title: "Second", artist: "A", durationSeconds: 100, catalogID: "900"), listenedAt: clock.t.addingTimeInterval(1), played: 50)
        _ = await p.processDue()          // arrives mid-pass: must not double-send, must not be lost
        _ = await running
        XCTAssertEqual(Set(sub.sentTitles), ["First", "Second"])
        XCTAssertEqual(sub.sentTitles.count, 2)
    }

    func testRowAbandonedMidSendIsRecoveredLater() async throws {
        let clock = Clock(), sub = FakeSubmitter(), store = try PipelineStore(path: ":memory:")
        let p = pipeline(store: store, sub: sub, clock: clock)
        let id = try await p.enqueue(track: catalogTrack(), listenedAt: clock.t, played: 100)
        // a crashed process left the row claimed
        try store.db.run("UPDATE pending_listens SET state = 'sending', updated = ? WHERE id = ?", [.double(clock.t.timeIntervalSince1970), .int(id)])
        let during = await p.processDue(); XCTAssertTrue(during.isEmpty)       // still looks in flight
        clock.advance(ScrobblePipeline.claimTimeout + 1)
        let after = await p.processDue(); XCTAssertEqual(after.map(\.outcome), ["submitted (ISRC ISRC900)"])
    }
}


final class RetryOnStartTests: XCTestCase {
    func testWaitingListensAreDueImmediatelyAfterRetryPendingNow() async throws {
        let clock = Clock(), isrc = FakeISRC(), sub = FakeSubmitter()
        isrc.table = ["900": "ISRC900"]
        let store = try PipelineStore(path: ":memory:")
        let resolver = ListenResolver(isrc: isrc, library: FakeLibrary(), history: nil, store: store)
        let p = ScrobblePipeline(config: PipelineConfig(), resolver: resolver, submitter: sub, store: store, now: { clock.t })
        sub.failNext = 1                                     // the server is not reachable / not configured yet
        try await p.enqueue(track: catalogTrack(), listenedAt: clock.t, played: 100)
        let first = await p.processDue(); XCTAssertTrue(first[0].outcome.hasPrefix("will retry"))
        let early = await p.processDue(); XCTAssertTrue(early.isEmpty)              // backing off
        try await p.retryPendingNow()                                               // e.g. the user just added a server
        let after = await p.processDue(); XCTAssertEqual(after.map(\.outcome), ["submitted (ISRC ISRC900)"])
    }
}

// MARK: reading listens back

final class ListenBrainzReaderTests: XCTestCase {
    private func make(_ stub: HTTPStub) throws -> ListenBrainzSubmitter {
        try ListenBrainzSubmitter(baseURL: URL(string: "https://lb.example.com")!, token: "SECRET", transport: stub)
    }

    private let sample = """
    {"payload":{"count":2,"latest_listen_ts":1791405130,"user_id":"alice","listens":[
      {"listened_at":1791405130,"recording_msid":"aaaa-1","track_metadata":{"artist_name":"Artist J","track_name":"Song P",
        "release_name":"Album K","additional_info":{"isrc":"JPU902202007","apple_music_id":"1474354201","duration_ms":275614,
        "submission_client":"Linked Gate AIR","linkedgate_air_timing":"estimated","artist_mbids":["x","y"]}}},
      {"listened_at":1791404768,"recording_msid":"bbbb-2","track_metadata":{"artist_name":"onoken & owl*tree","track_name":"Song R"}}]}}
    """

    func testBuildsAnAuthenticatedWindowQuery() async throws {
        let stub = HTTPStub(); stub.responses = [(200, sample, [:])]
        _ = try await make(stub).recentListens(user: "alice smith", count: 50, maxTimestamp: 1791405200)
        let r = stub.requests[0]
        XCTAssertEqual(r.httpMethod, "GET")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Token SECRET")
        XCTAssertEqual(r.url?.path, "/1/user/alice smith/listens")
        let q = Dictionary(uniqueKeysWithValues: URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(q, ["count": "50", "max_ts": "1791405200"])
    }

    func testRefusesBothTimeBoundsBecauseTheAPIDoes() async throws {
        let stub = HTTPStub()
        do { _ = try await make(stub).recentListens(user: "a", maxTimestamp: 2, minTimestamp: 1); XCTFail() }
        catch { XCTAssertEqual(error as? ListenBrainzSubmitter.ConfigError, .bothTimeBounds) }
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testCountIsClampedToTheDocumentedRange() async throws {
        let stub = HTTPStub(); stub.responses = [(200, sample, [:]), (200, sample, [:])]
        let s = try make(stub)
        _ = try await s.recentListens(user: "a", count: 99999); _ = try await s.recentListens(user: "a", count: 0)
        func count(_ i: Int) -> String? { URLComponents(url: stub.requests[i].url!, resolvingAgainstBaseURL: false)!.queryItems?.first { $0.name == "count" }?.value }
        XCTAssertEqual(count(0), "1000"); XCTAssertEqual(count(1), "1")
    }

    func testParsesListensAndReadsCustomKeysBack() async throws {
        let stub = HTTPStub(); stub.responses = [(200, sample, [:])]
        let listens = try await make(stub).recentListens(user: "alice")
        XCTAssertEqual(listens.map(\.listenedAt), [1791405130, 1791404768])               // newest first, as the API returns them
        XCTAssertEqual(listens[0].recordingMSID, "aaaa-1")
        XCTAssertEqual(listens[0].additionalInfo["apple_music_id"], "1474354201")           // a key ListenBrainz itself does not define
        XCTAssertEqual(listens[0].additionalInfo["linkedgate_air_timing"], "estimated")
        XCTAssertEqual(listens[0].additionalInfo["duration_ms"], "275614")                  // numbers are stringified
        XCTAssertNil(listens[0].additionalInfo["artist_mbids"])                              // non-scalars are skipped
        XCTAssertTrue(listens[1].additionalInfo.isEmpty)                                     // a listen without additional_info is fine
    }

    func testEmptyAndErrorResponses() async throws {
        let stub = HTTPStub(); stub.responses = [(204, "", [:]), (404, "no such user", [:]), (401, "", [:]), (200, "<html>", [:])]
        let s = try make(stub)
        let none = try await s.recentListens(user: "a"); XCTAssertEqual(none, [])
        do { _ = try await s.recentListens(user: "ghost"); XCTFail() } catch { XCTAssertEqual(error as? SubmitError, .rejected(404, "no such user")) }
        do { _ = try await s.recentListens(user: "a"); XCTFail() } catch { XCTAssertEqual(error as? SubmitError, .unauthorized) }
        do { _ = try await s.recentListens(user: "a"); XCTFail() } catch { guard case .transient = error as? SubmitError else { return XCTFail("\(error)") } }
    }
}


// MARK: listen identity

private func tempDB() -> String { NSTemporaryDirectory() + "pipeline-\(UUID().uuidString)/q.sqlite" }

final class ListenIdentityTests: XCTestCase {
    func testEveryQueuedListenGetsItsOwnUUIDAndTheDeviceID() async throws {
        let r = try Rig()
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100)
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t.addingTimeInterval(300), played: 100)
        let rows = try await r.pipeline.recentListens()
        XCTAssertEqual(Set(rows.map(\.uuid)).count, 2)
        XCTAssertEqual(Set(rows.map(\.originDevice)), [r.store.deviceID])
        XCTAssertEqual(Set(rows.map(\.provenance)), [.live])
        XCTAssertEqual(Set(rows.map(\.timing)), [.exact])
    }

    func testDeviceIDIsStableAcrossRestartsAndDistinctBetweenInstalls() throws {
        let path = tempDB()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let first = try PipelineStore(path: path).deviceID
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(try PipelineStore(path: path).deviceID, first)
        XCTAssertNotEqual(try PipelineStore(path: ":memory:").deviceID, first)
    }

    func testSubmittedListenCarriesTheIdentityKeys() async throws {
        let r = try Rig(); r.isrc.table["900"] = "ISRC900"
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100)
        let uuid = try await r.pipeline.recentListens()[0].uuid
        await r.pipeline.processDue()
        let i = r.sub.info(0)
        XCTAssertEqual(i["linkedgate_air_listen_id"] as? String, uuid.uuidString)
        XCTAssertEqual(i["linkedgate_air_origin_device"] as? String, r.store.deviceID)
        XCTAssertEqual(i["linkedgate_air_provenance"] as? String, "live")
        XCTAssertEqual(i["linkedgate_air_timing"] as? String, "exact")
    }

    func testReconstructedEstimateIsStoredAndSubmittedAsSuch() async throws {
        let r = try Rig(); r.isrc.table["900"] = "ISRC900"
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 0,
                                     provenance: .reconstructed, timing: .estimated, timingMethod: "history-first-seen")
        let row = try await r.pipeline.recentListens()[0]
        XCTAssertEqual(row.provenance, .reconstructed)
        XCTAssertEqual(row.timing, .estimated)
        await r.pipeline.processDue()
        XCTAssertEqual(r.sub.info(0)["linkedgate_air_timing_method"] as? String, "history-first-seen")
    }

    func testEnqueueingTheSameUUIDTwiceKeepsOneRow() async throws {
        let r = try Rig()
        let u = UUID()
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100, uuid: u)
        try await r.pipeline.enqueue(track: catalogTrack(), listenedAt: r.clock.t, played: 100, uuid: u)
        let rows = try await r.pipeline.recentListens()
        XCTAssertEqual(rows.count, 1)
    }

    /// The queue that shipped before identity existed: same DDL as the first version, with rows in every state.
    func testExistingQueueIsMigratedInPlaceAndNothingIsLost() async throws {
        let path = tempDB()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let track = String(decoding: try JSONEncoder().encode(catalogTrack()), as: UTF8.self)
        do {
            let old = try SQLiteDB(path: path)
            try old.run("""
            CREATE TABLE pending_listens (
              id INTEGER PRIMARY KEY AUTOINCREMENT, listened_at REAL NOT NULL, track_json TEXT NOT NULL, played REAL NOT NULL,
              state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL,
              outcome TEXT, created REAL NOT NULL, updated REAL NOT NULL)
            """)
            for (i, state) in ["done", "pending", "failed"].enumerated() {
                try old.run("INSERT INTO pending_listens (listened_at, track_json, played, state, next_attempt, created, updated) VALUES (?, ?, 100, ?, 0, 0, 0)",
                            [.double(1_800_000_000 + Double(i)), .text(track), .text(state)])
            }
        }
        let store = try PipelineStore(path: path)
        let r = try Rig(store: store)
        let rows = try await r.pipeline.recentListens()
        XCTAssertEqual(rows.map(\.state), ["failed", "pending", "done"])
        XCTAssertEqual(Set(rows.map(\.uuid)).count, 3)
        XCTAssertEqual(Set(rows.map(\.originDevice)), [store.deviceID])
        XCTAssertEqual(Set(rows.map(\.provenance)), [.live])
        XCTAssertEqual(Set(rows.map(\.timing)), [.exact])

        // Opening it again must not touch what the first migration assigned.
        let again = try await Rig(store: PipelineStore(path: path)).pipeline.recentListens()
        XCTAssertEqual(again.map(\.uuid), rows.map(\.uuid))
    }
}
