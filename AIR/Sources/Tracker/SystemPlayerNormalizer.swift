import Foundation

// iOS edition's feed (docs/PORTABILITY.md §3, §7; FINDINGS.md "iOS device spike"): snapshots of the system Music player in, `PlaybackEvent`s out.
// Pure and platform-neutral so it is tested on the Mac against recorded device sessions; the iOS-only code just reads the player into snapshots.

/// What the system player says is playing. `storeID` is `MPMediaItem.playbackStoreID`: verified to be the exact Apple Music catalog song ID
/// whenever it is present ("0" or empty when there is none).
public struct PlayerItemInfo: Codable, Equatable, Sendable {
    public var storeID: String
    public var persistentID: String
    public var title: String
    public var artist: String?
    public var album: String?
    public var duration: Double?
    /// Cover art (JPEG) for the now-playing card. Not part of the item's identity, and not coded: a recorded session would carry an image per line.
    public var artworkData: Data?

    public init(storeID: String, persistentID: String, title: String, artist: String?, album: String?, duration: Double?, artworkData: Data? = nil) {
        self.storeID = storeID; self.persistentID = persistentID; self.title = title; self.artist = artist; self.album = album; self.duration = duration
        self.artworkData = artworkData
    }

    private enum CodingKeys: String, CodingKey { case storeID, persistentID, title, artist, album, duration }

    var identity: String { persistentID + "|" + storeID }

    var track: TrackInfo {
        let hasStore = !storeID.isEmpty && storeID != "0"
        return TrackInfo(title: title, artist: artist, album: album, durationSeconds: (duration ?? 0) > 0 ? duration : nil,
                         catalogID: hasStore ? storeID : nil, libraryID: persistentID.isEmpty || persistentID == "0" ? nil : persistentID,
                         artworkData: artworkData)
    }
}

/// One reading of `MPMusicPlayerController`. `State` values are `MPMusicPlaybackState`'s raw values.
public struct PlayerSnapshot: Codable, Equatable, Sendable {
    public enum State: Int, Codable, Sendable { case stopped = 0, playing, paused, interrupted, seekingForward, seekingBackward }
    public var at: Date
    public var state: State
    public var position: Double
    public var rate: Double
    public var item: PlayerItemInfo?

    public init(at: Date, state: State, position: Double, rate: Double, item: PlayerItemInfo?) {
        self.at = at; self.state = state; self.position = position; self.rate = rate; self.item = item
    }
}

/// Quirks of the system player this has to absorb (all seen on a real device, none documented by Apple):
/// - **Stale position at an item change.** The notification for a new item still carries the old item's position (even one longer than the new
///   song). It is ignored until the position changes.
/// - **`rate` and `state` disagree at transitions** (rate 1 while stopped, rate 0 while "playing" during buffering). Audio counts only when the
///   state is playing/seeking *and* rate > 0.
/// - **Nothing is delivered while the app is suspended.** On return, missed notifications arrive in a burst stamped with the return time.
///   The tracker never credits gaps, so this layer avoids inventing a loop or a start from them, and credits the silence only when the position
///   proves the song kept playing (it advanced exactly as far as the clock).
public struct SystemPlayerNormalizer {
    public var seekTolerance = 2.0
    public var repeatTail = 5.0
    public var repeatHead = 3.0
    /// Beyond this since the last reading, extrapolating a position is meaningless (the app was suspended or the feed stalled).
    public var maxGap = 10.0
    /// After a silence, playback counts as having continued if the position advanced by the clock's amount within this much.
    public var continuityTolerance = 2.5
    private var fillStep = 5.0

    private var current: PlayerItemInfo?
    private var anchor = (at: Date.distantPast, pos: 0.0, rate: 0.0)
    private var lastRawPosition: Double?
    /// Position value to ignore after an item change, because it belongs to the previous item.
    private var stalePosition: Double?

    public init() {}

    private static func effectiveRate(_ s: PlayerSnapshot) -> Double {
        switch s.state {
        case .playing, .seekingForward, .seekingBackward: return s.rate > 0 ? s.rate : 0
        default: return 0
        }
    }

    private func extrapolated(at t: Date) -> Double { anchor.pos + (anchor.rate > 0 ? max(0, t.timeIntervalSince(anchor.at)) * anchor.rate : 0) }

    public mutating func ingest(_ s: PlayerSnapshot) -> [PlaybackEvent] {
        defer { lastRawPosition = s.position }
        let rate = Self.effectiveRate(s)
        let t = s.at

        guard let item = s.item else {
            guard current != nil, anchor.rate > 0 else { return [] }
            let p = extrapolated(at: t)
            anchor = (t, p, 0)
            return [.rateChanged(at: t, position: p, rate: 0)]
        }

        guard let cur = current else {
            current = item
            stalePosition = nil
            let pos = sane(s.position, for: item)
            anchor = (t, pos, rate)
            return [.trackChanged(item.track, at: t, position: pos, rate: rate, cause: .newItem)]
        }

        if item.identity != cur.identity {
            current = item
            let stale = s.position == lastRawPosition || !isPlausible(s.position, for: item)
            if stale {
                // Start the item silent at 0; real credit begins when a position different from the stale one shows up.
                stalePosition = s.position
                anchor = (t, 0, 0)
                return [.trackChanged(item.track, at: t, position: 0, rate: 0, cause: .newItem)]
            }
            stalePosition = nil
            anchor = (t, s.position, rate)
            return [.trackChanged(item.track, at: t, position: s.position, rate: rate, cause: .newItem)]
        }

        // Same item from here on.
        var events: [PlaybackEvent] = []
        if let stale = stalePosition {
            if s.position == stale { return [] }
            stalePosition = nil
        }
        let newTrack = item.track
        // Artwork can show up a reading after the item does (as on the Mac); it updates the card, never starts a new listen.
        if !newTrack.sameMetadata(as: cur.track) || newTrack.artworkData != cur.artworkData { events.append(.trackUpdated(newTrack)) }
        current = item

        let pos = s.position
        let expected = extrapolated(at: t)
        let gap = t.timeIntervalSince(anchor.at)

        if rate > 0, anchor.rate > 0, gap > maxGap {
            // Back after a silence (the app was suspended) with the same item still playing.
            // The player may first hand back the position it had before we left; wait for a real reading.
            if pos == anchor.pos { return events }
            // The position advanced exactly as far as the clock did: a pause would make it advance less and a seek would make it jump, so
            // the song played the whole time. Fill the silence with positions (the tracker credits gaps of at most 10 s) so the play is
            // credited, and its start time stays the real one. Any other change falls through to the seek / wrap handling.
            if pos >= anchor.pos, abs((pos - anchor.pos) - gap * anchor.rate) <= continuityTolerance {
                var k = 1.0
                while k * fillStep < gap - 1 {
                    events.append(.position(at: anchor.at.addingTimeInterval(k * fillStep), position: anchor.pos + k * fillStep * anchor.rate, rate: anchor.rate))
                    k += 1
                }
                events.append(.position(at: t, position: pos, rate: rate))
                anchor = (t, pos, rate)
                return events
            }
        }

        if (rate > 0) != (anchor.rate > 0) {
            events.append(.rateChanged(at: t, position: pos, rate: rate))
        } else if abs(pos - expected) > seekTolerance {
            let d = item.duration ?? .infinity
            let wrapped = rate > 0 && anchor.rate > 0 && pos <= repeatHead
                && ((gap <= maxGap && expected >= d - repeatTail) || (gap > maxGap && pos + seekTolerance < anchor.pos))
            if wrapped {
                // A restart of the same item (repeat-one, or one queued twice). After a long silence this also covers "it looped while we
                // were away": the play in progress now began just before `pos`, so that is the listen to start.
                events.append(.trackChanged(newTrack, at: t, position: pos, rate: rate, cause: .repeatLoop))
            } else {
                events.append(.seek(at: t, from: expected, to: pos))
            }
        } else if rate > 0 {
            events.append(.position(at: t, position: pos, rate: rate))
        }
        anchor = (t, pos, rate)
        return events
    }

    private func isPlausible(_ position: Double, for item: PlayerItemInfo) -> Bool {
        guard let d = item.duration, d > 0 else { return position >= 0 }
        return position >= 0 && position <= d + 1
    }

    private func sane(_ position: Double, for item: PlayerItemInfo) -> Double { isPlausible(position, for: item) ? position : 0 }
}
