import Foundation

/// How a listen came to exist (docs/CROSS_DEVICE.md §1). The tracker only ever produces `live`; `reconstructed` is for catch-up.
public enum ListenProvenance: String, Sendable, Equatable { case live, reconstructed }

/// Whether `listened_at` is what happened or a deterministic estimate. An `estimated` time must never be shown or submitted as exact.
public enum ListenTiming: String, Sendable, Equatable { case exact, estimated }

/// Who a listen is and how far to trust its time. Travels to the server as `melodiniq_*` keys in `additional_info` on every listen,
/// because ListenBrainz has no edit endpoint: the marking can only be made at first submission.
public struct ListenIdentity: Sendable, Equatable {
    public var uuid: UUID
    public var originDevice: String
    public var provenance: ListenProvenance
    public var timing: ListenTiming
    /// How an estimate was derived (only for `estimated`), e.g. "play-count-diff".
    public var timingMethod: String?

    public init(uuid: UUID, originDevice: String, provenance: ListenProvenance = .live, timing: ListenTiming = .exact, timingMethod: String? = nil) {
        self.uuid = uuid; self.originDevice = originDevice; self.provenance = provenance; self.timing = timing; self.timingMethod = timingMethod
    }
}

/// Apple Music identifiers beyond the song ID. `upc` is the barcode of the album.
public struct ReleaseIDs: Sendable, Equatable {
    public var albumID: String?
    public var upc: String?
    public var artistIDs: [String]

    public init(albumID: String? = nil, upc: String? = nil, artistIDs: [String] = []) {
        self.albumID = albumID; self.upc = upc; self.artistIDs = artistIDs
    }
}

/// Builds ListenBrainz submit-listens JSON bodies (dry-run only; nothing is sent).
public enum ListenBrainzPayload {
    public static let clientName = "melodiniq"
    public static let clientVersion = "0.0.1-spike"

    static func trackMetadata(_ t: TrackInfo, isrc: String?, release: ReleaseIDs? = nil, identity: ListenIdentity? = nil) -> [String: Any] {
        var info: [String: Any] = [
            "music_service": "music.apple.com",
            "submission_client": clientName,
            "submission_client_version": clientVersion,
        ]
        if let isrc { info["isrc"] = isrc }
        if let upc = release?.upc { info["upc"] = upc }
        if let album = release?.albumID { info["apple_music_album_id"] = album }
        if let artists = release?.artistIDs, !artists.isEmpty { info["apple_music_artist_ids"] = artists }
        if let identity {
            info["melodiniq_listen_id"] = identity.uuid.uuidString
            info["melodiniq_origin_device"] = identity.originDevice
            info["melodiniq_provenance"] = identity.provenance.rawValue
            info["melodiniq_timing"] = identity.timing.rawValue
            if let m = identity.timingMethod { info["melodiniq_timing_method"] = m }
        }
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

    public static func playingNow(_ t: TrackInfo, isrc: String?, release: ReleaseIDs? = nil) -> [String: Any] {
        ["listen_type": "playing_now", "payload": [["track_metadata": trackMetadata(t, isrc: isrc, release: release)]]]
    }

    public static func single(_ t: TrackInfo, listenedAt: Date, isrc: String?, release: ReleaseIDs? = nil, identity: ListenIdentity? = nil) -> [String: Any] {
        ["listen_type": "single",
         "payload": [["listened_at": Int(listenedAt.timeIntervalSince1970.rounded()),
                      "track_metadata": trackMetadata(t, isrc: isrc, release: release, identity: identity)]]]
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
