import XCTest
import Tracker
import ISRCResolver
@testable import Pipeline

// "Improve compatibility with other scrobblers" (docs/CROSS_DEVICE.md §9.5). The server listens below mirror what was read back from the
// owner's ListenBrainz account (FINDINGS "ListenBrainz read-back through Multi-Scrobbler"), titles scrubbed: a Melodiniq listen keeps
// `isrc` and an Apple `origin_url` but loses every `melodiniq_*` key; the Windows wrapper's listen has `isrc` and a Spotify `origin_url`.

private let t0 = 1_800_000_000
private func date(_ s: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(t0 + s)) }

private final class Clock: @unchecked Sendable { var t = date(0) }

/// Catalog ID "N" resolves to ISRC "ISRC0000000N"; "999" has a catalog song without one.
private struct Resolver: TrackResolving {
    func resolve(_ track: TrackInfo, listenedAt: Date, now: Date) async -> Resolution {
        guard let c = track.catalogID else { return .unmatched(.notInLibrary, catalogID: nil) }
        return c == "999" ? .unmatched(.noISRC, catalogID: c) : .resolved(catalogID: c, isrc: isrc(c))
    }
}
private func isrc(_ catalog: String) -> String { "ISRC0000000" + catalog }

private final class Submitted: Submitter, @unchecked Sendable {
    var listenedAt: [Int] = []
    func submit(kind: String, body: Data) async throws {
        let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        listenedAt += (obj["payload"] as! [[String: Any]]).compactMap { $0["listened_at"] as? Int }
    }
}

private final class Reader: ListenReading, @unchecked Sendable {
    var server: [RemoteListen] = []
    var error: Error?
    var calls = 0
    func listens(user: String, maxTimestamp: Int, count: Int) async throws -> [RemoteListen] {
        calls += 1
        if let error { throw error }
        return Array(server.filter { $0.listenedAt <= maxTimestamp }.sorted { $0.listenedAt > $1.listenedAt }.prefix(count))
    }
}

/// As a Melodiniq listen comes back through Multi-Scrobbler: ISRC and Apple origin_url kept, `melodiniq_*` dropped.
private func melodiniqOnServer(_ catalog: String, at s: Int) -> RemoteListen {
    RemoteListen(listenedAt: t0 + s, recordingMSID: "msid-\(catalog)-\(s)", trackName: "Track", artistName: "Artist",
                 additionalInfo: ["isrc": isrc(catalog), "origin_url": "https://music.apple.com/song/\(catalog)", "submission_client": "multi-scrobbler"])
}
/// As the owner's Windows wrapper's listen arrived: ISRC only, Spotify origin_url, no Apple ID.
private func wrapperOnServer(_ catalog: String, at s: Int) -> RemoteListen {
    RemoteListen(listenedAt: t0 + s, recordingMSID: "msid-w-\(catalog)-\(s)", trackName: "Rewritten title", artistName: "Rewritten artist",
                 additionalInfo: ["isrc": isrc(catalog), "origin_url": "https://open.spotify.com/track/x", "music_service_name": "Apple Music Wrapper"])
}

private struct Rig {
    let clock = Clock()
    let reader = Reader()
    let sub = Submitted()
    let pipeline: ScrobblePipeline

    init(enabled: Bool = true, account: Bool = true, user: String? = "owner") throws {
        let r = reader, c = clock
        let acc = account ? ListenAccount(reader: r, user: { user }) : nil
        pipeline = ScrobblePipeline(config: PipelineConfig(otherScrobblers: OtherScrobblersConfig(enabled: enabled, account: acc, hold: 1800, slack: 60)),
                                    resolver: Resolver(), submitter: sub, store: try PipelineStore(path: ":memory:"), now: { c.t })
    }

    /// A live listen this device sends at t0 (it shows up on the server: the canary), then two hours pass.
    func sendCanary(visible: Bool = true) async throws {
        try await pipeline.enqueue(track: track("100"), listenedAt: date(0), played: 200)
        await pipeline.processDue()
        if visible { reader.server.append(melodiniqOnServer("100", at: 0)) }
        clock.t = date(7200)
    }

    @discardableResult
    func reconstructed(_ catalog: String, at s: Int) async throws -> Int64 {
        try await pipeline.enqueue(track: track(catalog), listenedAt: date(s), played: 0, provenance: .reconstructed, timing: .estimated, timingMethod: "play-count-diff")
    }

    func row(_ id: Int64) async throws -> ListenRecord { try await pipeline.recentListens().first { $0.id == id }! }
}

private func track(_ catalog: String) -> TrackInfo { TrackInfo(title: "Track", artist: "Artist", durationSeconds: 200, catalogID: catalog) }

final class OtherScrobblersPipelineTests: XCTestCase {
    func testAPlayTheWrapperAlreadySentIsNotSubmittedAgain() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        rig.reader.server.append(wrapperOnServer("200", at: 3610))       // the estimate is 10 s off; the IDs match exactly
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        let r = try await rig.row(id)
        XCTAssertEqual(r.state, "skipped")
        XCTAssertTrue(r.outcome!.hasPrefix("covered:"), r.outcome!)
        XCTAssertEqual(rig.sub.listenedAt, [t0])                          // only the canary listen was ever sent
    }

    func testAPlayNobodySentIsSubmitted() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        rig.reader.server.append(wrapperOnServer("300", at: 3610))       // a different recording at the same time
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "done")
        XCTAssertEqual(rig.sub.listenedAt, [t0, t0 + 3600])
    }

    func testEachServerListenCoversOneCandidateOnly() async throws {
        // Two catch-up plays back to back, one of them also scrobbled by the wrapper: one is dropped, the other is still sent.
        let rig = try Rig()
        try await rig.sendCanary()
        rig.reader.server.append(wrapperOnServer("200", at: 3700))
        let a = try await rig.reconstructed("200", at: 3600), b = try await rig.reconstructed("200", at: 3800)
        await rig.pipeline.processDue()
        let states = [try await rig.row(a).state, try await rig.row(b).state]
        XCTAssertEqual(states.sorted(), ["done", "skipped"])
    }

    func testThisDevicesOwnListenOnTheServerDoesNotCoverACandidate() async throws {
        // The canary listen (catalog 100, at t0) is within the window of a reconstructed play of the same song 230 s later. It is ours,
        // recognised by time and ISRC even though the server dropped our melodiniq_* keys, so it is not "another scrobbler".
        let rig = try Rig()
        try await rig.sendCanary()
        let id = try await rig.reconstructed("100", at: 230)
        await rig.pipeline.processDue()
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "done")
    }

    func testNothingIsCheckedBeforeTheHoldTimeIsOver() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        let id = try await rig.reconstructed("200", at: 7000)            // ends at +7200, held until +9000
        let readsBefore = rig.reader.calls
        await rig.pipeline.processDue()
        let r = try await rig.row(id)
        XCTAssertEqual(r.state, "pending")
        XCTAssertTrue(r.outcome!.hasPrefix("waiting:"), r.outcome!)
        XCTAssertEqual(rig.reader.calls, readsBefore)
        rig.clock.t = date(9001)
        await rig.pipeline.processDue()
        let after = try await rig.row(id).state
        XCTAssertEqual(after, "done")
    }

    func testFailsClosedWhenThisDevicesListensAreNotVisible() async throws {
        // Forwarding broken or the wrong account: an empty answer must not read as "nobody scrobbled this".
        let rig = try Rig()
        try await rig.sendCanary(visible: false)
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        let r = try await rig.row(id)
        XCTAssertEqual(r.state, "pending")
        XCTAssertTrue(r.outcome!.hasPrefix("waiting:"), r.outcome!)
        XCTAssertEqual(rig.sub.listenedAt, [t0])
    }

    func testWaitsUntilThereIsAListenToConfirmTheAccountWith() async throws {
        let rig = try Rig()
        rig.clock.t = date(7200)
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "pending")
        XCTAssertTrue(rig.sub.listenedAt.isEmpty)
    }

    func testAServerThatCannotBeReadHoldsTheListenUntilTheUserSendsItAnyway() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        rig.reader.error = SubmitError.rejected(404, "Not Found")         // Multi-Scrobbler has no listens endpoint
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        let held = try await rig.row(id).state
        XCTAssertEqual(held, "held")

        let requeued = try await rig.pipeline.requeue(id: id)
        XCTAssertTrue(requeued)
        await rig.pipeline.processDue()                                   // approved: the check is skipped, the read still fails
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "done")
        XCTAssertEqual(rig.sub.listenedAt, [t0, t0 + 3600])
    }

    func testARestartLooksAtHeldListensAgain() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        rig.reader.error = SubmitError.rejected(404, "Not Found")
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        rig.reader.error = nil                                            // e.g. the user typed the right username in
        try await rig.pipeline.retryPendingNow()
        await rig.pipeline.processDue()
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "done")
    }

    func testRateLimitWaitsInsteadOfGivingUp() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        let id = try await rig.reconstructed("200", at: 3600)
        rig.reader.error = SubmitError.rateLimited(retryAfter: 120)
        await rig.pipeline.processDue()
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "pending")
    }

    func testWithoutAnISRCOnlyAPositiveMatchCounts() async throws {
        // A catalog-ID match proves the play was sent (another Melodiniq device); finding nothing proves nothing, so it is held.
        let rig = try Rig()
        try await rig.sendCanary()
        rig.reader.server.append(RemoteListen(listenedAt: t0 + 3600, recordingMSID: "m", trackName: "T", artistName: "A",
                                              additionalInfo: ["origin_url": "https://music.apple.com/song/999"]))
        let covered = try await rig.reconstructed("999", at: 3600)
        let unknown = try await rig.reconstructed("999", at: 5000)
        await rig.pipeline.processDue()
        let states = [try await rig.row(covered).state, try await rig.row(unknown).state]
        XCTAssertEqual(states, ["skipped", "held"])
    }

    func testNoAccountOrNoUsernameHolds() async throws {
        for rig in [try Rig(account: false), try Rig(user: nil)] {
            try await rig.sendCanary()
            let id = try await rig.reconstructed("200", at: 3600)
            await rig.pipeline.processDue()
            let state = try await rig.row(id).state
            XCTAssertEqual(state, "held")
        }
    }

    func testOffMeansCatchUpListensAreSentAsBefore() async throws {
        let rig = try Rig(enabled: false)
        try await rig.sendCanary()
        rig.reader.server.append(wrapperOnServer("200", at: 3610))
        let id = try await rig.reconstructed("200", at: 3600)
        await rig.pipeline.processDue()
        let state = try await rig.row(id).state
        XCTAssertEqual(state, "done")
        XCTAssertEqual(rig.reader.calls, 0)
    }

    func testLiveListensAreNeverChecked() async throws {
        let rig = try Rig()
        try await rig.sendCanary()
        try await rig.pipeline.enqueue(track: track("200"), listenedAt: date(7000), played: 200)
        await rig.pipeline.processDue()
        XCTAssertEqual(rig.reader.calls, 0)
        XCTAssertEqual(rig.sub.listenedAt, [t0, t0 + 7000])
    }
}

final class OtherScrobblerMatchTests: XCTestCase {
    func testAppleCatalogIDFromOriginURL() {
        XCTAssertEqual(OtherScrobblerMatch.appleCatalogID("https://music.apple.com/song/1474354201"), "1474354201")
        XCTAssertEqual(OtherScrobblerMatch.appleCatalogID("https://music.apple.com/jp/song/tower-of-flower/1474354201"), "1474354201")
        XCTAssertEqual(OtherScrobblerMatch.appleCatalogID("https://music.apple.com/us/album/x/1630061090?i=1474354201"), "1474354201")
        XCTAssertNil(OtherScrobblerMatch.appleCatalogID("https://open.spotify.com/track/1474354201"))
        XCTAssertNil(OtherScrobblerMatch.appleCatalogID("https://music.apple.com/us/album/x/1630061090"))
    }

    func testISRCMatchIgnoresHyphensAndCase() {
        let l = RemoteListen(listenedAt: 0, recordingMSID: nil, trackName: "", artistName: "", additionalInfo: ["isrc": "jp-u90-22-02007"])
        XCTAssertTrue(OtherScrobblerMatch.sameRecording(OtherScrobblerMatch.ids(l), isrc: "JPU902202007", catalogID: nil))
    }

    func testTitleAndArtistNeverMatch() {
        let l = RemoteListen(listenedAt: 100, recordingMSID: nil, trackName: "Track", artistName: "Artist", additionalInfo: [:])
        XCTAssertNil(OtherScrobblerMatch.covering(isrc: "X", catalogID: "1", window: 0...200, in: [l], sent: [], claimed: []))
    }
}

final class PublicReaderTests: XCTestCase {
    private final class Stub: HTTPTransport, @unchecked Sendable {
        var request: URLRequest?
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            self.request = request
            return (Data(#"{"payload":{"listens":[]}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testThePublicReaderSendsNoTokenAndOnlyToListenBrainz() async throws {
        let stub = Stub()
        _ = try await ListenBrainzSubmitter.publicReader(transport: stub).listens(user: "owner", maxTimestamp: 5, count: 10)
        XCTAssertEqual(stub.request?.url?.host, "api.listenbrainz.org")
        XCTAssertEqual(stub.request?.url?.path, "/1/user/owner/listens")
        XCTAssertNil(stub.request?.value(forHTTPHeaderField: "Authorization"))
    }
}
