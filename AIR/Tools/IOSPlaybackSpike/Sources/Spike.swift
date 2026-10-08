import Foundation
import MediaPlayer
import MusicKit
import Combine
import UIKit

/// Records raw system-player state to JSONL. Two views of the same player, deliberately: `MPMusicPlayerController` (ids, position, repeat mode)
/// and MusicKit's `SystemMusicPlayer` (entry/item and play parameters), so we learn which one exposes the exact catalog ID for library plays.
@MainActor @Observable
final class Spike {
    var status = "starting"   // internal (not private) so extensions in other files can set it
    var recent: [String] = []
    var lineCount = 0

    let fileURL: URL
    var fileName: String { fileURL.lastPathComponent }

    private let mp = MPMusicPlayerController.systemMusicPlayer
    private var handle: FileHandle?
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private var seenIDs = Set<String>()
    private let bootUptime = ProcessInfo.processInfo.systemUptime

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        fileURL = docs.appendingPathComponent("spike-\(stamp).jsonl")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
        log("launch", ["os": UIDevice.current.systemVersion, "model": UIDevice.current.model])
        Task { await start() }
    }

    private func start() async {
        let music = await MusicAuthorization.request()
        let library: MPMediaLibraryAuthorizationStatus = await MPMediaLibrary.requestAuthorization()
        log("authorization", ["musicKit": "\(music)", "mediaLibrary": "\(library.rawValue)"])
        status = "musicKit=\(music) library=\(library.rawValue)"

        mp.beginGeneratingPlaybackNotifications()
        let nc = NotificationCenter.default
        for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange, .MPMusicPlayerControllerPlaybackStateDidChange,
                     .MPMusicPlayerControllerVolumeDidChange] {
            nc.addObserver(forName: name, object: mp, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.snapshot(reason: "notification:\(n.name.rawValue)") }
            }
        }
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
                     UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification, UIApplication.willTerminateNotification,
                     UIApplication.didReceiveMemoryWarningNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated {
                    self?.log("app", ["event": n.name.rawValue])
                    if n.name == UIApplication.didBecomeActiveNotification { self?.playCounts(reason: "became-active") }
                }
            }
        }
        // MusicKit's player publishes its own state changes; log them as a separate stream.
        SystemMusicPlayer.shared.state.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.snapshot(reason: "musickit-state") }
        }.store(in: &bag)
        SystemMusicPlayer.shared.queue.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.snapshot(reason: "musickit-queue") }
        }.store(in: &bag)

        snapshot(reason: "initial")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.snapshot(reason: "tick") }
        }
    }

    func snapshot(reason: String) {
        var f: [String: Any] = [
            "reason": reason,
            "state": mp.playbackState.rawValue,
            "position": mp.currentPlaybackTime,
            "rate": mp.currentPlaybackRate,
            "repeat": mp.repeatMode.rawValue,
            "shuffle": mp.shuffleMode.rawValue,
            "indexInQueue": mp.indexOfNowPlayingItem,
        ]
        if let i = mp.nowPlayingItem {
            if i.playbackStoreID != "0" { seenIDs.insert(i.playbackStoreID) }
            f["item"] = [
                "title": i.title ?? "", "artist": i.artist ?? "", "album": i.albumTitle ?? "",
                "playbackStoreID": i.playbackStoreID, "persistentID": "\(i.persistentID)",
                "isCloudItem": i.isCloudItem, "hasProtectedAsset": i.hasProtectedAsset,
                "duration": i.playbackDuration, "mediaType": i.mediaType.rawValue,
                "playCount": i.playCount, "lastPlayed": i.lastPlayedDate.map { $0.timeIntervalSince1970 } ?? NSNull(),
                "isrc": (i.value(forProperty: "isrc") as? String) ?? NSNull(),
            ] as [String: Any]
        }
        let sp = SystemMusicPlayer.shared
        var mk: [String: Any] = ["status": "\(sp.state.playbackStatus)", "repeat": "\(String(describing: sp.state.repeatMode))",
                                 "shuffle": "\(String(describing: sp.state.shuffleMode))"]
        if let e = sp.queue.currentEntry {
            mk["entryID"] = e.id
            mk["entryTitle"] = e.title
            switch e.item {
            case let .song(s):
                mk["songID"] = s.id.rawValue
                mk["songIsrc"] = s.isrc ?? NSNull()
                mk["playParameters"] = s.playParameters.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? NSNull()
            case let .musicVideo(v): mk["musicVideoID"] = v.id.rawValue
            case nil: mk["item"] = "nil"
            @unknown default: mk["item"] = "unknown"
            }
        }
        f["musickit"] = mk
        log("player", f)
    }

    /// Library play counts for every item seen so far, read by exact store ID. A repeat-one loop played while the app was suspended leaves no
    /// event; if the count still rises by the number of loops, catch-up can recover repeats from it.
    func playCounts(reason: String, extra: [String] = []) {
        // playbackStoreID is not a filterable MPMediaItem property (a predicate on it raises NSInvalidArgumentException: the first version of
        // this crashed the app), so read the song list once and match by exact ID here.
        let wanted = seenIDs.union(extra)
        var byID: [String: [MPMediaItem]] = [:]
        for i in MPMediaQuery.songs().items ?? [] where wanted.contains(i.playbackStoreID) { byID[i.playbackStoreID, default: []].append(i) }
        var rows: [[String: Any]] = []
        for id in wanted.sorted() {
            guard let items = byID[id] else { rows.append(["id": id, "inLibrary": false]); continue }
            for i in items {
                rows.append(["id": id, "inLibrary": true, "title": i.title ?? "", "playCount": i.playCount, "skipCount": i.skipCount,
                             "lastPlayed": i.lastPlayedDate.map { $0.timeIntervalSince1970 } ?? NSNull(), "isCloudItem": i.isCloudItem,
                             "persistentID": "\(i.persistentID)"])
            }
        }
        log("playCounts", ["reason": reason, "items": rows])
    }

    /// Same IDs through the raw HTTP path the Mac app uses (`MusicDataRequest`, JSON untouched), to see whether the typed `Song` decoding
    /// failure (DecodingError.dataCorrupted on some tracks) comes from the model or from the data. Logs the full error and the raw body.
    func rawLookup(_ ids: [String]) {
        Task {
            let sf = (try? await MusicDataRequest.currentCountryCode.lowercased()) ?? "us"
            for id in ids where !id.isEmpty {
                var f: [String: Any] = ["id": id, "storefront": sf]
                if let url = URL(string: "https://api.music.apple.com/v1/catalog/\(sf)/songs/\(id)") {
                    do {
                        let r = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
                        f["status"] = r.urlResponse.statusCode
                        f["bytes"] = r.data.count
                        if let o = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
                           let a = ((o["data"] as? [[String: Any]])?.first?["attributes"]) as? [String: Any] {
                            f["name"] = a["name"] ?? NSNull(); f["isrc"] = a["isrc"] ?? NSNull(); f["attributeKeys"] = (a.keys.sorted())
                            f["releaseDate"] = a["releaseDate"] ?? NSNull(); f["contentRating"] = a["contentRating"] ?? NSNull()
                            f["audioVariants"] = a["audioVariants"] ?? NSNull()
                        }
                        f["body"] = String(decoding: r.data.prefix(6000), as: UTF8.self)
                    } catch { f["error"] = "\(error)" }
                }
                log("rawLookup", f)
                // And the typed model again, with the whole error rather than a prefix.
                do { _ = try await MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(id)).response(); f = ["id": id, "typed": "ok"] }
                catch { f = ["id": id, "typed": "failed", "error": "\(error)"] }
                log("typedLookup", f)
            }
        }
    }

    /// Exact-ID catalog lookups (never text search, rule 2): does each `playbackStoreID` the player reported resolve to a catalog song that is
    /// the same recording (title/artist) the player said it was playing?
    func lookup(_ ids: [String]) {
        Task {
            for id in ids where !id.isEmpty {
                do {
                    let r = try await MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(id)).response()
                    if let s = r.items.first {
                        log("lookup", ["id": id, "found": true, "title": s.title, "artist": s.artistName, "album": s.albumTitle ?? NSNull(),
                                       "isrc": s.isrc ?? NSNull(), "duration": s.duration ?? NSNull()])
                    } else { log("lookup", ["id": id, "found": false]) }
                } catch { log("lookup", ["id": id, "error": "\(error)"]) }
            }
        }
    }

    func log(_ kind: String, _ fields: [String: Any]) {
        var o = fields
        o["kind"] = kind
        o["wall"] = Date().timeIntervalSince1970
        o["uptime"] = ProcessInfo.processInfo.systemUptime - bootUptime
        guard JSONSerialization.isValidJSONObject(o), let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        handle?.write(d); handle?.write(Data("\n".utf8))
        lineCount += 1
        if kind != "player" || fields["reason"] as? String != "tick" {   // keep the on-screen list readable; the file has everything
            recent.append(String(decoding: d, as: UTF8.self).prefix(160) + "")
            if recent.count > 40 { recent.removeFirst(recent.count - 40) }
        }
    }
}
