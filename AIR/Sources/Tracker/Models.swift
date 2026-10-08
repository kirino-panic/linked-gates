import Foundation

/// What we know about a track from Music.app via the adapter.
public struct TrackInfo: Equatable, Codable, Sendable {
    public var title: String
    public var artist: String?
    public var album: String?
    public var durationSeconds: Double?
    /// Apple Music catalog song ID. Only present for streamed (non-library) tracks; see FINDINGS.md.
    public var catalogID: String?
    /// Library persistent ID (adapter `uniqueIdentifier` when it is not a catalog ID).
    public var libraryID: String?
    public var contentItemID: String?
    /// Cover art as Music reports it (JPEG/PNG bytes). In memory only: never persisted with queued listens, never submitted.
    public var artworkData: Data?

    public init(title: String, artist: String? = nil, album: String? = nil, durationSeconds: Double? = nil,
                catalogID: String? = nil, libraryID: String? = nil, contentItemID: String? = nil, artworkData: Data? = nil) {
        self.title = title; self.artist = artist; self.album = album; self.durationSeconds = durationSeconds
        self.catalogID = catalogID; self.libraryID = libraryID; self.contentItemID = contentItemID; self.artworkData = artworkData
    }

    // `artworkData` is deliberately not coded: queued listens are stored as JSON and must not carry hundreds of KB of image each.
    private enum CodingKeys: String, CodingKey { case title, artist, album, durationSeconds, catalogID, libraryID, contentItemID }

    public var identity: String {
        if let c = catalogID { return "catalog:\(c)" }
        if let l = libraryID { return "local:\(l)" }
        return "title:\(title)|\(artist ?? "")"
    }

    /// Equality ignoring `contentItemID` (which changes on every loop / queue entry).
    func sameMetadata(as o: TrackInfo) -> Bool {
        title == o.title && artist == o.artist && album == o.album
            && durationSeconds == o.durationSeconds && catalogID == o.catalogID && libraryID == o.libraryID
    }
}

public enum TrackChangeCause: Equatable, Sendable {
    case newItem
    /// Same item started again by repeat-one (adapter loop counter incremented).
    case repeatLoop
}

/// Normalized playback events. `at` is wall-clock time at which `position` was valid.
public enum PlaybackEvent: Equatable, Sendable {
    case trackChanged(TrackInfo, at: Date, position: Double, rate: Double, cause: TrackChangeCause)
    /// Same item, metadata (e.g. duration) refined.
    case trackUpdated(TrackInfo)
    case position(at: Date, position: Double, rate: Double)
    case rateChanged(at: Date, position: Double, rate: Double)
    case seek(at: Date, from: Double, to: Double)
}

public enum TrackerOutput: Equatable, Sendable {
    case playingNow(TrackInfo)
    case listen(TrackInfo, startedAt: Date, playedSeconds: Double)
}
