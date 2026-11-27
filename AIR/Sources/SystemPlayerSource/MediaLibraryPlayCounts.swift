#if os(iOS)
import Foundation
import MediaPlayer
import Pipeline

/// Play counts for the whole on-device media library, for catch-up (`ScrobblePipeline.catchUp`, docs/CROSS_DEVICE.md §2).
///
/// Every song is reported, including those at count 0: a song missing from the baseline would have its first play ignored as "new to the
/// library". Read off the main thread (the spike timed the library at several thousand songs). Needs the Media & Apple Music permission.
///
/// **UNVERIFIED as an integrated provider** until run on a device through the spike's catch-up dry run; the counts themselves are verified
/// (FINDINGS "Third spike run").
public struct MediaLibraryPlayCounts: PlayCountProviding {
    public enum ProviderError: Error, Equatable { case notAuthorized }

    public init() {}

    public func snapshot() async throws -> PlayCountSnapshot {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { throw ProviderError.notAuthorized }
        return await Task.detached(priority: .utility) {
            let takenAt = Date()
            let items = (MPMediaQuery.songs().items ?? []).map { i in
                PlayCountItem(storeID: i.playbackStoreID, persistentID: String(i.persistentID), title: i.title ?? "", artist: i.artist,
                              album: i.albumTitle, durationSeconds: i.playbackDuration, playCount: i.playCount, lastPlayed: i.lastPlayedDate,
                              dateAdded: i.dateAdded)
            }
            return PlayCountSnapshot(takenAt: takenAt, items: items)
        }.value
    }
}
#endif
