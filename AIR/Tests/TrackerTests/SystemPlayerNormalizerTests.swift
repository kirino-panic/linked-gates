import XCTest
@testable import Tracker

// iOS system-player feed -> PlaybackEvent (docs/PORTABILITY.md §3, §7). Fixtures are trimmed player rows from the device spike
// (FINDINGS.md "iOS device spike"); the synthetic cases pin the quirks that run showed.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

private func item(_ title: String = "Song", store: String = "900", persistent: String = "p1", duration: Double = 100) -> PlayerItemInfo {
    PlayerItemInfo(storeID: store, persistentID: persistent, title: title, artist: "Artist", album: "Album", duration: duration)
}
private func snap(_ t: TimeInterval, _ state: PlayerSnapshot.State = .playing, pos: Double, rate: Double? = nil, item i: PlayerItemInfo? = item()) -> PlayerSnapshot {
    PlayerSnapshot(at: at(t), state: state, position: pos, rate: rate ?? (state == .playing ? 1 : 0), item: i)
}

private func replay(_ snaps: [PlayerSnapshot]) -> (events: [PlaybackEvent], listens: [(TrackInfo, Date, Double)]) {
    var n = SystemPlayerNormalizer(), tracker = PlaybackTracker()
    var events: [PlaybackEvent] = [], listens: [(TrackInfo, Date, Double)] = []
    for s in snaps {
        for e in n.ingest(s) {
            events.append(e)
            for o in tracker.handle(e) { if case let .listen(t, started, played) = o { listens.append((t, started, played)) } }
        }
    }
    return (events, listens)
}

/// A steady 1 Hz heartbeat of one playing item.
private func steady(from: TimeInterval, to: TimeInterval, startPos: Double = 0, item i: PlayerItemInfo = item()) -> [PlayerSnapshot] {
    stride(from: from, through: to, by: 1).map { snap($0, pos: startPos + ($0 - from), item: i) }
}

final class SystemPlayerNormalizerTests: XCTestCase {
    func testFirstSnapshotStartsTheItemWithItsExactCatalogID() {
        var n = SystemPlayerNormalizer()
        let e = n.ingest(snap(0, pos: 12))
        guard case let .trackChanged(track, _, pos, rate, cause) = e.first else { return XCTFail("\(e)") }
        XCTAssertEqual(track.catalogID, "900")
        XCTAssertEqual(track.libraryID, "p1")
        XCTAssertEqual(track.title, "Song"); XCTAssertEqual(track.durationSeconds, 100)
        XCTAssertEqual(pos, 12); XCTAssertEqual(rate, 1); XCTAssertEqual(cause, .newItem)
    }

    func testNoStoreIDMeansNoCatalogIDSoTheResolverUsesTheLibraryIndex() {
        for blank in ["0", ""] {
            var n = SystemPlayerNormalizer()
            guard case let .trackChanged(track, _, _, _, _) = n.ingest(snap(0, pos: 0, item: item(store: blank))).first else { return XCTFail() }
            XCTAssertNil(track.catalogID, "store ID '\(blank)' must never become a catalog ID")
            XCTAssertEqual(track.libraryID, "p1")
        }
    }

    func testAFullPlayThroughIsOneListenStartedWhenAudioStarted() {
        let r = replay(steady(from: 0, to: 60))
        XCTAssertEqual(r.listens.count, 1)
        XCTAssertEqual(r.listens[0].1, at(0))
    }

    func testPlayingWithRateZeroIsBufferingNotPlaying() {
        // state says playing, rate says silence (spike: 23 such rows). Credit starts only when rate > 0.
        var snaps = (0...9).map { snap(Double($0), .playing, pos: 0, rate: 0) }
        snaps += steady(from: 10, to: 70)
        let r = replay(snaps)
        XCTAssertEqual(r.listens.count, 1)
        XCTAssertEqual(r.listens[0].1, at(10))
    }

    func testPausedWithResidualRateIsNotPlaying() {
        var n = SystemPlayerNormalizer()
        _ = n.ingest(snap(0, pos: 5))
        let e = n.ingest(snap(1, .paused, pos: 6, rate: 1))
        XCTAssertEqual(e, [.rateChanged(at: at(1), position: 6, rate: 0)])
    }

    func testPauseAndResumeDoNotCreateAListen() {
        var snaps = steady(from: 0, to: 30)
        snaps += (31...50).map { snap(Double($0), .paused, pos: 30) }
        snaps += (51...80).map { snap(Double($0), pos: 30 + Double($0 - 51)) }
        let r = replay(snaps)
        XCTAssertEqual(r.listens.count, 1)
    }

    func testSeekIsNotALoopAndNotANewListen() {
        var snaps = steady(from: 0, to: 20)
        snaps += steady(from: 21, to: 40, startPos: 70)         // jumped forward 50 s
        snaps += steady(from: 41, to: 50, startPos: 2)          // jumped back to the start, but nowhere near the end of the track
        let r = replay(snaps)
        XCTAssertEqual(r.events.filter { if case .seek = $0 { return true } else { return false } }.count, 2)
        XCTAssertFalse(r.events.contains { if case .trackChanged(_, _, _, _, .repeatLoop) = $0 { return true } else { return false } })
        XCTAssertEqual(r.listens.count, 1)
    }

    func testRepeatOneWrapIsALoopAndEachLoopIsItsOwnListen() {
        let i = item(duration: 40)
        var snaps: [PlayerSnapshot] = []
        for loop in 0..<3 { snaps += steady(from: Double(loop) * 40, to: Double(loop) * 40 + 39, item: i) }   // positions 0...39 each loop
        snaps.append(snap(120, pos: 0, item: i))
        let r = replay(snaps)
        XCTAssertEqual(r.events.filter { if case .trackChanged(_, _, _, _, .repeatLoop) = $0 { return true } else { return false } }.count, 3)
        XCTAssertEqual(r.listens.map(\.1), [at(0), at(40), at(80)])
    }

    func testStalePositionAtAnItemChangeIsNotTrustedAsTheNewItemsPosition() {
        // Spike: the notification for a new item still carries the old item's position (here 85 on a 46 s song). Starting credit
        // from that would put the listen 85 s in the past.
        let a = item("A", store: "1", persistent: "pa", duration: 90), b = item("B", store: "2", persistent: "pb", duration: 46)
        var snaps = steady(from: 0, to: 85, item: a)
        snaps.append(snap(86, .stopped, pos: 85, rate: 1, item: b))            // item changed; position and even rate are stale
        snaps.append(snap(86.5, .playing, pos: 85, item: b))                   // still stale
        snaps += steady(from: 87, to: 130, startPos: 0, item: b)               // real playback of B from 0
        let r = replay(snaps)
        XCTAssertEqual(r.listens.count, 2)
        XCTAssertEqual(r.listens[1].0.title, "B")
        XCTAssertEqual(r.listens[1].1, at(87))
    }

    func testBurstOfIntermediateItemsOnResumeCreatesNoListensForThem() {
        // Returning from suspension delivers the whole queue walk at one instant; items that never played must not be credited.
        let a = item("A", store: "1", persistent: "pa"), b = item("B", store: "2", persistent: "pb"), c = item("C", store: "3", persistent: "pc")
        var snaps = steady(from: 0, to: 5, item: a)
        snaps.append(snap(300, .stopped, pos: 5, item: b))
        snaps.append(snap(300, .stopped, pos: 5, item: c))
        snaps += steady(from: 301, to: 360, item: c)
        let r = replay(snaps)
        XCTAssertEqual(r.listens.map { $0.0.title }, ["C"])
    }

    func testTimeWhileSuspendedIsNeverCredited() {
        // 20 s heard, then 200 s of silence in the feed (app suspended), then the same song carries on.
        var snaps = steady(from: 0, to: 20)
        snaps += steady(from: 220, to: 240, startPos: 60)
        let r = replay(snaps)
        XCTAssertTrue(r.listens.isEmpty, "20 s + 20 s of observed play on a 100 s song is under the threshold; the gap must add nothing")
    }

    // A song that carries on across a suspension is proven to have played continuously when its position advanced exactly as much as the
    // clock did (a pause makes it advance less, a seek makes it jump). Without this a song heard mostly while the app was suspended never reaches
    // its threshold: the Now Playing screen showed 0:38 of credit for a play that was 3:05 in (iPhone, 2026-10-25).
    func testPlaybackThatProvablyContinuedAcrossASuspensionIsCredited() {
        let i = item(duration: 200)                                    // threshold 100 s
        var snaps = steady(from: 0, to: 20, item: i)                   // 20 s watched
        snaps += steady(from: 120, to: 130, startPos: 120, item: i)    // away 100 s; position advanced 100 s: it never stopped
        let r = replay(snaps)
        XCTAssertEqual(r.listens.count, 1)
        XCTAssertEqual(r.listens[0].1, at(0), "the start time is still the real one")
        XCTAssertEqual(r.listens[0].2, 100, accuracy: 6, "emitted when the 100 s threshold is crossed: 20 s watched + 80 s of the proven silence")
    }

    func testAPauseDuringTheGapMeansItIsNotCredited() {
        let i = item(duration: 200)
        var snaps = steady(from: 0, to: 20, item: i)
        snaps += steady(from: 120, to: 135, startPos: 50, item: i)     // away 100 s but the position only moved 30 s: it was paused
        XCTAssertTrue(replay(snaps).listens.isEmpty, "35 s credited at most, under the 100 s threshold")
    }

    func testAFrozenFirstReadingAfterResumeDoesNotLoseTheCredit() {
        let i = item(duration: 200)
        var snaps = steady(from: 0, to: 20, item: i)
        snaps.append(snap(120, pos: 20, item: i))                      // the player hands back the old position first
        snaps += steady(from: 120.5, to: 130, startPos: 120.5, item: i)
        XCTAssertEqual(replay(snaps).listens.count, 1)
    }

    func testNothingPlayingAfterAnItemStopsPausesTheTracker() {
        var n = SystemPlayerNormalizer()
        _ = n.ingest(snap(0, pos: 10))
        let e = n.ingest(snap(5, .stopped, pos: 15, rate: 0, item: nil))
        XCTAssertEqual(e, [.rateChanged(at: at(5), position: 15, rate: 0)])
        XCTAssertTrue(n.ingest(snap(6, .stopped, pos: 0, rate: 0, item: nil)).isEmpty)
    }

    func testRefinedDurationIsReportedAsAnUpdate() {
        var n = SystemPlayerNormalizer()
        _ = n.ingest(snap(0, pos: 1, item: item(duration: 0)))
        let e = n.ingest(snap(1, pos: 2, item: item(duration: 200)))
        XCTAssertTrue(e.contains { if case let .trackUpdated(t) = $0 { return t.durationSeconds == 200 } else { return false } })
    }

    func testEachPlayStartSendsNowPlayingOnceIncludingEveryRepeatLoop() {
        // "Now playing" is the tracker's `.playingNow`, which the engine sends to the server as playing_now.
        func nowPlaying(_ snaps: [PlayerSnapshot]) -> Int {
            var n = SystemPlayerNormalizer(), t = PlaybackTracker(), count = 0
            for s in snaps { for e in n.ingest(s) { for o in t.handle(e) { if case .playingNow = o { count += 1 } } } }
            return count
        }
        XCTAssertEqual(nowPlaying(steady(from: 0, to: 20)), 1)
        let i = item(duration: 40)
        var loops: [PlayerSnapshot] = []
        for loop in 0..<3 { loops += steady(from: Double(loop) * 40, to: Double(loop) * 40 + 39, item: i) }
        loops.append(snap(120, pos: 0, item: i))
        XCTAssertEqual(nowPlaying(loops), 4)
        // Paused at launch: nothing is playing, so nothing is announced until audio starts.
        XCTAssertEqual(nowPlaying((0...5).map { snap(Double($0), .paused, pos: 10) } + steady(from: 6, to: 12, startPos: 10)), 1)
    }

    func testRecorderFormatRoundTripsAndSkipsGarbageLines() throws {
        let a = snap(0, pos: 1), b = snap(1, .paused, pos: 2, item: nil)
        var data = try PlayerSnapshotLog.line(a)
        data += Data("not json\n".utf8)
        data += try PlayerSnapshotLog.line(b)
        XCTAssertEqual(PlayerSnapshotLog.read(data), [a, b])
    }

    func testArtworkReachesTheTrackAndALateArrivalUpdatesItWithoutANewListen() {
        let cover = Data([0xFF, 0xD8, 0xFF, 0x01])
        var withArt = item(); withArt.artworkData = cover
        var n = SystemPlayerNormalizer()
        guard case let .trackChanged(first, _, _, _, _) = n.ingest(snap(0, pos: 0)).first else { return XCTFail() }
        XCTAssertNil(first.artworkData)
        let e = n.ingest(snap(1, pos: 1, item: withArt))
        XCTAssertTrue(e.contains { if case let .trackUpdated(t) = $0 { return t.artworkData == cover } else { return false } }, "\(e)")
        XCTAssertFalse(e.contains { if case .trackChanged = $0 { return true } else { return false } })
        XCTAssertEqual(replay(steady(from: 0, to: 2) + steady(from: 3, to: 60, startPos: 3, item: withArt)).listens.count, 1)
    }

    func testRecorderLogLeavesArtworkOut() throws {
        var i = item(); i.artworkData = Data(repeating: 7, count: 4096)
        let line = try PlayerSnapshotLog.line(snap(0, pos: 1, item: i))
        XCTAssertLessThan(line.count, 1024)
        XCTAssertNil(PlayerSnapshotLog.read(line).first?.item?.artworkData)
    }

    // MARK: real device runs

    private func fixture(_ name: String) throws -> [PlayerSnapshot] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { PlayerSnapshot(spikeRow: Data($0.utf8)) }
    }

    func testRealForegroundRepeatOneGivesOneListenPerLoop() throws {
        // iPhone 17 Pro Max, iOS 27: "Song O", 51 s, repeat-one, app in the foreground for ~150 s (≈3 loops).
        let r = replay(try fixture("ios-repeat-one-foreground.jsonl"))
        let loops = r.listens.filter { $0.0.catalogID == "8021528906" }
        XCTAssertEqual(loops.count, 3)
        // Each loop is one track length apart (wrap seen at 198.8, 249.5, 300.3 s into the session).
        let gaps = zip(loops, loops.dropFirst()).map { $1.1.timeIntervalSince($0.1) }
        for g in gaps { XCTAssertEqual(g, 50.7, accuracy: 1.5) }
        XCTAssertTrue(loops.allSatisfy { $0.0.durationSeconds.map { abs($0 - 51) < 1 } ?? false })
    }

    /// Recorded by the iPhone app itself (`-recordSessions YES`), 2026-10-25: one 196.5 s song, started paused at 12 s, played in the foreground.
    /// The feed went silent for 28 s at 145 s (the position advanced 27.8 s over 27.9 s of clock). Before the continuity credit that stall
    /// was dropped, so Now Playing lagged Apple Music by the length of every such stall.
    func testRealForegroundPlayWithAStallIsCreditedLikeItsPosition() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ios-foreground-play-with-stall.jsonl")
        let snaps = PlayerSnapshotLog.read(try Data(contentsOf: url))
        XCTAssertEqual(snaps.count, 163)
        let r = replay(snaps)
        XCTAssertEqual(r.listens.count, 1, "threshold is half of 196.5 s")
        // The play began when the position was 0: playing rows give `at - position` as the start, and it must match the reported start.
        let playing = snaps.filter { $0.state == .playing && $0.rate > 0 }
        let impliedStart = playing[0].at.addingTimeInterval(-playing[0].position)
        XCTAssertEqual(r.listens[0].1.timeIntervalSince(impliedStart), 0, accuracy: 1.5)
        XCTAssertEqual(r.listens[0].2, 98.25, accuracy: 6, "emitted at the threshold")
        // What Now Playing shows is the tracker's credited time. At the end it must equal how far the song really advanced while it played,
        // stall included; without the continuity credit it fell 28 s short.
        var n = SystemPlayerNormalizer(), t = PlaybackTracker()
        for s in snaps { for e in n.ingest(s) { _ = t.handle(e) } }
        let advanced = snaps.last!.position - playing[0].position
        XCTAssertEqual(t.currentPlayedSeconds, advanced, accuracy: 3)
    }

    func testRealSuspendedRepeatOneCreditsNothingForTheTimeTheAppWasAsleep() throws {
        // "Song H" (35 s), repeat-one: ~11 s watched, then 233 s suspended (≈6 loops), then ~9 s watched. The count diff, not this
        // feed, recovers the six loops; the feed must not invent any, and must not credit the gap.
        let r = replay(try fixture("ios-repeat-one-suspended.jsonl"))
        XCTAssertTrue(r.listens.filter { $0.0.catalogID == "1625679281" }.isEmpty)
    }
}


extension PlayerSnapshot {
    /// One `kind: "player"` row of the device spike's JSONL (Tools/IOSPlaybackSpike) as a snapshot; nil for any other row.
    init?(spikeRow data: Data) {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["kind"] as? String == "player",
              let wall = o["wall"] as? Double, let st = (o["state"] as? Int).flatMap(PlayerSnapshot.State.init(rawValue:)),
              let pos = o["position"] as? Double, let rate = o["rate"] as? Double else { return nil }
        var item: PlayerItemInfo?
        if let i = o["item"] as? [String: Any], let title = i["title"] as? String {
            item = PlayerItemInfo(storeID: i["playbackStoreID"] as? String ?? "", persistentID: i["persistentID"] as? String ?? "", title: title,
                                  artist: i["artist"] as? String, album: i["album"] as? String, duration: i["duration"] as? Double)
        }
        self.init(at: Date(timeIntervalSince1970: wall), state: st, position: pos, rate: rate, item: item)
    }
}
