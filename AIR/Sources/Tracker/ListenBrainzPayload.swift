import Foundation

/// Builds ListenBrainz submit-listens JSON bodies (dry-run only; nothing is sent).
public enum ListenBrainzPayload {
    public static let clientName = "melodiniq"
    public static let clientVersion = "0.0.1-spike"

    static func trackMetadata(_ t: TrackInfo, isrc: String?) -> [String: Any] {
        var info: [String: Any] = [
            "music_service": "music.apple.com",
            "submission_client": clientName,
            "submission_client_version": clientVersion,
        ]
        if let isrc { info["isrc"] = isrc }
        if let d = t.durationSeconds { info["duration_ms"] = Int((d * 1000).rounded()) }
        if let id = t.catalogID {
            info["apple_music_id"] = id
            info["origin_url"] = "https://music.apple.com/song/\(id)"
        }
        var md: [String: Any] = ["track_name": t.title, "additional_info": info]
        if let a = t.artist { md["artist_name"] = a }
        if let r = t.album { md["release_name"] = r }
        return md
    }

    public static func playingNow(_ t: TrackInfo, isrc: String?) -> [String: Any] {
        ["listen_type": "playing_now", "payload": [["track_metadata": trackMetadata(t, isrc: isrc)]]]
    }

    public static func single(_ t: TrackInfo, listenedAt: Date, isrc: String?) -> [String: Any] {
        ["listen_type": "single",
         "payload": [["listened_at": Int(listenedAt.timeIntervalSince1970.rounded()),
                      "track_metadata": trackMetadata(t, isrc: isrc)]]]
    }

    /// Payload for a tracker output (nil ISRC ⇒ the field is omitted).
    public static func payload(for output: TrackerOutput, isrc: String?) -> [String: Any] {
        switch output {
        case let .playingNow(t): return playingNow(t, isrc: isrc)
        case let .listen(t, startedAt, _): return single(t, listenedAt: startedAt, isrc: isrc)
        }
    }

    public static func prettyJSON(_ obj: [String: Any]) -> String {
        let d = try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: d, as: UTF8.self)
    }
}
