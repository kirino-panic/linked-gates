# Architecture

## Data flow
```
Music.app
  │  MediaRemote, reached through Apple's signed /usr/bin/perl loading our helper framework (private-API workaround; macOS direct-download edition only)
  ▼
AdapterSource  ── JSON lines ──▶ AdapterNormalizer ──▶ PlaybackEvent stream        (+ a 1 s heartbeat `.position`, owned by the source)
(iPhone: SystemPlayerSource ── PlayerSnapshot ──▶ SystemPlayerNormalizer ──▶ the same PlaybackEvent stream)
                                                          │
MelodiniqEngine (actor)                                   ▼
   PlaybackTracker (pure) ──▶ TrackerOutput: playingNow(track) | listen(track, startedAt, playedSeconds)
        │ playingNow ─▶ ScrobblePipeline.playingNow   (real time, best effort, never queued)
        │ listen ─────▶ ScrobblePipeline.enqueue ─▶ SQLite queue ─▶ processDue loop ─▶ ListenResolver ─▶ Submitter ─▶ ListenBrainz-compatible server
   catch-up (optional, iPhone): play-count diffs ─▶ reconstructed listens ─▶ the same queue
        ▼
   EngineEvent stream ─▶ EngineModel (@MainActor @Observable) ─▶ SwiftUI (popover, history, settings, onboarding)
```
An edition replaces only the top box with another `PlaybackSource` (the iPhone app uses `SystemPlayerSource`; a Mac App Store build would need a public-API one).
Everything below `PlaybackEvent` is shared. The iOS normalizer and catch-up are described in [CROSS_DEVICE.md](CROSS_DEVICE.md) §2 and §7.

## Playback events (`Tracker/Models.swift`)
`trackChanged(TrackInfo, at, position, rate, cause)` · `trackUpdated(TrackInfo)` · `position(at, position, rate)` · `rateChanged(at, position, rate)` · `seek(at, from, to)`.
`cause` is `.newItem` or `.repeatLoop`. `TrackInfo` carries title/artist/album/duration, `catalogID` or `libraryID`, `contentItemID`, and `artworkData`
(in memory only; excluded from `Codable`, so queued listens stay small).

## Adapter → events (`AdapterNormalizer`): what the real logs taught us
All of this is evidenced in [FINDINGS.md](../FINDINGS.md) and replayed by the fixtures in `Tests/TrackerTests/Fixtures`.
- The stream carries **every app's** now-playing; only `bundleIdentifier == com.apple.Music` is used. Another app taking over is treated as a pause.
- Messages are **full payloads or diffs**; the normalizer merges them (null removes a key).
- **Identity:** `uniqueIdentifier` is the Apple Music **catalog song ID** when the song was played from a *catalog context* (Home, playlists, albums, search) and the
  library **persistent ID** when played from the *Library view*. Heuristic: `0 < id < 10^12` ⇒ catalog. `playerInfo` notifications carry neither (and no `Store URL`).
- `contentItemIdentifier` has the shape `<queue>:<loop>:<item>`. A bumped loop counter (`A::B → A:1:B`) is **repeat-one**; a new item (even the same song queued
  twice, which arrives as a *diff* with `A+C::D`) is a **new track**; an `elapsedTime` jump with no change of identifier is a **seek**. If the identifier is not
  parseable the fallback is position-based (last 5 s → first 3 s, no seek ⇒ repeat).
- **Position** is extrapolated (`elapsedTime` + time since anchor × `playbackRate`); the adapter sends no periodic updates and its `timestamp` is whole-second,
  so anchors use *receipt time*. Jumps over 2 s versus the extrapolation are seeks.
- `playing: true` does not mean audio: buffering can leave `playbackRate` at 0 for seconds. Everything keys on `playbackRate`.
- Artwork arrives as base64 `artworkData`, sometimes after the title as its own diff (announced as `trackUpdated`). A new full payload never inherits the old cover.

## Tracker rules (`PlaybackTracker`, pure)
- Only time observed at `rate > 0` accumulates; gaps over 10 s between observations are not credited (sleep, stalls). Starting mid-track credits only what was seen.
- `playingNow` fires when audio actually starts (first `rate > 0`), not on track change. `listened_at` = first-play time − position at that time.
- `listen` fires **once per play instance** when played time reaches `min(duration/2, 240 s)` (duration may be refined after start).
- A seek, including back to 0:00, **never** starts a new listen. A repeat (loop cause, or the fallback rule) starts a new instance with its own `listened_at`.

## Pipeline (`Pipeline`)
- **Catalog identifiers:** besides `isrc` and `apple_music_id`, `origin_url` is the catalog song's own URL, in album form (`/album/<name>/<albumid>?i=<songid>`), so a server can read both IDs from it; `https://music.apple.com/song/<id>` is used only if the catalog gives no URL. Keys with no value are left out. `submission_client_version` is the app's version. A listen with a catalog song carries `upc` (the album's barcode), `apple_music_album_id` and `apple_music_artist_ids` in `additional_info`. Album ID and UPC are omitted if the song names more than one album. A transient lookup failure keeps the listen queued. Forwarders may drop these keys (FINDINGS: Multi-Scrobbler forwards a fixed set).
- **Listen identity:** every row has a `uuid`, origin device, provenance (`live`/`reconstructed`) and timing (`exact`/`estimated`); submitted listens carry `melodiniq_*` keys in `additional_info` ([CROSS_DEVICE.md](CROSS_DEVICE.md) §1).
- **Queue** (`pending_listens` in `pipeline.sqlite`): states `pending → sending → done | skipped | failed`. A listen is claimed with a compare-and-set
  (`state='sending'`) before it is sent; claims expire after 5 minutes (crash recovery). `processDue()` allows **one pass at a time per process** (actor reentrancy at
  every `await` once produced duplicate scrobbles) and re-runs if called mid-pass.
- **Backoff** 30 s → 2 min → 10 min → 1 h (cap). HTTP 429 pauses *all* submission for `Retry-After`. 401/403 is reported loudly and retried slowly. Other 4xx ⇒
  `failed` (kept, never retried, doesn't block others; the UI can requeue it). 5xx/network ⇒ retry. `retryPendingNow()` runs on every engine start so adding a
  server sends the backlog immediately.
- **No server configured:** `NoServerSubmitter` fails everything as *transient*, so listens wait in the queue.
- **`ListenResolver`** (most exact first): adapter catalog ID → ISRC via `ISRCResolver` · `MatchCache` (permanent, `track_matches`) · `LibraryIndex` (exact title+artist, plus
  album and duration ±1.5 s when known; answers only if every fitting entry has the same catalog ID; index refreshed on a miss, throttled to 10 min, with a 15-min grace for
  newly added songs) · ambiguous ⇒ recently-played history may break the tie only if exactly one candidate appears · otherwise **unmatched**.
- **Outcomes:** `resolved` | `unmatched(reason)` (definitive: `noCatalogLink`, `ambiguous`, `notInLibrary`, `noISRC`) | `retryLater` (transient: network, rate limit,
  auth, not signed in, grace). The user setting *submit unmatched* applies **only** to definitive outcomes; transient failures always stay queued.
- `ListenBrainzSubmitter`: `POST {base}/1/submit-listens`, `Authorization: Token …`; plain http only for loopback or hosts the user names explicitly.

## Apple Music access
- `RequestAuthorizer` makes credentials pluggable: `NativeAuthorizer` adds nothing (MusicKit attaches the developer and user tokens), `JWTAuthorizer` signs from a `.p8` (CLI).
- `MusicKitTransport` sends `URLRequest`s through `MusicDataRequest`; on API errors it returns `error.originalResponse` so status handling is identical to plain HTTP.
- `AppleMusicAccess` (in `MelodiniqCore`) bundles `isAuthorized`, `storefront`, transport and authorizer: the seam tests use instead of real MusicKit.
- Verified on a development-signed **and** a Developer ID-signed, non-sandboxed build: no provisioning profile and no entitlements are required **for MusicKit** (anything with restricted entitlements, such as iCloud/CloudKit, would need a profile), only the
  MusicKit App Service on the identifier and the `NSAppleMusicUsageDescription` Info.plist string.

## Settings, secrets, state on disk
- `AppSettings` (UserDefaults): `submitUnmatched`, `listenBrainzURL`, `allowPlainHTTP`, `catchUpEnabled` (off by default), `checkOtherScrobblers`, `otherScrobblersUser`, `otherScrobblersWaitMinutes`, `finishedOnboarding`, `settingsPane` (the Mac Settings pane to reopen on). `Secrets`: only the server token (Keychain, app-namespaced).
- `SettingsConfiguration.make` builds an `EngineConfiguration` from settings + Keychain (the CLI builds the same from env via `EnvironmentConfiguration`).
- `~/Library/Application Support/melodiniq/`: `pipeline.sqlite` (queue + match cache), `library-index.json` (24 h), and `isrc.sqlite`.

## UI layering
`MelodiniqUI` views take an `EngineModel` and an `AccountsActions` (implemented by the app, mocked by `MockAccounts`), so they render from sample data
(`PreviewData`) and are portable. `AppCore` (`MelodiniqCore`) owns the engine, restarts it (debounced) when settings change, and implements the actions; the Mac `AppController` and the iPhone `PhoneController` add only platform pieces (menu bar, launch at login, the probe flags; the iOS source and play-count provider).

## Distribution
- **Direct download (Developer ID):** the first shipping target (decision 12). Verified end to end: MusicKit tokens, the bundled helper, notarization and stapling (`scripts/release.sh`).
- **Mac App Store:** the perl-loaded helper is a private-API workaround and needs a non-sandboxed app, so a store build needs a different `PlaybackSource` built on public APIs
  (expected to be less accurate: no loop counter). Unbuilt.
- **iOS:** the iPhone app (`MelodiniqPhone`) runs as a development build on the owner's iPhone. No public API delivers Music.app track changes to a suspended app, so exact live capture works only while the process is alive; the rest is flagged catch-up. How it is distributed (and whether it may keep itself alive) is an open owner decision ([PORTABILITY.md §7.2](PORTABILITY.md)).
