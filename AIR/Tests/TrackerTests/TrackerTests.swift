import XCTest
@testable import Tracker

// MARK: helpers

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
private func track(_ title: String = "Song", duration: Double? = 100, catalog: String? = "123") -> TrackInfo {
    TrackInfo(title: title, artist: "Artist", album: "Album", durationSeconds: duration, catalogID: catalog)
}
private func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

private func fixture(_ name: String) throws -> ReplayResult {
    let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"))
    return try LogReplay.run(url: url)
}

/// Drives a tracker with synthetic 1s ticks: playing from `from` to `to` (seconds since t0), position advancing at 1x from `pos`.
private func play(_ tr: inout PlaybackTracker, from: Double, to: Double, pos: Double, rate: Double = 1) -> [TrackerOutput] {
    var out: [TrackerOutput] = []
    var s = from
    while s < to {
        s = min(s + 1, to)
        out += tr.handle(.position(at: at(s), position: pos + (s - from), rate: rate))
    }
    return out
}

// MARK: real-log fixtures

final class FixtureTests: XCTestCase {
    func testStreamedTrackExposesCatalogID() throws {   // scenario 2
        let r = try fixture("02-streamed")
        XCTAssertEqual(r.playingNows.count, 1)
        XCTAssertEqual(r.playingNows[0].catalogID, "5793510379")
        XCTAssertNil(r.playingNows[0].libraryID)
        XCTAssertTrue(r.listens.isEmpty)   // ~18s of a 239s track
    }

    func testLibraryTrackHasNoCatalogID() throws {      // scenario 1
        let r = try fixture("01-library-song")
        XCTAssertEqual(r.playingNows.count, 1)
        XCTAssertNil(r.playingNows[0].catalogID)
        XCTAssertEqual(r.playingNows[0].libraryID, "8560683587054875254")
    }

    func testSameSongFromLibraryVersusCatalogContext() throws {   // scenario 10
        let r = try fixture("10-library-vs-catalog")
        XCTAssertEqual(r.playingNows.map(\.title), ["Song P", "Song P"])
        // Library → Songs: only a (per-read) persistent ID. Home/album context: the catalog ID.
        XCTAssertNil(r.playingNows[0].catalogID)
        XCTAssertEqual(r.playingNows[0].libraryID, "-7962538808033125492")
        XCTAssertEqual(r.playingNows[1].catalogID, "1474354201")
        XCTAssertNil(r.playingNows[1].libraryID)
    }

    func testRepeatOneCountsEachLoopAsSeparateListen() throws {   // scenario 5
        let r = try fixture("05-repeat-one")
        XCTAssertEqual(r.playingNows.count, 3)   // start + 2 loops
        XCTAssertEqual(r.listens.count, 2)       // 3rd loop only played ~1.7s
        XCTAssertEqual(r.listens[0].startedAt.timeIntervalSince1970, iso("2026-09-29T02:34:47Z").timeIntervalSince1970 + 0.449, accuracy: 0.6)
        XCTAssertEqual(r.listens[1].startedAt.timeIntervalSince(r.listens[0].startedAt), 50.8, accuracy: 0.5)
        let causes = r.events.compactMap { if case let .trackChanged(_, _, _, _, c) = $0.event { return c } else { return nil } }
        XCTAssertEqual(causes.filter { $0 == .repeatLoop }.count, 2)
    }

    func testRepeatOneOnAStreamedCatalogTrack() throws {          // scenario 11
        let r = try fixture("11-repeat-one-streamed")
        XCTAssertEqual(r.playingNows.count, 4)                     // first play + 3 loops
        XCTAssertTrue(r.playingNows.allSatisfy { $0.catalogID == "8285934474" })
        XCTAssertEqual(r.listens.count, 3)                         // the 4th loop was cut off after a few seconds
        // each loop is its own listen, one track-duration apart (121.2s)
        XCTAssertEqual(r.listens[1].startedAt.timeIntervalSince(r.listens[0].startedAt), 121.2, accuracy: 0.6)
        XCTAssertEqual(r.listens[2].startedAt.timeIntervalSince(r.listens[1].startedAt), 121.2, accuracy: 0.6)
        let causes = r.events.compactMap { if case let .trackChanged(_, _, _, _, c) = $0.event { return c } else { return nil } }
        XCTAssertEqual(causes.filter { $0 == .repeatLoop }.count, 3)
    }

    func testSeekBackToStartIsNotARepeat() throws {               // scenario 6
        let r = try fixture("06b-seek")
        let seeks = r.events.filter { if case .seek = $0.event { return true } else { return false } }
        XCTAssertEqual(seeks.count, 2)
        XCTAssertEqual(r.playingNows.count, 1)   // no new instance from the seek to 0:00
        XCTAssertEqual(r.listens.count, 1)       // ~31s of real playing on a 50.8s track → one listen
    }

    func testNaturalEndAndSeekAheadDoesNotOverCredit() throws {   // scenario 6, first run
        let r = try fixture("06a-natural-end")
        // 19.4s + 5.5s = ~24.8s played; the seek to 45s skipped the middle. Threshold is 25.4s.
        XCTAssertTrue(r.listens.isEmpty)
        XCTAssertEqual(r.playingNows.map(\.title), ["Song O", "Song E"])
    }

    func testPauseDoesNotCountAndPlayingNowWaitsForAudio() throws {   // scenario 7
        let r = try fixture("07-pause-resume")
        XCTAssertEqual(r.playingNows.count, 1)
        // Track changed at :07 but audio (rate>0) started at :18 — 'playing' was true for ~11s before that.
        let t = r.outputs.first!.at
        XCTAssertEqual(t.timeIntervalSince1970, iso("2026-09-29T02:41:18Z").timeIntervalSince1970 + 0.112, accuracy: 0.6)
        // 7.05s before the pause + ~16.7s after the resume; the 30s pause is excluded.
        XCTAssertEqual(r.tracker.currentPlayedSeconds, 23.7, accuracy: 1.5)
    }

    func testSkipClosesOldTrackAndStartsNew() throws {            // scenario 8
        let r = try fixture("08-skip")
        XCTAssertEqual(r.playingNows.map(\.title), ["Song B", "Song K"])
        XCTAssertTrue(r.listens.isEmpty)
        XCTAssertEqual(r.tracker.currentTrack?.title, "Song K")
        XCTAssertEqual(r.tracker.currentPlayedSeconds, 8.3, accuracy: 1.5)
    }

    func testSameSongQueuedTwiceIsTwoListens() throws {           // scenario 9
        let r = try fixture("09-queued-twice")
        XCTAssertEqual(r.listens.count, 2)
        XCTAssertEqual(Set(r.listens.map(\.track.title)), ["Song B"])
        XCTAssertEqual(r.listens[1].startedAt.timeIntervalSince(r.listens[0].startedAt), 51.4, accuracy: 0.5)
        XCTAssertEqual(r.playingNows.count, 3)
        let causes = r.events.compactMap { if case let .trackChanged(_, _, _, _, c) = $0.event { return c } else { return nil } }
        XCTAssertFalse(causes.contains(.repeatLoop))   // queue entry, not a loop
    }
}

// MARK: tracker state machine (synthetic)

final class TrackerStateMachineTests: XCTestCase {
    func testThresholdIsHalfDurationCappedAt240() {
        XCTAssertEqual(PlaybackTracker.threshold(duration: 100), 50)
        XCTAssertEqual(PlaybackTracker.threshold(duration: 1000), 240)
        XCTAssertNil(PlaybackTracker.threshold(duration: nil))
        XCTAssertNil(PlaybackTracker.threshold(duration: 0))
    }

    func testListenFiresOnceAtThreshold() {
        var tr = PlaybackTracker()
        var out = tr.handle(.trackChanged(track(duration: 100), at: at(0), position: 0, rate: 1, cause: .newItem))
        XCTAssertEqual(out, [.playingNow(track(duration: 100))])
        out = play(&tr, from: 0, to: 49, pos: 0)
        XCTAssertTrue(out.isEmpty)
        out = play(&tr, from: 49, to: 100, pos: 49)
        XCTAssertEqual(out.count, 1)
        guard case let .listen(_, startedAt, played) = out[0] else { return XCTFail() }
        XCTAssertEqual(startedAt, at(0))
        XCTAssertEqual(played, 50, accuracy: 0.001)
    }

    func testLongTrackCapsAt240() {
        var tr = PlaybackTracker()
        _ = tr.handle(.trackChanged(track(duration: 1000), at: at(0), position: 0, rate: 1, cause: .newItem))
        XCTAssertTrue(play(&tr, from: 0, to: 239, pos: 0).isEmpty)
        XCTAssertEqual(play(&tr, from: 239, to: 241, pos: 239).count, 1)
    }

    func testObservationGapsOver10sDoNotCount() {
        var tr = PlaybackTracker()
        _ = tr.handle(.trackChanged(track(duration: 1000), at: at(0), position: 0, rate: 1, cause: .newItem))
        _ = play(&tr, from: 0, to: 5, pos: 0)
        // machine slept: next observation 60s later
        _ = tr.handle(.position(at: at(65), position: 65, rate: 1))
        XCTAssertEqual(tr.currentPlayedSeconds, 5, accuracy: 0.001)
        _ = tr.handle(.position(at: at(66), position: 66, rate: 1))
        XCTAssertEqual(tr.currentPlayedSeconds, 6, accuracy: 0.001)
    }

    func testPauseTimeNotCounted() {
        var tr = PlaybackTracker()
        _ = tr.handle(.trackChanged(track(duration: 1000), at: at(0), position: 0, rate: 1, cause: .newItem))
        _ = play(&tr, from: 0, to: 10, pos: 0)
        _ = tr.handle(.rateChanged(at: at(10), position: 10, rate: 0))
        _ = tr.handle(.rateChanged(at: at(40), position: 10, rate: 1))   // 30s pause
        _ = play(&tr, from: 40, to: 45, pos: 10)
        XCTAssertEqual(tr.currentPlayedSeconds, 15, accuracy: 0.001)
    }

    func testStartingMidTrackCreditsOnlyObservedTime() {
        var tr = PlaybackTracker()
        let out = tr.handle(.trackChanged(track(duration: 100), at: at(0), position: 90, rate: 1, cause: .newItem))
        XCTAssertEqual(out.count, 1)
        XCTAssertTrue(play(&tr, from: 0, to: 3, pos: 90).isEmpty)
        XCTAssertEqual(tr.currentPlayedSeconds, 3, accuracy: 0.001)
    }

    func testPlayingNowWaitsForFirstPlayingRate() {
        var tr = PlaybackTracker()
        XCTAssertTrue(tr.handle(.trackChanged(track(), at: at(0), position: 0, rate: 0, cause: .newItem)).isEmpty)
        XCTAssertEqual(tr.handle(.rateChanged(at: at(11), position: 0, rate: 1)), [.playingNow(track())])
        // pause/resume does not re-announce
        _ = tr.handle(.rateChanged(at: at(15), position: 4, rate: 0))
        XCTAssertTrue(tr.handle(.rateChanged(at: at(20), position: 4, rate: 1)).isEmpty)
    }

    func testBriefRepeatRuleWithoutLoopCounter() {
        var tr = PlaybackTracker()
        _ = tr.handle(.trackChanged(track(duration: 60), at: at(0), position: 0, rate: 1, cause: .newItem))
        _ = play(&tr, from: 0, to: 58, pos: 0)
        // position wraps from last 5s to first 3s, no seek observed
        let out = tr.handle(.position(at: at(60), position: 0.5, rate: 1))
        XCTAssertEqual(out.filter { if case .playingNow = $0 { return true } else { return false } }.count, 1)
        XCTAssertEqual(tr.currentPlayedSeconds, 0, accuracy: 0.001)
        let l = play(&tr, from: 60, to: 95, pos: 0.5)
        XCTAssertEqual(l.count, 1)
        if case let .listen(_, startedAt, _) = l[0] { XCTAssertEqual(startedAt, at(59.5)) }
    }

    func testSeekToStartNeverStartsNewInstance() {
        var tr = PlaybackTracker()
        _ = tr.handle(.trackChanged(track(duration: 60), at: at(0), position: 0, rate: 1, cause: .newItem))
        _ = play(&tr, from: 0, to: 20, pos: 0)
        _ = tr.handle(.seek(at: at(20), from: 20, to: 57))
        _ = play(&tr, from: 20, to: 22, pos: 57)
        _ = tr.handle(.seek(at: at(22), from: 59, to: 0))
        let out = play(&tr, from: 22, to: 60, pos: 0)
        XCTAssertFalse(out.contains { if case .playingNow = $0 { return true } else { return false } })
        XCTAssertEqual(out.filter { if case .listen = $0 { return true } else { return false } }.count, 1)
    }

    func testTrackUpdateRefinesDuration() {
        // Adapter first reports duration 50 (threshold 25.0), then refines to 50.814 (threshold 25.407).
        var tr = PlaybackTracker()
        _ = tr.handle(.trackChanged(track(duration: 50), at: at(0), position: 0, rate: 1, cause: .newItem))
        XCTAssertTrue(play(&tr, from: 0, to: 24.9, pos: 0).isEmpty)
        _ = tr.handle(.trackUpdated(track(duration: 50.814)))
        XCTAssertTrue(play(&tr, from: 24.9, to: 25.2, pos: 24.9).isEmpty)   // would have fired under the old duration
        XCTAssertEqual(play(&tr, from: 25.2, to: 25.5, pos: 25.2).count, 1)
    }
}

// MARK: normalizer (synthetic adapter messages)

final class NormalizerTests: XCTestCase {
    private func music(_ extra: [String: Any] = [:]) -> [String: Any] {
        var p: [String: Any] = ["bundleIdentifier": "com.apple.Music", "title": "Song", "artist": "A", "album": "B",
                                "duration": 100.0, "elapsedTime": 0.0, "playbackRate": 1.0, "uniqueIdentifier": 555,
                                "contentItemIdentifier": "1::2", "timestamp": "2027-01-15T08:00:00Z"]
        for (k, v) in extra { p[k] = v }
        return p
    }
    private func msg(_ s: Double, diff: Bool = false, _ p: [String: Any]) -> AdapterMessage {
        AdapterMessage(receivedAt: at(s), diff: diff, payload: p)
    }

    func testItemIDParsing() {
        XCTAssertEqual(ItemID("63660::22869"), ItemID("63660::22869"))
        XCTAssertEqual(ItemID("63660:1:22869")?.loop, 1)
        XCTAssertEqual(ItemID("CFSH6ct3v2P::88686")?.queue, "CFSH6ct3v2P")
        XCTAssertNil(ItemID("weird"))
        XCTAssertTrue(ItemID("63660:1:22869")!.isRepeatLoop(of: ItemID("63660::22869")!))
        XCTAssertFalse(ItemID("CFSH6ct3v2P::88686")!.isRepeatLoop(of: ItemID("71878::88622")!))
    }

    func testCatalogVersusLibraryID() {
        var n = AdapterNormalizer()
        let e = n.ingest(msg(0, music(["uniqueIdentifier": 5793510379])))
        guard case let .trackChanged(t, _, _, _, _) = e[0] else { return XCTFail() }
        XCTAssertEqual(t.catalogID, "5793510379")
        var n2 = AdapterNormalizer()
        let e2 = n2.ingest(msg(0, music(["uniqueIdentifier": 8560683587054875254])))
        guard case let .trackChanged(t2, _, _, _, _) = e2[0] else { return XCTFail() }
        XCTAssertNil(t2.catalogID)
        XCTAssertEqual(t2.libraryID, "8560683587054875254")
    }

    func testOtherAppsAreIgnoredAndTakeoverPauses() {
        var n = AdapterNormalizer()
        XCTAssertTrue(n.ingest(msg(0, ["bundleIdentifier": "com.spotify.client", "title": "X", "playbackRate": 1.0])).isEmpty)
        _ = n.ingest(msg(1, music(["timestamp": "2027-01-15T08:00:01Z"])))   // timestamp == receipt time
        XCTAssertTrue(n.isPlaying)
        let e = n.ingest(msg(11, ["bundleIdentifier": "com.spotify.client", "title": "X", "playbackRate": 1.0]))
        XCTAssertEqual(e, [.rateChanged(at: at(11), position: 10, rate: 0)])
        XCTAssertFalse(n.isPlaying)
    }

    func testLoopCounterBumpIsRepeatLoop() {
        var n = AdapterNormalizer()
        _ = n.ingest(msg(0, music()))
        let e = n.ingest(msg(100, diff: true, ["contentItemIdentifier": "1:1:2", "elapsedTime": 0.02, "timestamp": "2027-01-15T08:01:40Z"]))
        guard case let .trackChanged(_, _, pos, _, cause) = e[0] else { return XCTFail("\(e)") }
        XCTAssertEqual(cause, .repeatLoop)
        XCTAssertEqual(pos, 0.02, accuracy: 0.001)
    }

    func testElapsedResetWithParseableIDButNoBumpIsSeek() {
        var n = AdapterNormalizer()
        _ = n.ingest(msg(0, music()))
        // at t=98 we'd naturally be at 98s; jump to 0 without a counter bump
        let e = n.ingest(msg(98, diff: true, ["elapsedTime": 0.0]))
        guard case let .seek(_, from, to) = e[0] else { return XCTFail("\(e)") }
        XCTAssertEqual(from, 98, accuracy: 0.001); XCTAssertEqual(to, 0)
    }

    func testElapsedWrapWithUnparseableIDIsPositionNotSeek() {
        var n = AdapterNormalizer()
        _ = n.ingest(msg(0, music(["contentItemIdentifier": "opaque"])))
        let e = n.ingest(msg(98, diff: true, ["elapsedTime": 0.5]))
        XCTAssertEqual(e, [.position(at: at(98), position: 0.5, rate: 1)])
        // ...but a jump mid-track is still a seek
        let e2 = n.ingest(msg(100, diff: true, ["elapsedTime": 40.0]))
        guard case .seek = e2[0] else { return XCTFail("\(e2)") }
    }

    // MARK: artwork

    private let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4, 5, 6, 7, 8])

    func testArtworkIsReadFromTheAdapterPayload() {
        var n = AdapterNormalizer()
        let e = n.ingest(msg(0, music(["artworkData": pngBytes.base64EncodedString(), "artworkMimeType": "image/png"])))
        guard case let .trackChanged(t, _, _, _, _) = e[0] else { return XCTFail("\(e)") }
        XCTAssertEqual(t.artworkData, pngBytes)
    }

    func testArtworkThatArrivesLaterIsAnnouncedAsATrackUpdate() {
        var n = AdapterNormalizer()
        _ = n.ingest(msg(0, music()))
        let e = n.ingest(msg(1, diff: true, ["artworkData": pngBytes.base64EncodedString()]))
        guard case let .trackUpdated(t) = e.first else { return XCTFail("\(e)") }
        XCTAssertEqual(t.artworkData, pngBytes)
        // unchanged artwork is not re-announced
        XCTAssertTrue(n.ingest(msg(2, diff: true, ["elapsedTime": 2.0])).allSatisfy { if case .trackUpdated = $0 { return false } else { return true } })
    }

    func testANewTrackNeverInheritsThePreviousTracksArtwork() {
        var n = AdapterNormalizer()
        _ = n.ingest(msg(0, music(["artworkData": pngBytes.base64EncodedString()])))
        let e = n.ingest(msg(100, music(["title": "Other", "contentItemIdentifier": "9::10", "uniqueIdentifier": 777])))   // full payload, no artwork yet
        guard case let .trackChanged(t, _, _, _, _) = e[0] else { return XCTFail("\(e)") }
        XCTAssertNil(t.artworkData)
    }

    func testArtworkIsNeverPersistedWithAQueuedListen() throws {
        let t = TrackInfo(title: "T", artist: "A", durationSeconds: 100, catalogID: "1", artworkData: Data(repeating: 7, count: 300_000))
        let json = try JSONEncoder().encode(t)
        XCTAssertLessThan(json.count, 500)
        XCTAssertNil(try JSONDecoder().decode(TrackInfo.self, from: json).artworkData)
        XCTAssertEqual(try JSONDecoder().decode(TrackInfo.self, from: json).title, "T")
    }

    func testTheTrackerKeepsTheLatestArtwork() {
        var tr = PlaybackTracker()
        let base = TrackInfo(title: "T", durationSeconds: 100, catalogID: "1")
        _ = tr.handle(.trackChanged(base, at: t0, position: 0, rate: 1, cause: .newItem))
        var withArt = base; withArt.artworkData = pngBytes
        _ = tr.handle(.trackUpdated(withArt))
        XCTAssertEqual(tr.currentTrack?.artworkData, pngBytes)
    }

    func testTickExtrapolatesAndClampsToDuration() {
        var n = AdapterNormalizer()
        _ = n.ingest(msg(0, music()))
        XCTAssertEqual(n.tick(at: at(30)), [.position(at: at(30), position: 30, rate: 1)])
        XCTAssertEqual(n.tick(at: at(500)), [.position(at: at(500), position: 100, rate: 1)])
    }
}

// MARK: payload

final class PayloadTests: XCTestCase {
    private func info(_ p: [String: Any]) -> [String: Any] {
        ((p["payload"] as! [[String: Any]])[0]["track_metadata"] as! [String: Any])["additional_info"] as! [String: Any]
    }

    func testSinglePayload() {
        let p = ListenBrainzPayload.single(track(duration: 239, catalog: "5793510379"), listenedAt: at(0), isrc: "USRC17607839")
        XCTAssertEqual(p["listen_type"] as? String, "single")
        XCTAssertEqual((p["payload"] as! [[String: Any]])[0]["listened_at"] as? Int, 1_800_000_000)
        let i = info(p)
        XCTAssertEqual(i["isrc"] as? String, "USRC17607839")
        XCTAssertEqual(i["duration_ms"] as? Int, 239_000)
        XCTAssertEqual(i["music_service"] as? String, "music.apple.com")
        XCTAssertEqual(i["apple_music_id"] as? String, "5793510379")
        XCTAssertEqual(i["origin_url"] as? String, "https://music.apple.com/song/5793510379")
        XCTAssertEqual(i["submission_client"] as? String, "Linked Gate AIR")
    }

    func testOriginURLIsTheCatalogAlbumURLSoAlbumAndSongIDsAreBothPresent() {
        let url = "https://music.apple.com/us/album/album-single/123?i=456"
        let i = info(ListenBrainzPayload.single(track(catalog: "456"), listenedAt: at(0), isrc: nil, release: ReleaseIDs(songURL: url)))
        XCTAssertEqual(i["origin_url"] as? String, url)
    }

    func testEmptyValuesAreLeftOutRatherThanSentAsEmptyStrings() {
        var t = track(catalog: "456")
        t.artist = ""; t.album = ""
        let p = ListenBrainzPayload.single(t, listenedAt: at(0), isrc: "", release: ReleaseIDs(albumID: "", upc: "", artistIDs: [""], songURL: ""))
        let md = (p["payload"] as! [[String: Any]])[0]["track_metadata"] as! [String: Any]
        XCTAssertNil(md["artist_name"]); XCTAssertNil(md["release_name"])
        let i = info(p)
        for key in ["isrc", "upc", "apple_music_album_id", "apple_music_artist_ids"] { XCTAssertNil(i[key], key) }
        XCTAssertEqual(i["origin_url"] as? String, "https://music.apple.com/song/456")
    }

    func testClientVersionIsTheAppsVersion() {
        XCTAssertEqual(ListenBrainzPayload.version(bundleID: "x.app", info: ["CFBundleShortVersionString": "2.3.4"]), "2.3.4")
        // Command-line tools and tests have no app version of their own.
        XCTAssertEqual(ListenBrainzPayload.version(bundleID: nil, info: nil), ListenBrainzPayload.fallbackVersion)
        XCTAssertEqual(ListenBrainzPayload.version(bundleID: "com.apple.dt.xctest.tool", info: ["CFBundleShortVersionString": "27.0"]),
                       ListenBrainzPayload.fallbackVersion)
    }

    func testIdentityKeysMarkEveryListenWithItsOriginAndHonesty() {
        let id = ListenIdentity(uuid: UUID(), originDevice: "dev-1", provenance: .live, timing: .exact)
        let i = info(ListenBrainzPayload.single(track(catalog: "1"), listenedAt: at(0), isrc: nil, identity: id))
        XCTAssertEqual(i["linkedgate_air_listen_id"] as? String, id.uuid.uuidString)
        XCTAssertEqual(i["linkedgate_air_origin_device"] as? String, "dev-1")
        XCTAssertEqual(i["linkedgate_air_provenance"] as? String, "live")
        XCTAssertEqual(i["linkedgate_air_timing"] as? String, "exact")
        XCTAssertNil(i["linkedgate_air_timing_method"])
    }

    func testReconstructedListenIsMarkedAsAnEstimateWithItsMethod() {
        let id = ListenIdentity(uuid: UUID(), originDevice: "dev-1", provenance: .reconstructed, timing: .estimated, timingMethod: "play-count-diff")
        let i = info(ListenBrainzPayload.single(track(catalog: "1"), listenedAt: at(0), isrc: nil, identity: id))
        XCTAssertEqual(i["linkedgate_air_provenance"] as? String, "reconstructed")
        XCTAssertEqual(i["linkedgate_air_timing"] as? String, "estimated")
        XCTAssertEqual(i["linkedgate_air_timing_method"] as? String, "play-count-diff")
    }

    func testPayloadWithoutIdentityCarriesNoAIRKeys() {
        let i = info(ListenBrainzPayload.single(track(catalog: "1"), listenedAt: at(0), isrc: nil))
        XCTAssertTrue(i.keys.filter { $0.hasPrefix("linkedgate_air_") }.isEmpty)
    }

    func testPlayingNowHasNoListenedAtAndLibraryTrackHasNoIDs() {
        let p = ListenBrainzPayload.playingNow(track(catalog: nil), isrc: nil)
        XCTAssertEqual(p["listen_type"] as? String, "playing_now")
        XCTAssertNil((p["payload"] as! [[String: Any]])[0]["listened_at"])
        let i = info(p)
        XCTAssertNil(i["isrc"]); XCTAssertNil(i["apple_music_id"]); XCTAssertNil(i["origin_url"])
    }
}
