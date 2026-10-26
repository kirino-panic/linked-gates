import Foundation
import Tracker
import Pipeline
import MelodiniqStrings

/// Playback events in, scrobbles out. Source-agnostic and UI-agnostic: it publishes `EngineEvent`s that a CLI prints
/// and a SwiftUI model binds to.
public actor MelodiniqEngine {
    public nonisolated let events: AsyncStream<EngineEvent>
    private let continuation: AsyncStream<EngineEvent>.Continuation
    private let configuration: EngineConfiguration
    private let source: PlaybackSource

    private var tracker = PlaybackTracker()
    private var pipeline: ScrobblePipeline?
    private var tasks: [Task<Void, Never>] = []

    public init(configuration: EngineConfiguration, source: PlaybackSource) {
        self.configuration = configuration
        self.source = source
        (events, continuation) = AsyncStream.makeStream(of: EngineEvent.self, bufferingPolicy: .bufferingNewest(512))
    }

    public func start() async throws {
        guard pipeline == nil else { return }
        let store = try PipelineStore(path: configuration.supportDirectory.appendingPathComponent("pipeline.sqlite").path)
        let resolver = ListenResolver(isrc: configuration.isrc, library: configuration.library, history: configuration.history, store: store)
        let pipeline = ScrobblePipeline(config: PipelineConfig(submitUnmatched: configuration.submitUnmatched,
                                                                     otherScrobblers: configuration.otherScrobblers), resolver: resolver,
                                        submitter: configuration.submitter, store: store)
        self.pipeline = pipeline

        let (playback, status) = try await source.start()
        tasks = [
            Task { for await s in status { await self.publish(.sourceStatus(s)) } },
            Task { for await e in playback { await self.handle(e) } },
            Task { await self.processLoop() },
        ]
        try? await pipeline.retryPendingNow()
        await runPass()   // flush anything left in the queue from a previous run
    }

    public func stop() async {
        tasks.forEach { $0.cancel() }
        tasks = []
        await source.stop()
        continuation.finish()
    }

    // MARK: UI-facing queries

    public func recentListens(limit: Int = 50) async -> [ListenRecord] { (try? await pipeline?.recentListens(limit: limit)) ?? [] }

    public func counts() async -> QueueCounts {
        guard let c = try? await pipeline?.counts() else { return QueueCounts() }
        return QueueCounts(pending: c.pending, done: c.done, skipped: c.skipped, failed: c.failed)
    }

    /// Reconstruct plays nobody observed (the app was suspended) from library play-count changes, queue them as flagged estimates and send them.
    /// Nil when catch-up is off, has no provider, or failed (a failure is published as a warning, never thrown: it must not disturb live scrobbling).
    @discardableResult
    public func catchUp() async -> CatchUpReport? {
        guard let pipeline, let provider = configuration.playCounts, configuration.catchUp.enabled else { return nil }
        do {
            let report = try await pipeline.catchUp(provider: provider, config: configuration.catchUp)
            if report.queued > 0 { await runPass() }
            publish(.queueCounts(await counts()))
            return report
        } catch {
            publish(.warning(Str.engineCatchUpFailed.with("\(error)")))
            return nil
        }
    }

    /// Re-queue a failed/skipped listen and try it right away.
    public func retry(id: Int64) async {
        guard (try? await pipeline?.requeue(id: id)) == true else { return }
        await runPass()
    }

    // MARK: internals

    private func publish(_ e: EngineEvent) { continuation.yield(e) }

    private func handle(_ event: PlaybackEvent) async {
        for output in tracker.handle(event) {
            switch output {
            case let .playingNow(t):
                publish(.playingNowSent(t))
                if let pipeline { Task { await pipeline.playingNow(t) } }   // real-time, best effort: don't hold up event handling
            case let .listen(t, startedAt, played):
                publish(.listenQueued(t, startedAt: startedAt, playedSeconds: played))
                do { try await pipeline?.enqueue(track: t, listenedAt: startedAt, played: played) }
                catch { publish(.warning("could not queue listen: \(error)")) }
                await runPass()
            }
        }
        if let t = tracker.currentTrack {
            publish(.nowPlaying(NowPlaying(track: t, isPlaying: tracker.isPlaying, playedSeconds: tracker.currentPlayedSeconds,
                                           thresholdSeconds: PlaybackTracker.threshold(duration: t.durationSeconds))))
        }
    }

    private func runPass() async {
        guard let pipeline else { return }
        let reports = await pipeline.processDue()
        for r in reports { publish(.listenReport(r)) }
        if !reports.isEmpty { publish(.queueCounts(await counts())) }
    }

    private func processLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(configuration.processInterval * 1_000_000_000))
            if Task.isCancelled { break }
            await runPass()
        }
    }
}
