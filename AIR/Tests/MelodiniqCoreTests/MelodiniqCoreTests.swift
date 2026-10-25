import XCTest
import Tracker
import ISRCResolver
import MusicUser
import Pipeline
@testable import MelodiniqCore
@testable import AdapterSource

// MARK: shared fakes

private struct FakeISRC: ISRCLookup { var table: [String: String]; func resolveISRC(_ id: String) async throws -> String? { table[id] } }
private struct NoLibrary: LibraryProviding {
    func index() async throws -> LibraryIndex { LibraryIndex(songs: []) }
    func refresh() async throws -> LibraryIndex? { nil }
}

private final class RecordingSubmitter: Submitter, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(kind: String, json: [String: Any])] = []
    var failures: [SubmitError] = []
    var failKind: String?          // when set, injected failures apply only to this kind
    var sent: [(kind: String, json: [String: Any])] { lock.lock(); defer { lock.unlock() }; return _sent }
    func submit(kind: String, body: Data) async throws {
        lock.lock(); defer { lock.unlock() }
        if !failures.isEmpty, failKind == nil || failKind == kind { throw failures.removeFirst() }
        _sent.append((kind, try JSONSerialization.jsonObject(with: body) as! [String: Any]))
    }
    func fail(with e: SubmitError, times n: Int = 1, only kind: String? = nil) { lock.lock(); failures = Array(repeating: e, count: n); failKind = kind; lock.unlock() }
    var singles: Int { sent.filter { $0.kind == "single" }.count }
}

/// A source the test drives by hand.
private final class FakeSource: PlaybackSource, @unchecked Sendable {
    let displayName = "fake"
    private var events: AsyncStream<PlaybackEvent>.Continuation?
    private var status: AsyncStream<SourceStatus>.Continuation?
    func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>) {
        let (e, ec) = AsyncStream.makeStream(of: PlaybackEvent.self)
        let (s, sc) = AsyncStream.makeStream(of: SourceStatus.self)
        events = ec; status = sc; sc.yield(.running)
        return (e, s)
    }
    func stop() async { events?.finish(); status?.finish() }
    func send(_ e: PlaybackEvent) { events?.yield(e) }
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
private func song(duration: Double = 60) -> TrackInfo { TrackInfo(title: "Song", artist: "Artist", album: "Album", durationSeconds: duration, catalogID: "900") }

private func eventually(timeout: TimeInterval = 3, _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline { if await condition() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
    return await condition()
}

private func makeEngine(source: PlaybackSource, submitter: Submitter, submitUnmatched: Bool = true) throws -> MelodiniqEngine {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("melodiniq-test-\(UUID().uuidString)")
    return MelodiniqEngine(configuration: EngineConfiguration(supportDirectory: dir, submitUnmatched: submitUnmatched,
                                                              isrc: FakeISRC(table: ["900": "ISRC900"]), library: NoLibrary(), history: nil,
                                                              submitter: submitter, processInterval: 0.1), source: source)
}

/// Collects engine events in the background.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var _all: [EngineEvent] = []
    var all: [EngineEvent] { lock.lock(); defer { lock.unlock() }; return _all }
    init(_ engine: MelodiniqEngine) { Task { for await e in engine.events { self.lock.lock(); self._all.append(e); self.lock.unlock() } } }
}

// MARK: engine

private final class StubCounts: PlayCountProviding, @unchecked Sendable {
    var current: PlayCountSnapshot
    var failing = false
    init(_ s: PlayCountSnapshot) { current = s }
    func snapshot() async throws -> PlayCountSnapshot {
        if failing { throw SourceError.selfTestFailed(1) }
        return current
    }
}
private func counts(_ takenAt: Double, count: Int, lastPlayed: Double) -> PlayCountSnapshot {
    PlayCountSnapshot(takenAt: at(takenAt), items: [PlayCountItem(catalogID: "900", libraryID: "L1", title: "Song", artist: "Artist", album: "Album",
                                                                   durationSeconds: 60, playCount: count, lastPlayed: at(lastPlayed))])
}
private func makeCatchUpEngine(_ provider: PlayCountProviding?, enabled: Bool, submitter: Submitter) -> MelodiniqEngine {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("melodiniq-test-\(UUID().uuidString)")
    var cfg = EngineConfiguration(supportDirectory: dir, isrc: FakeISRC(table: ["900": "ISRC900"]), library: NoLibrary(), history: nil,
                                  submitter: submitter, processInterval: 0.1)
    cfg.playCounts = provider
    cfg.catchUp = CatchUpConfig(enabled: enabled)
    return MelodiniqEngine(configuration: cfg, source: FakeSource())
}

final class EngineCatchUpTests: XCTestCase {
    func testCatchUpQueuesTheUnobservedPlaysAndSubmitsThemFlagged() async throws {
        let sub = RecordingSubmitter(), provider = StubCounts(counts(0, count: 4, lastPlayed: -5000))
        let engine = makeCatchUpEngine(provider, enabled: true, submitter: sub)
        try await engine.start()
        let first = await engine.catchUp()
        XCTAssertEqual(first?.baselineOnly, true)

        provider.current = counts(1000, count: 6, lastPlayed: 900)          // two 60 s plays the engine never saw
        let second = await engine.catchUp()
        XCTAssertEqual(second?.queued, 2)
        let sent = await eventually { sub.singles == 2 }
        XCTAssertTrue(sent)
        let infos = sub.sent.filter { $0.kind == "single" }.map { (((($0.json["payload"] as! [[String: Any]])[0])["track_metadata"] as! [String: Any])["additional_info"] as! [String: Any]) }
        XCTAssertEqual(Set(infos.map { $0["melodiniq_provenance"] as? String }), ["reconstructed"])
        XCTAssertEqual(Set(infos.map { $0["melodiniq_timing"] as? String }), ["estimated"])
        let recent = await engine.recentListens()
        XCTAssertEqual(recent.map(\.provenance), [.reconstructed, .reconstructed])
        await engine.stop()
    }

    func testCatchUpIsOffUnlessEnabledAndNeedsAProvider() async throws {
        let sub = RecordingSubmitter()
        let off = makeCatchUpEngine(StubCounts(counts(0, count: 1, lastPlayed: 0)), enabled: false, submitter: sub)
        try await off.start()
        let a = await off.catchUp(); XCTAssertNil(a)
        await off.stop()
        let none = makeCatchUpEngine(nil, enabled: true, submitter: sub)
        try await none.start()
        let b = await none.catchUp(); XCTAssertNil(b)
        await none.stop()
    }

    func testAProviderFailureIsAWarningAndLeavesTheEngineRunning() async throws {
        let sub = RecordingSubmitter(), provider = StubCounts(counts(0, count: 4, lastPlayed: -5000))
        let engine = makeCatchUpEngine(provider, enabled: true, submitter: sub)
        let log = EventLog(engine)
        try await engine.start()
        provider.failing = true
        let r = await engine.catchUp()
        XCTAssertNil(r)
        let warned = await eventually { log.all.contains { if case .warning = $0 { return true } else { return false } } }
        XCTAssertTrue(warned)
        await engine.stop()
    }
}

final class EngineTests: XCTestCase {
    func testPlaybackBecomesPlayingNowThenAQueuedAndSubmittedListenWithISRC() async throws {
        let source = FakeSource(), sub = RecordingSubmitter()
        let engine = try makeEngine(source: source, submitter: sub)
        let log = EventLog(engine)
        try await engine.start()

        source.send(.trackChanged(song(), at: at(0), position: 0, rate: 1, cause: .newItem))
        for s in stride(from: 1.0, through: 29, by: 1) { source.send(.position(at: at(s), position: s, rate: 1)) }
        let sentNow = await eventually { sub.sent.contains { $0.kind == "playing_now" } }
        XCTAssertTrue(sentNow)
        XCTAssertEqual(sub.singles, 0)                                    // 29s < threshold 30s

        source.send(.position(at: at(31), position: 31, rate: 1))         // crosses 30s
        let submitted = await eventually { sub.singles == 1 }
        XCTAssertTrue(submitted)

        let events = log.all
        XCTAssertTrue(events.contains { if case .playingNowSent = $0 { return true } else { return false } })
        XCTAssertTrue(events.contains { if case .listenQueued = $0 { return true } else { return false } })
        XCTAssertTrue(events.contains { if case let .listenReport(r) = $0 { return r.outcome == "submitted (ISRC ISRC900)" } else { return false } })
        // progress is published for the UI, with the threshold
        let progress = events.compactMap { e -> NowPlaying? in if case let .nowPlaying(n) = e { return n } else { return nil } }
        XCTAssertEqual(progress.first?.thresholdSeconds, 30)
        XCTAssertEqual(progress.last?.playedSeconds ?? 0, 30.0, accuracy: 1.5)
        XCTAssertTrue(progress.last?.isPlaying ?? false)

        let c = await engine.counts(); XCTAssertEqual(c.done, 1); XCTAssertEqual(c.pending, 0)
        let recent = await engine.recentListens()
        XCTAssertEqual(recent.count, 1); XCTAssertEqual(recent[0].state, "done"); XCTAssertEqual(recent[0].track.title, "Song")
        XCTAssertEqual(recent[0].listenedAt, at(0))
        await engine.stop()
    }

    func testFailedListenCanBeRetriedFromTheUI() async throws {
        let source = FakeSource(), sub = RecordingSubmitter()
        let engine = try makeEngine(source: source, submitter: sub)
        try await engine.start()
        sub.fail(with: .rejected(400, "bad payload"), times: 1, only: "single")

        source.send(.trackChanged(song(duration: 10), at: at(0), position: 0, rate: 1, cause: .newItem))
        for s in stride(from: 1.0, through: 6, by: 1) { source.send(.position(at: at(s), position: s, rate: 1)) }
        let failed = await eventually { await engine.counts().failed == 1 }
        XCTAssertTrue(failed)
        XCTAssertEqual(sub.singles, 0)

        let record = await engine.recentListens().first!
        XCTAssertEqual(record.state, "failed")
        XCTAssertTrue(record.outcome?.contains("bad payload") ?? false)
        await engine.retry(id: record.id)                       // the user presses "Retry"
        let done = await eventually { await engine.counts().done == 1 }
        XCTAssertTrue(done)
        XCTAssertEqual(sub.singles, 1)
        let counts = await engine.counts(); XCTAssertEqual(counts.failed, 0)
        await engine.stop()
    }

    func testStopFinishesTheEventStream() async throws {
        let source = FakeSource()
        let engine = try makeEngine(source: source, submitter: RecordingSubmitter())
        try await engine.start()
        await engine.stop()
        var ended = false
        for await _ in engine.events {}      // would hang if the stream were not finished
        ended = true
        XCTAssertTrue(ended)
    }

    func testSourceStatusIsForwarded() async throws {
        let engine = try makeEngine(source: FakeSource(), submitter: RecordingSubmitter())
        let log = EventLog(engine)
        try await engine.start()
        let saw = await eventually { log.all.contains(.sourceStatus(.running)) }
        XCTAssertTrue(saw)
        await engine.stop()
    }
}

// MARK: observable model

@MainActor
final class EngineModelTests: XCTestCase {
    func testModelFollowsTheEngine() async throws {
        let source = FakeSource(), sub = RecordingSubmitter()
        let engine = try makeEngine(source: source, submitter: sub)
        let model = EngineModel(engine: engine)
        let run = Task { try await model.run() }
        let started = await eventually { model.sourceStatus == .running }     // events sent before the source starts are dropped
        XCTAssertTrue(started)

        source.send(.trackChanged(song(duration: 10), at: at(0), position: 0, rate: 1, cause: .newItem))
        let playing = await eventually { model.nowPlaying?.track.title == "Song" && model.nowPlaying?.isPlaying == true }
        XCTAssertTrue(playing)
        XCTAssertEqual(model.nowPlaying?.thresholdSeconds, 5)

        for s in stride(from: 1.0, through: 6, by: 1) { source.send(.position(at: at(s), position: s, rate: 1)) }
        let recorded = await eventually { model.recent.first?.state == "done" && model.counts.done == 1 }
        XCTAssertTrue(recorded)
        XCTAssertEqual(model.sourceStatus, .running)

        source.send(.rateChanged(at: at(7), position: 7, rate: 0))
        let paused = await eventually { model.nowPlaying?.isPlaying == false }
        XCTAssertTrue(paused)

        await model.stop()
        _ = try await run.value
    }
}

// MARK: AdapterSource with a real child process

final class AdapterSourceTests: XCTestCase {
    private func adapterLine(_ extra: [String: Any], diff: Bool) -> String {
        var payload: [String: Any] = extra
        if !diff {
            let f = ISO8601DateFormatter()
            payload.merge(["bundleIdentifier": "com.apple.Music", "title": "T", "artist": "A", "album": "B", "duration": 100.0,
                           "uniqueIdentifier": 555, "contentItemIdentifier": "1::2", "timestamp": f.string(from: Date())]) { a, _ in a }
        }
        let obj: [String: Any] = ["type": "data", "diff": diff, "payload": payload]
        return String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self)
    }

    private func script(lines: [String], then tail: String = "sleep 30") throws -> AdapterSource.Command {
        let file = NSTemporaryDirectory() + "adapter-lines-\(UUID().uuidString).txt"
        try (lines.joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        return AdapterSource.Command(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "cat '\(file)'; \(tail)"])
    }

    private func collect(_ stream: AsyncStream<PlaybackEvent>, until count: Int, timeout: TimeInterval = 5) async -> [PlaybackEvent] {
        await withTaskGroup(of: [PlaybackEvent].self) { group in
            group.addTask { var out: [PlaybackEvent] = []; for await e in stream { out.append(e); if out.count >= count { break } }; return out }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); return [] }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }

    func testNormalizesAdapterOutputIntoEventsAndKeepsOrder() async throws {
        let lines = [adapterLine(["playbackRate": 1.0, "elapsedTime": 0.0], diff: false)]
            + (1...100).map { adapterLine(["elapsedTime": Double($0) * 0.01], diff: true) }
        let src = AdapterSource(command: try script(lines: lines), tickInterval: 60)
        let (events, _) = try await src.start()
        let got = await collect(events, until: 101)
        await src.stop()
        XCTAssertEqual(got.count, 101)
        guard case let .trackChanged(track, _, _, rate, _) = got[0] else { return XCTFail("\(got[0])") }
        XCTAssertEqual(track.catalogID, "555"); XCTAssertEqual(rate, 1)
        let positions = got.dropFirst().compactMap { e -> Double? in if case let .position(_, p, _) = e { return p } else { return nil } }
        XCTAssertEqual(positions.count, 100)
        XCTAssertEqual(positions, positions.sorted(), "lines were delivered out of order")
    }

    func testHeartbeatTicksWhilePlaying() async throws {
        let src = AdapterSource(command: try script(lines: [adapterLine(["playbackRate": 1.0, "elapsedTime": 0.0], diff: false)]), tickInterval: 0.05)
        let (events, _) = try await src.start()
        let got = await collect(events, until: 4)
        await src.stop()
        XCTAssertEqual(got.count, 4)
        XCTAssertTrue(got.dropFirst().allSatisfy { if case .position = $0 { return true } else { return false } })
    }

    func testRecordsTheRawStreamInReplayableFormat() async throws {
        let rec = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rec-\(UUID().uuidString)/live.jsonl")
        defer { try? FileManager.default.removeItem(at: rec.deletingLastPathComponent()) }
        let src = AdapterSource(command: try script(lines: [adapterLine(["playbackRate": 1.0, "elapsedTime": 0.0], diff: false)]), recordTo: rec, tickInterval: 60)
        let (events, _) = try await src.start()
        _ = await collect(events, until: 1)
        await src.stop()
        let text = try String(contentsOf: rec, encoding: .utf8)
        let row = try JSONSerialization.jsonObject(with: Data(text.split(separator: "\n")[0].utf8)) as! [String: Any]
        XCTAssertEqual(row["src"] as? String, "adapter"); XCTAssertNotNil(row["epoch"]); XCTAssertEqual((row["raw"] as? [String: Any])?["type"] as? String, "data")
        // ...and LogReplay can consume it
        let replay = try LogReplay.run(jsonl: text)
        XCTAssertEqual(replay.playingNows.count, 1)
    }

    func testRestartsAfterTheProcessExits() async throws {
        let marker = NSTemporaryDirectory() + "launches-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: marker) }
        let cmd = AdapterSource.Command(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo x >> '\(marker)'"])
        let src = AdapterSource(command: cmd, restartDelay: 0.05, tickInterval: 60)
        let (_, status) = try await src.start()
        let restarted = await eventually {
            ((try? String(contentsOfFile: marker, encoding: .utf8))?.split(separator: "\n").count ?? 0) >= 3
        }
        XCTAssertTrue(restarted, "expected at least 3 launches")
        await src.stop()
        var sawRestarting = false
        for await s in status { if case .restarting = s { sawRestarting = true } }
        XCTAssertTrue(sawRestarting)
    }

    func testFailedSelfTestRefusesToStart() async throws {
        var cmd = try script(lines: [])
        cmd.selfTest = (URL(fileURLWithPath: "/usr/bin/false"), [])
        let src = AdapterSource(command: cmd)
        do { _ = try await src.start(); XCTFail("should have thrown") }
        catch { XCTAssertEqual(error as? SourceError, .selfTestFailed(1)) }
    }

    func testMissingExecutableIsReportedNotCrashed() async throws {
        let src = AdapterSource(command: .init(executable: URL(fileURLWithPath: "/nonexistent/perl"), arguments: []))
        do { _ = try await src.start(); XCTFail() } catch { XCTAssertEqual(error as? SourceError, .adapterNotFound("/nonexistent/perl")) }
    }

    func testArtworkIsRequestedFromTheHelperOnlyWhenTheUIWantsIt() {
        let dir = URL(fileURLWithPath: "/tmp/adapter-dir")
        XCTAssertTrue(AdapterSource(adapterDirectory: dir).launchArguments.contains("--no-artwork"))                    // CLI default: no cover art
        XCTAssertFalse(AdapterSource(adapterDirectory: dir, includeArtwork: true).launchArguments.contains("--no-artwork"))   // the app
        XCTAssertTrue(AdapterSource(adapterDirectory: dir, includeArtwork: true).launchArguments.contains("stream"))
    }

    func testStopEndsBothStreams() async throws {
        let src = AdapterSource(command: try script(lines: []), tickInterval: 60)
        let (events, status) = try await src.start()
        await src.stop()
        for await _ in events {}
        for await _ in status {}   // hangs if either is left open
    }
}
