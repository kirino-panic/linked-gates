#if os(iOS)
import Foundation
import MediaPlayer
import Tracker
import MelodiniqCore
import MelodiniqStrings

/// The iOS `PlaybackSource`: reads the system Music player (`MPMusicPlayerController.systemMusicPlayer`), turns each reading into a
/// `PlayerSnapshot`, and lets `SystemPlayerNormalizer` produce the `PlaybackEvent`s. Everything with judgement lives in the normalizer
/// (tested against recorded device sessions); this file is only the platform plumbing.
///
/// **Foreground only, by design for now.** The 1 s heartbeat is a main-thread timer, which iOS stops when the app is suspended, and nothing is
/// delivered while it is. The tracker credits no time across that gap; play-count catch-up recovers the plays (docs/CROSS_DEVICE.md).
/// Whether to keep the app alive in the background is a separate owner decision (docs/PORTABILITY.md §7.2).
///
/// **UNVERIFIED as an integrated source:** the observation logic is verified from the device spike; this class itself has been compiled for iOS
/// but not yet run on a device.
public final class SystemPlayerSource: PlaybackSource, @unchecked Sendable {
    public let displayName = "Apple Music (system player)"
    private let recordTo: URL?
    private let lock = NSLock()
    private var observer: Observer?

    /// `recordTo`: when set, every snapshot is appended there as a `PlayerSnapshotLog` line (debug builds: turns a session into a replay fixture).
    public init(recordTo: URL? = nil) { self.recordTo = recordTo }

    public func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>) {
        let (events, ev) = AsyncStream.makeStream(of: PlaybackEvent.self)
        let (status, st) = AsyncStream.makeStream(of: SourceStatus.self)
        st.yield(.starting)
        var access = MPMediaLibrary.authorizationStatus()
        if access == .notDetermined { access = await MPMediaLibrary.requestAuthorization() }
        guard access == .authorized else {
            st.yield(.unavailable(Str.sourceSystemPlayerDenied.text))
            return (events, status)
        }
        let record = recordTo
        let o = await MainActor.run { Observer(events: ev, recordTo: record) }
        lock.withLock { observer = o; statusOut = st }
        await MainActor.run { o.start() }
        st.yield(.running)
        return (events, status)
    }

    private var statusOut: AsyncStream<SourceStatus>.Continuation?

    public func stop() async {
        let (o, st) = lock.withLock { () -> (Observer?, AsyncStream<SourceStatus>.Continuation?) in
            defer { observer = nil; statusOut = nil }
            return (observer, statusOut)
        }
        if let o { await MainActor.run { o.stop() } }
        st?.finish()
    }
}

@MainActor
private final class Observer {
    private let player = MPMusicPlayerController.systemMusicPlayer
    private let events: AsyncStream<PlaybackEvent>.Continuation
    private let recorder: FileHandle?
    private var normalizer = SystemPlayerNormalizer()
    private var timer: Timer?
    private var tokens: [NSObjectProtocol] = []
    /// The current item's encoded artwork, so the 1 s heartbeat does not re-render and re-encode the same cover every tick.
    private var artwork: (persistentID: MPMediaEntityPersistentID, data: Data?)?

    init(events: AsyncStream<PlaybackEvent>.Continuation, recordTo: URL?) {
        self.events = events
        if let url = recordTo {
            if !FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            recorder = try? FileHandle(forWritingTo: url)
            _ = try? recorder?.seekToEnd()
        } else { recorder = nil }
    }

    func start() {
        player.beginGeneratingPlaybackNotifications()
        let nc = NotificationCenter.default
        for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange, .MPMusicPlayerControllerPlaybackStateDidChange] {
            tokens.append(nc.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sample() }
            })
        }
        // Returning to the foreground: read immediately instead of waiting for the next tick.
        tokens.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        })
        // `.common` modes: a plain scheduled timer stops while the user scrolls (UITrackingRunLoopMode), and the tracker credits no gap over 10 s.
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.sample() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        sample()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        for t in tokens { NotificationCenter.default.removeObserver(t) }
        tokens = []
        player.endGeneratingPlaybackNotifications()
        try? recorder?.close()
        events.finish()
    }

    private func sample() {
        let item = player.nowPlayingItem.map {
            PlayerItemInfo(storeID: $0.playbackStoreID, persistentID: String($0.persistentID), title: $0.title ?? "", artist: $0.artist,
                           album: $0.albumTitle, duration: $0.playbackDuration, artworkData: artworkData(for: $0))
        }
        let snapshot = PlayerSnapshot(at: Date(), state: PlayerSnapshot.State(rawValue: player.playbackState.rawValue) ?? .stopped,
                                      position: player.currentPlaybackTime, rate: Double(player.currentPlaybackRate), item: item)
        if let recorder, let line = try? PlayerSnapshotLog.line(snapshot) { try? recorder.write(contentsOf: line) }
        for e in normalizer.ingest(snapshot) { events.yield(e) }
    }

    /// Small enough for the card at 3x and to keep in memory. A miss (no artwork yet) is retried each tick until the cover appears.
    private func artworkData(for item: MPMediaItem) -> Data? {
        if let a = artwork, a.persistentID == item.persistentID, a.data != nil { return a.data }
        let data = item.artwork?.image(at: CGSize(width: 300, height: 300))?.jpegData(compressionQuality: 0.85)
        artwork = (item.persistentID, data)
        return data
    }
}
#endif
