import Foundation

/// Replays a spike-logger JSONL file through normalizer + tracker, synthesizing the 1s position ticks
/// a live driver would generate. Used by tests and the dry-run CLI.
public struct ReplayResult {
    public var events: [(at: Date, event: PlaybackEvent)] = []
    public var outputs: [(at: Date, output: TrackerOutput)] = []
    public var tracker: PlaybackTracker

    public var listens: [(track: TrackInfo, startedAt: Date, played: Double)] {
        outputs.compactMap { if case let .listen(t, s, p) = $0.output { return (t, s, p) } else { return nil } }
    }
    public var playingNows: [TrackInfo] {
        outputs.compactMap { if case let .playingNow(t) = $0.output { return t } else { return nil } }
    }
}

public enum LogReplay {
    public static func run(url: URL, tickInterval: Double = 1.0) throws -> ReplayResult {
        try run(jsonl: String(contentsOf: url, encoding: .utf8), tickInterval: tickInterval)
    }

    public static func run(jsonl: String, tickInterval: Double = 1.0) throws -> ReplayResult {
        var messages: [AdapterMessage] = []
        var endAt: Date?
        for line in jsonl.split(separator: "\n") {
            guard let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let epoch = (obj["epoch"] as? NSNumber)?.doubleValue, let src = obj["src"] as? String else { continue }
            let at = Date(timeIntervalSince1970: epoch)
            endAt = at
            if src == "adapter", let raw = obj["raw"] as? [String: Any], raw["type"] as? String == "data",
               let payload = raw["payload"] as? [String: Any] {
                messages.append(AdapterMessage(receivedAt: at, diff: raw["diff"] as? Bool ?? false, payload: payload))
            }
        }

        var engine = ScrobbleEngine()
        var result = ReplayResult(tracker: engine.tracker)
        func record(_ step: ScrobbleEngine.Step, at: Date) {
            result.events += step.events.map { (at, $0) }
            result.outputs += step.outputs.map { (at, $0) }
        }
        var cursor = messages.first?.receivedAt ?? Date(timeIntervalSince1970: 0)
        func ticks(until t: Date) {
            while cursor.addingTimeInterval(tickInterval) < t {
                cursor = cursor.addingTimeInterval(tickInterval)
                record(engine.tick(at: cursor), at: cursor)
            }
        }
        for m in messages {
            ticks(until: m.receivedAt)
            cursor = m.receivedAt
            record(engine.ingest(m), at: m.receivedAt)
        }
        if let endAt { ticks(until: endAt) }
        result.tracker = engine.tracker
        return result
    }
}
