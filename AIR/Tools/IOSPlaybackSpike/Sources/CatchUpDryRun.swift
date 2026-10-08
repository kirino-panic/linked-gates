import Foundation
import Pipeline
import Tracker
import SystemPlayerSource

/// The real catch-up code against the real media library, with nothing able to leave the phone: the resolver always says "later" and the
/// submitter always throws, and `processDue` is never called. Reconstructed candidates only ever sit in a throwaway database in Documents.
private struct NeverResolves: TrackResolving {
    func resolve(_ track: TrackInfo, listenedAt: Date, now: Date) async -> Resolution { .retryLater("dry run") }
}
private struct NeverSends: Submitter {
    func submit(kind: String, body: Data) async throws { throw SubmitError.transient("dry run: nothing is ever sent") }
}

extension Spike {
    private var dryRunPath: String {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("catchup-dryrun.sqlite").path
    }

    func resetCatchUpBaseline() {
        for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dryRunPath + ext) }
        log("catchUp", ["event": "reset"])
        status = "catch-up baseline reset"
    }

    func catchUpDryRun() async {
        do {
            let store = try PipelineStore(path: dryRunPath)
            let pipeline = ScrobblePipeline(config: PipelineConfig(), resolver: NeverResolves(), submitter: NeverSends(), store: store)
            let started = Date()
            let report = try await pipeline.catchUp(provider: MediaLibraryPlayCounts(), config: CatchUpConfig(enabled: true))
            let rows = try await pipeline.recentListens(limit: 50).filter { $0.provenance == .reconstructed }
            let file = (try? FileManager.default.attributesOfItem(atPath: dryRunPath)[.size] as? Int) ?? 0
            log("catchUp", [
                "event": "run", "elapsedMs": Int(Date().timeIntervalSince(started) * 1000), "baselineOnly": report.baselineOnly,
                "queued": report.queued, "skipped": report.skipped.map { "\($0.key):\($0.reason.rawValue)" }, "dbBytes": file,
                "candidates": rows.map { ["title": $0.track.title, "catalogID": $0.track.catalogID ?? NSNull(), "listenedAt": $0.listenedAt.timeIntervalSince1970,
                                          "uuid": $0.uuid.uuidString, "timing": $0.timing.rawValue, "provenance": $0.provenance.rawValue] as [String: Any] },
            ])
            status = report.baselineOnly ? "baseline saved (\(file / 1024) KB)" : "queued \(report.queued) (dry run)"
        } catch {
            log("catchUp", ["event": "error", "error": "\(error)"])
            status = "catch-up error: \(error)"
        }
    }
}
