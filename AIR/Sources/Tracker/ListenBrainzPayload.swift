import Foundation

/// How a listen came to exist. The tracker only ever produces `live`; `reconstructed` is reserved for listens rebuilt after the fact
/// (the shelved iPhone catch-up, see the `ios-shelved` branch) and must never be presented as exact.
public enum ListenProvenance: String, Sendable, Equatable { case live, reconstructed }

/// Whether `listened_at` is what happened or a deterministic estimate. An `estimated` time must never be shown or submitted as exact.
public enum ListenTiming: String, Sendable, Equatable { case exact, estimated }

/// Who a listen is and how far to trust its time. Travels to the server as `linkedgate_air_*` keys in `additional_info` on every listen,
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
    /// Apple's link to the song, in album form, which carries both the album and the song ID.
    public var songURL: String?

    public init(albumID: String? = nil, upc: String? = nil, artistIDs: [String] = [], songURL: String? = nil) {
        self.albumID = albumID; self.upc = upc; self.artistIDs = artistIDs; self.songURL = songURL
    }
}

/// Builds ListenBrainz submit-listens JSON bodies (dry-run only; nothing is sent).
public enum ListenBrainzPayload {
    public static let clientName = "Linked Gate AIR"
    /// Keep in step with `MARKETING_VERSION` in App/project.yml; used by builds that have no version of their own (CLI, tests).
    public static let fallbackVersion = "0.1.0"
    public static let clientVersion = version(bundleID: Bundle.main.bundleIdentifier, info: Bundle.main.infoDictionary)

    /// The running app's version. Apple's own host processes (the test runner) report Apple's version, so they get the fallback.
    static func version(bundleID: String?, info: [String: Any]?) -> String {
        guard let bundleID, !bundleID.hasPrefix("com.apple."),
              let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty else { return fallbackVersion }
        return v
    }

    /// A key with no value is left out; servers are not sent empty strings.
    private static func filled(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }

    static func trackMetadata(_ t: TrackInfo, isrc: String?, release: ReleaseIDs? = nil, identity: ListenIdentity? = nil) -> [String: Any] {
        var info: [String: Any] = [
            "music_service": "music.apple.com",
            "submission_client": clientName,
            "submission_client_version": clientVersion,
        ]
        if let isrc = filled(isrc) { info["isrc"] = isrc }
        if let upc = filled(release?.upc) { info["upc"] = upc }
        if let album = filled(release?.albumID) { info["apple_music_album_id"] = album }
        let artists = (release?.artistIDs ?? []).filter { !$0.isEmpty }
        if !artists.isEmpty { info["apple_music_artist_ids"] = artists }
        if let identity {
            info["linkedgate_air_listen_id"] = identity.uuid.uuidString
            info["linkedgate_air_origin_device"] = identity.originDevice
            info["linkedgate_air_provenance"] = identity.provenance.rawValue
            info["linkedgate_air_timing"] = identity.timing.rawValue
            if let m = identity.timingMethod { info["linkedgate_air_timing_method"] = m }
        }
        if let d = t.durationSeconds { info["duration_ms"] = Int((d * 1000).rounded()) }
        if let id = t.catalogID {
            info["apple_music_id"] = id
            // The catalog's own URL names the album and the song; the short form is for a song the catalog gave no link for.
            info["origin_url"] = filled(release?.songURL) ?? "https://music.apple.com/song/\(id)"
        }
        var md: [String: Any] = ["track_name": t.title, "additional_info": info]
        if let a = filled(t.artist) { md["artist_name"] = a }
        if let r = filled(t.album) { md["release_name"] = r }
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
