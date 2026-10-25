import Foundation
import MelodiniqStrings
import Observation
import Tracker
import Pipeline

/// What a SwiftUI view binds to. Main-actor, `@Observable`; fed by the engine's event stream.
@MainActor @Observable
public final class EngineModel {
    public private(set) var sourceStatus: SourceStatus = .starting
    public private(set) var nowPlaying: NowPlaying?
    public private(set) var counts = QueueCounts()
    public private(set) var recent: [ListenRecord] = []
    public private(set) var lastWarning: String?

    private let engine: MelodiniqEngine?

    public init(engine: MelodiniqEngine) { self.engine = engine }

    /// A model with fixed state and no engine: for SwiftUI previews and screenshots.
    public init(previewStatus: SourceStatus = .running, nowPlaying: NowPlaying? = nil, counts: QueueCounts = QueueCounts(), recent: [ListenRecord] = []) {
        engine = nil
        sourceStatus = previewStatus; self.nowPlaying = nowPlaying; self.counts = counts; self.recent = recent
    }

    /// Start the engine and keep the model in sync until the engine stops.
    public func run() async throws {
        guard let engine else { return }
        do { try await engine.start() }
        catch { sourceStatus = .unavailable(Self.describe(error)); throw error }
        await refresh()
        await engine.catchUp()      // plays missed while the app was not running (no-op unless catch-up is on)
        await refresh()
        for await e in engine.events {
            switch e {
            case let .sourceStatus(s): sourceStatus = s
            case let .nowPlaying(n): nowPlaying = n
            case let .queueCounts(c): counts = c
            case let .warning(w): lastWarning = w
            case .listenQueued, .listenReport: await refresh()
            case .playingNowSent: break
            }
        }
    }

    /// Catch up on plays made while the app was not running or was suspended (no-op unless enabled), then refresh the lists.
    public func catchUp() async { await engine?.catchUp(); await refresh() }

    public func retry(_ id: Int64) async { await engine?.retry(id: id); await refresh() }
    public func stop() async { await engine?.stop() }

    static func describe(_ error: Error) -> String {
        switch error {
        case SourceError.adapterNotFound: Str.sourceHelperMissing.text
        case let SourceError.selfTestFailed(code): Str.sourceSelfTestFailed.with(Int(code))
        default: "\(error)"
        }
    }

    private func refresh() async {
        guard let engine else { return }
        recent = await engine.recentListens(limit: 50)
        counts = await engine.counts()
    }
}
