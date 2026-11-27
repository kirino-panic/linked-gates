import XCTest
import Tracker
@testable import Pipeline

// docs/CROSS_DEVICE.md §2 and FINDINGS.md "Third spike run": library play-count diffs recover plays made while the app was suspended.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

private func item(id: String = "1625679281", lib: String? = "L1", title: String = "Song H", duration: Double? = 35, count: Int, lastPlayed: Date?,
                  added: Date? = nil) -> PlayCountItem {
    PlayCountItem(catalogID: id, libraryID: lib, title: title, artist: "Artist C", album: "Album", durationSeconds: duration, playCount: count, lastPlayed: lastPlayed,
                  dateAdded: added)
}
private func snap(_ takenAt: TimeInterval, _ items: PlayCountItem...) -> PlayCountSnapshot { PlayCountSnapshot(takenAt: at(takenAt), items: items) }
private func live(_ id: String = "1625679281", start: TimeInterval) -> LiveListenFact {
    LiveListenFact(track: TrackInfo(title: "Song H", artist: "Artist C", durationSeconds: 35, catalogID: id), listenedAt: at(start))
}

final class CatchUpPlannerTests: XCTestCase {
    func testFirstSnapshotOnlySetsABaseline() {
        let plan = CatchUpPlanner.plan(previous: nil, current: snap(1000, item(count: 4, lastPlayed: at(900))), live: [])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testSuspendedLoopsBecomeEstimatedCandidatesSpacedByDuration() {
        // The spike run: count 4 -> 10, last play ended at +829.5 s into a track of 35.13 s. Here 35 s for round numbers.
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 10, lastPlayed: at(900))), live: [])
        XCTAssertEqual(plan.candidates.count, 6)
        // lastPlayed is when the last counted play ENDED; listened_at is when a play STARTED.
        XCTAssertEqual(plan.candidates.map(\.listenedAt), (0..<6).map { at(900 - 35 - Double($0) * 35) }.reversed())
        XCTAssertEqual(Set(plan.candidates.map(\.track.catalogID)), ["1625679281"])
        XCTAssertTrue(plan.candidates.allSatisfy { $0.method == "play-count-diff" })
    }

    func testCandidateIdentityIsDeterministicSoARerunIsTheSameListen() {
        let a = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))), current: snap(1000, item(count: 6, lastPlayed: at(900))), live: [])
        let b = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))), current: snap(1000, item(count: 6, lastPlayed: at(900))), live: [])
        XCTAssertEqual(a.candidates.map(\.uuid), b.candidates.map(\.uuid))
        XCTAssertEqual(Set(a.candidates.map(\.uuid)).count, 2)
    }

    func testPlaysThatWereObservedLiveAreNotReconstructedAgain() {
        // 3 plays counted; 2 of them were seen live and completed inside the window.
        let prev = snap(0, item(count: 4, lastPlayed: at(-1000)))
        let cur = snap(1000, item(count: 7, lastPlayed: at(900)))
        let plan = CatchUpPlanner.plan(previous: prev, current: cur, live: [live(start: 300), live(start: 400)])
        XCTAssertEqual(plan.candidates.count, 1)
    }

    func testAllLiveMeansNothingToReconstruct() {
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 6, lastPlayed: at(900))), live: [live(start: 800), live(start: 865)])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testLiveListenIsMatchedByLibraryIDToo() {
        let l = LiveListenFact(track: TrackInfo(title: "Song H", durationSeconds: 35, libraryID: "L1"), listenedAt: at(300))
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 5, lastPlayed: at(335))), live: [l])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testALivePlayStillRunningAtTheSnapshotIsNotCountedYet() {
        // Started at 990 (35 s long), so Apple has not counted it at 1000: it must not use up a count.
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 5, lastPlayed: at(900))), live: [live(start: 990)])
        XCTAssertEqual(plan.candidates.count, 1)
    }

    func testCandidateOverlappingALiveListenIsDropped() {
        // Count rose by 1 but, going by start + duration, the live play (started 970) had not finished by the snapshot at 1000, so the
        // arithmetic does not use it up (it was paused, say). Its start is within one track length of the estimate (955): the same play.
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 5, lastPlayed: at(990))), live: [live(start: 970)])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testCountDroppingOrUnchangedProducesNothing() {
        let prev = snap(0, item(count: 4, lastPlayed: at(-1000)))
        XCTAssertTrue(CatchUpPlanner.plan(previous: prev, current: snap(1000, item(count: 4, lastPlayed: at(-1000))), live: []).candidates.isEmpty)
        XCTAssertTrue(CatchUpPlanner.plan(previous: prev, current: snap(1000, item(count: 2, lastPlayed: at(900))), live: []).candidates.isEmpty)
    }

    func testIncreaseWithoutARecentPlayIsASyncArtifactAndIgnored() {
        // A count that rose with a last-played date older than anything we were already told about, or older than the lag allowance
        // before the baseline, did not happen in this window.
        let older = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                        current: snap(1000, item(count: 9, lastPlayed: at(-1500))), live: [])
        XCTAssertTrue(older.candidates.isEmpty)
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 9, lastPlayed: at(-700))), live: [])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testItemsMissingFromTheBaselineWithoutARecentAddDateAreIgnored() {
        // Not in the baseline, and not added since: its old count is unknown, so its rise cannot be told apart from history.
        for added in [nil, at(-100_000)] {
            let plan = CatchUpPlanner.plan(previous: snap(0, item(id: "1", count: 1, lastPlayed: at(-5))),
                                           current: snap(1000, item(id: "1", count: 1, lastPlayed: at(-5)),
                                                         item(id: "2", lib: "L2", count: 3, lastPlayed: at(900), added: added)), live: [])
            XCTAssertTrue(plan.candidates.isEmpty)
        }
    }

    /// The owner's device, 2026-10-26: "Song J" (255.293 s) was added to the library part-way through a play made with the app
    /// closed. The baseline (taken just after 00:23) did not have it; at 08:16 it had count 1, last played 03:04:29.6. Catch-up ignored it as
    /// "new to the library". Added after the baseline means its count was 0 then, so the whole count happened in this window.
    func testASongAddedToTheLibraryDuringThePlayIsRecovered() {
        let dur = 255.293
        let plan = CatchUpPlanner.plan(previous: snap(0, item(id: "1", count: 21, lastPlayed: at(-7))),
                                       current: snap(28_372, item(id: "1", count: 21, lastPlayed: at(-7)),
                                                     item(id: "6092167499", lib: "4415521", title: "Song J", duration: dur, count: 1,
                                                          lastPlayed: at(9_679.6), added: at(9_600))), live: [])
        XCTAssertEqual(plan.candidates.map(\.track.catalogID), ["6092167499"])
        XCTAssertEqual(plan.candidates.first?.listenedAt, Date(timeIntervalSince1970: (t0.timeIntervalSince1970 + 9_679.6 - dur).rounded()))
    }

    func testEveryPlayOfANewlyAddedSongCountsAndLivePlaysStillSubtract() {
        // Added at 500, then played three times; the play at 700 was seen live, so two are left to reconstruct.
        let plan = CatchUpPlanner.plan(previous: snap(0, item(id: "1", count: 1, lastPlayed: at(-5))),
                                       current: snap(1000, item(id: "2", lib: "L2", count: 3, lastPlayed: at(900), added: at(500))),
                                       live: [LiveListenFact(track: TrackInfo(title: "Song H", durationSeconds: 35, catalogID: "2"), listenedAt: at(700))])
        XCTAssertEqual(plan.candidates.map(\.listenedAt), [at(830), at(865)])
    }

    func testWithoutADurationLoopsCannotBeSpacedSoTheItemIsSkipped() {
        let plan = CatchUpPlanner.plan(previous: snap(0, item(duration: nil, count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(duration: nil, count: 6, lastPlayed: at(900))), live: [])
        XCTAssertTrue(plan.candidates.isEmpty)
        XCTAssertEqual(plan.skipped.map(\.reason), [.noDuration])
    }

    func testAPlayInTheFutureIsRejected() {
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 5, lastPlayed: at(5000))), live: [])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testPlaysThatWouldHaveEndedBeforeTheWindowAreTrimmed() {
        // The count claims 10 plays but only about six 35 s plays fit between the snapshots: the rest belong to an earlier window.
        var cfg = CatchUpConfig(); cfg.maxCountLag = 0
        let plan = CatchUpPlanner.plan(previous: snap(800, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 14, lastPlayed: at(990))), live: [], config: cfg)
        XCTAssertEqual(plan.candidates.count, 6)
        XCTAssertEqual(plan.candidates.first?.listenedAt, at(780))
    }

    /// The third spike run (FINDINGS.md): "Song H", 35.133 s, count 4 -> 10 over a 233 s suspension. Times are seconds from the baseline snapshot.
    /// The loops really started at -10.7, 24.4, 59.5, 94.6, 129.7 and 164.8; Apple's last-played date was only known to the second (199.2).
    func testReplayOfTheRealSuspendedRepeatOneRun() {
        let dur = 35.133
        let plan = CatchUpPlanner.plan(previous: snap(0, item(duration: dur, count: 4, lastPlayed: at(-4000))),
                                       current: snap(233.2, item(duration: dur, count: 10, lastPlayed: at(199.2))), live: [])
        let actual: [TimeInterval] = [-10.7, 24.4, 59.5, 94.6, 129.7, 164.8]
        XCTAssertEqual(plan.candidates.count, 6)
        for (c, truth) in zip(plan.candidates, actual) {
            XCTAssertEqual(c.listenedAt.timeIntervalSince(t0), truth, accuracy: 1.5)
        }
    }

    // The fifth spike run (FINDINGS.md): Apple's count for a finished play can show up well after the play (> 62 s observed). A play that
    // ended before the previous snapshot but was counted after it must still be recovered, not mistaken for a sync from another device.
    func testACountThatLandsAfterTheNextSnapshotIsStillRecovered() {
        // Real run, seconds relative to the baseline snapshot: baseline at 0 still said count 1 (last played 3 h before); the play ended
        // at -9 (163.5 s long); the diff ran 321 s later and saw count 2 with last played -9.
        let plan = CatchUpPlanner.plan(previous: snap(0, item(duration: 163.5, count: 1, lastPlayed: at(-10_000))),
                                       current: snap(321, item(duration: 163.5, count: 2, lastPlayed: at(-9))), live: [])
        XCTAssertEqual(plan.candidates.count, 1)
        XCTAssertEqual(plan.candidates.first?.listenedAt, Date(timeIntervalSince1970: (t0.timeIntervalSince1970 - 172.5).rounded()))   // whole seconds, as submitted
    }

    func testALivePlayThatWasCountedLateIsStillSubtracted() {
        // Played live 940-975, the baseline at 1000 had not seen the count yet, the diff at 1300 does.
        let plan = CatchUpPlanner.plan(previous: snap(1000, item(count: 4, lastPlayed: at(-5000))),
                                       current: snap(1300, item(count: 5, lastPlayed: at(975))), live: [live(start: 940)])
        XCTAssertTrue(plan.candidates.isEmpty)
    }

    func testAPlayAlreadyCountedInTheBaselineIsNotSubtractedTwice() {
        // Live play 940-975 was counted before the baseline (its last-played is in it). A different, unobserved play ended at 1200.
        let plan = CatchUpPlanner.plan(previous: snap(1000, item(count: 5, lastPlayed: at(975))),
                                       current: snap(1300, item(count: 6, lastPlayed: at(1200))), live: [live(start: 940)])
        XCTAssertEqual(plan.candidates.count, 1)
    }

    func testHugeJumpsAreCappedKeepingTheMostRecentPlays() {
        var cfg = CatchUpConfig(); cfg.maxPerItem = 3
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 4, lastPlayed: at(-1000))),
                                       current: snap(1000, item(count: 1004, lastPlayed: at(900))), live: [], config: cfg)
        XCTAssertEqual(plan.candidates.map(\.listenedAt), [at(795), at(830), at(865)])
        XCTAssertEqual(plan.skipped.map(\.reason), [.capped])
    }
}

final class PlayCountItemMappingTests: XCTestCase {
    func testAStoreIDBecomesTheCatalogIDAndZeroOrEmptyDoesNot() {
        XCTAssertEqual(PlayCountItem(storeID: "1625679281", persistentID: "77", title: "Song H", artist: nil, album: nil, durationSeconds: 35, playCount: 1, lastPlayed: nil).catalogID, "1625679281")
        for none in ["0", ""] {
            let i = PlayCountItem(storeID: none, persistentID: "77", title: "Mine", artist: nil, album: nil, durationSeconds: 35, playCount: 1, lastPlayed: nil)
            XCTAssertNil(i.catalogID, "'\(none)' is not a catalog ID")
            XCTAssertEqual(i.libraryID, "77")
            XCTAssertEqual(i.key, "local:77")
        }
    }

    func testAZeroDurationIsUnknownNotZero() {
        XCTAssertNil(PlayCountItem(storeID: "1", persistentID: "1", title: "t", artist: nil, album: nil, durationSeconds: 0, playCount: 0, lastPlayed: nil).durationSeconds)
    }

    func testTheSnapshotRoundTripsThroughJSONForTheBaselineStore() throws {
        let s = snap(5, item(count: 3, lastPlayed: at(2)), item(id: "2", lib: nil, title: "B", duration: nil, count: 0, lastPlayed: nil))
        XCTAssertEqual(try JSONDecoder().decode(PlayCountSnapshot.self, from: JSONEncoder().encode(s)), s)
    }

    func testAnItemWithNoPlaysYetIsStillInTheBaselineSoItsFirstPlayIsSeen() {
        // A song at count 0 must be in the baseline, or its first play looks like "new to the library" and is ignored.
        let plan = CatchUpPlanner.plan(previous: snap(0, item(count: 0, lastPlayed: nil)),
                                       current: snap(1000, item(count: 1, lastPlayed: at(900))), live: [])
        XCTAssertEqual(plan.candidates.count, 1)
    }
}

// MARK: pipeline integration

private final class StubResolver: TrackResolving {
    func resolve(_ track: TrackInfo, listenedAt: Date, now: Date) async -> Resolution { .resolved(catalogID: track.catalogID ?? "?", isrc: "ISRC") }
}
private final class CaptureSubmitter: Submitter, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    var infos: [[String: Any]] { lock.lock(); defer { lock.unlock() }
        return bodies.map { (($0["payload"] as! [[String: Any]])[0]["track_metadata"] as! [String: Any])["additional_info"] as! [String: Any] } }
    var listenedAts: [Int] { lock.lock(); defer { lock.unlock() }; return bodies.map { (($0["payload"] as! [[String: Any]])[0]["listened_at"]) as! Int } }
    func submit(kind: String, body: Data) async throws {
        lock.lock(); bodies.append(try JSONSerialization.jsonObject(with: body) as! [String: Any]); lock.unlock()
    }
}
private final class StubProvider: PlayCountProviding, @unchecked Sendable {
    var current: PlayCountSnapshot
    var failing = false
    init(_ s: PlayCountSnapshot) { current = s }
    func snapshot() async throws -> PlayCountSnapshot {
        if failing { throw PipelineError.sqlite("provider down") }
        return current
    }
}
private final class Clock: @unchecked Sendable { var t = at(1000) }

final class CatchUpPipelineTests: XCTestCase {
    private func make(enabled: Bool = true) throws -> (ScrobblePipeline, CaptureSubmitter, StubProvider, Clock, PipelineStore) {
        let store = try PipelineStore(path: ":memory:"), sub = CaptureSubmitter(), clock = Clock()
        let p = ScrobblePipeline(config: PipelineConfig(), resolver: StubResolver(), submitter: sub, store: store, now: { clock.t })
        return (p, sub, StubProvider(snap(0, item(count: 4, lastPlayed: at(-1000)))), clock, store)
    }

    func testFirstRunIsABaselineAndNeverBackfills() async throws {
        let (p, _, provider, _, _) = try make()
        let report = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        XCTAssertEqual(report.queued, 0)
        XCTAssertTrue(report.baselineOnly)
        let rows = try await p.recentListens()
        XCTAssertTrue(rows.isEmpty)
    }

    func testDisabledDoesNothingAtAll() async throws {
        let (p, _, provider, _, _) = try make()
        let r1 = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: false))
        XCTAssertEqual(r1.queued, 0)
        // Because it never took a baseline, enabling later starts fresh instead of back-filling the disabled period.
        provider.current = snap(1000, item(count: 9, lastPlayed: at(900)))
        let r2 = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        XCTAssertTrue(r2.baselineOnly)
    }

    func testReconstructedListensAreQueuedFlaggedAndSubmittedAsEstimates() async throws {
        let (p, sub, provider, clock, _) = try make()
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        provider.current = snap(1000, item(count: 6, lastPlayed: at(900)))
        clock.t = at(1000)
        let report = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        XCTAssertEqual(report.queued, 2)
        let rows = try await p.recentListens()
        XCTAssertEqual(Set(rows.map(\.provenance)), [.reconstructed])
        XCTAssertEqual(Set(rows.map(\.timing)), [.estimated])
        await p.processDue()
        XCTAssertEqual(sub.listenedAts.sorted(), [Int(at(830).timeIntervalSince1970), Int(at(865).timeIntervalSince1970)])
        XCTAssertEqual(Set(sub.infos.map { $0["melodiniq_provenance"] as? String }), ["reconstructed"])
        XCTAssertEqual(Set(sub.infos.map { $0["melodiniq_timing_method"] as? String }), ["play-count-diff"])
    }

    func testRunningTheSameCatchUpTwiceQueuesEachListenOnce() async throws {
        let (p, _, provider, clock, store) = try make()
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        provider.current = snap(1000, item(count: 6, lastPlayed: at(900)))
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        // Simulate a crash before the new baseline was saved: the old baseline comes back, the same diff is planned again.
        try store.db.run("DELETE FROM catchup_snapshot")
        provider.current = snap(0, item(count: 4, lastPlayed: at(-1000)))
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        provider.current = snap(1000, item(count: 6, lastPlayed: at(900)))
        clock.t = at(1000)
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        let rows = try await p.recentListens()
        XCTAssertEqual(rows.count, 2)
    }

    func testLivePlaysRecordedByThisDeviceAreSubtracted() async throws {
        let (p, _, provider, clock, _) = try make()
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        try await p.enqueue(track: TrackInfo(title: "Song H", artist: "Artist C", durationSeconds: 35, catalogID: "1625679281"), listenedAt: at(300), played: 35)
        provider.current = snap(1000, item(count: 6, lastPlayed: at(900)))
        clock.t = at(1000)
        let report = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        XCTAssertEqual(report.queued, 1)
    }

    func testAProviderFailureLeavesTheBaselineAlone() async throws {
        let (p, _, provider, clock, _) = try make()
        _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        provider.failing = true
        do { _ = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true)); XCTFail("should throw") } catch {}
        provider.failing = false
        provider.current = snap(1000, item(count: 6, lastPlayed: at(900)))
        clock.t = at(1000)
        let report = try await p.catchUp(provider: provider, config: CatchUpConfig(enabled: true))
        XCTAssertEqual(report.queued, 2)   // the earlier baseline survived the failed run
    }
}
