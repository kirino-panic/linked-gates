# Cross-platform portability (macOS → iOS, and other editions)

**Audience:** an agent (or person) working on the iOS app or another edition. Read [AGENTS.md](../AGENTS.md) first; its hard rules apply to every platform. The cross-device design (identity, catch-up, CloudKit on hold) is in [CROSS_DEVICE.md](CROSS_DEVICE.md); this file is about the platform.
**Honesty convention** (same labels in [CROSS_DEVICE.md](CROSS_DEVICE.md) and [FINDINGS.md](../FINDINGS.md)):
**VERIFIED** = observed in this repo on a real build, or by compiling/running our own code · **CHECKED** = read first-hand from a primary source (official documentation, a vendor page, someone's source code) but not run here ·
**REPORTED** = secondhand (forum posts, reviews, anecdotes) · **LIKELY** = general platform knowledge or inference, untested · **UNKNOWN** = a question to answer by experiment.
Never promote CHECKED, REPORTED, LIKELY or UNKNOWN to VERIFIED without testing it, and record results in [FINDINGS.md](../FINDINGS.md).

## 1. Summary
| Layer | Shared with iOS? | Notes |
|---|---|---|
| `Tracker`, `ISRCResolver`, `MusicUser`, `MusicKitBridge`, `MelodiniqStrings`, `Pipeline`, `MelodiniqCore` | **Yes, unchanged** | The scrobbling brain: tracker, queue, resolution, submission, engine, settings model, `AppCore` (shared controller) |
| `MelodiniqUI` (SwiftUI) | **Yes**, with iPhone screens of its own | `PhoneScreens.swift` holds the iPhone layout; the Mac popover/history/settings stay Mac-shaped (§6) |
| `AdapterSource`, executables (`melodiniq-*`, `ui-preview`, …) | **No** (macOS only) | `AdapterSource` is wrapped in `#if os(macOS)`, so it is an empty module on iOS |
| `SystemPlayerSource` | iOS only | The iOS playback source and `MediaLibraryPlayCounts` (§3, §7) |
| `App/` | Two targets | `Melodiniq` (macOS menu-bar app, `App/Sources`) and `MelodiniqPhone` (iPhone app, `App/iOS`), both thin shells over `AppCore` |

## 2. What is verified
- **Compilation:** every library target cross-compiles for `arm64-apple-ios18.0` (VERIFIED 2026-10-07, iPhoneOS 27.0 SDK). Keep this loop green:
  ```bash
  for t in Tracker ISRCResolver MusicUser MusicKitBridge MelodiniqStrings Pipeline MelodiniqCore MelodiniqUI SystemPlayerSource; do
    swift build --target $t --triple arm64-apple-ios18.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)" --scratch-path /tmp/ios-build
  done
  ```
- **On the owner's iPhone (iPhone 17 Pro Max, iOS 27.0), VERIFIED:** the spike's MusicKit catalog lookups (authorization and token vending work on a development-signed build); suspended apps observe nothing; foreground repeat-one shows up as a position wrap; `playbackStoreID` is an exact catalog ID (7 of 7, library items included); library play counts recover loops played while suspended; the real catch-up runs against the real library (FINDINGS "iOS device spike" and the spike runs after it).
- **The iPhone app** (`MelodiniqPhone`) is built, installed and run on that device; a foreground session recorded by the app is a regression fixture (`ios-foreground-play-with-stall.jsonl`).
- The owner saw a live scrobble submitted from the phone; the full device test in §9 has not been run.
- **Not verified on iOS:** background behaviour with a keep-alive, Keychain access while locked, file protection during a locked background wake, ATS/Local Network behaviour (§7.3–7.4).

## 3. The seam: `PlaybackSource`
Everything downstream of `PlaybackEvent` is shared. An edition = a `PlaybackSource` + an app shell.
```swift
public protocol PlaybackSource: Sendable {
    var displayName: String { get }
    func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>)
    func stop() async
}
```
(`Sources/MelodiniqCore/PlaybackSource.swift`. Implementations: `Sources/AdapterSource/AdapterSource.swift` (macOS) and `Sources/SystemPlayerSource/SystemPlayerSource.swift` (iOS). Normalizers: `AdapterNormalizer` and `SystemPlayerNormalizer` in `Tracker`.)

**Contract every source must honour** (the tracker's correctness depends on it; see [ARCHITECTURE.md](ARCHITECTURE.md) for why):
1. Emit events **in time order**, each carrying its own `at: Date` (when the position was valid). The tracker never reads the wall clock.
2. **Heartbeat:** while audio plays, emit `.position(at:position:rate:)` roughly **once per second**. The tracker refuses to credit gaps over 10 s between observations (sleep, stalls), so background time without a timer is **not credited** (§7).
3. `trackChanged` when the playing item changes (cause `.newItem`) **or when the same item restarts via repeat-one** (cause `.repeatLoop`, with the new start position). The same song queued twice is two items. A seek (position jump with no item change) is `.seek`; it must **not** be reported as a track change or a loop.
4. `rateChanged` for play/pause/buffering. **Key everything on rate > 0, not on a "playing" flag**: on macOS the helper reported `playing: true` ~10 s before audio started. `playingNow` and `listened_at` are derived from the first `rate > 0`.
5. `TrackInfo.catalogID` **only when you have the exact Apple Music catalog song ID** for the playing item; otherwise set `libraryID` (any stable local identifier) and leave `catalogID` nil so the resolver takes the `LibraryIndex` path. Never put a guessed ID in `catalogID` (hard rule 2). `durationSeconds` may arrive refined later (`trackUpdated`). `artworkData` is optional, in-memory only.
6. `SourceStatus`: `.running`, `.starting`, `.restarting(reason)`, `.unavailable(userFacingReason)`. `start()` throws a `SourceError` if the source cannot work at all.
7. Both streams must finish when `stop()` is called.

## 4. Module-by-module notes
| Target | iOS-relevant details |
|---|---|
| `Tracker` | Pure Swift/Foundation. `LogReplay` replays adapter-format JSONL; iOS sessions use the `PlayerSnapshotLog` format (§8) |
| `ISRCResolver` | CryptoKit + system SQLite: fine. `ISRCResolver.fromEnvironment` and `DeveloperTokenGenerator` are CLI paths (use `NativeAuthorizer`). **Path helper uses `NSHomeDirectory() + "/Library/Application Support/melodiniq"`**: pass an explicit `cachePath`/support directory on iOS |
| `MusicUser` | `AppleMusicUserAPI`, `LibraryIndex`, token stores. `KeychainUserTokenStore` is generic-password based: see §7.3. `LocalAuthServer` (`NWListener`) is the CLI's web sign-in and **must not be used on iOS** |
| `MusicKitBridge` | `MusicKitTransport` and `NativeAppleMusic` over `MusicDataRequest` / `MusicAuthorization`. On iOS prefer the raw `MusicDataRequest` path: typed MusicKit requests threw `DecodingError` once on the device (FINDINGS) |
| `Pipeline` | SQLite queue, resolver, `ListenBrainzSubmitter`, catch-up. Portable. The queue survives restarts, which matters more on iOS where the process is killed often |
| `MelodiniqStrings` | Portable. Reads only the bundled `Localizable.strings` |
| `MelodiniqCore` | `MelodiniqEngine`, `EngineModel`, `AppCore`, `AppSettings`, `SettingsConfiguration`, `AppleMusicAccess`. **`EnvironmentConfiguration.defaultSupportDirectory()` uses `NSHomeDirectory()`**: an app should always pass its own `supportDirectory` |
| `MelodiniqUI` | Platform branches: `PlatformImage` (`NSImage`/`UIImage`) in `NowPlayingCard.swift`, a guarded `NSPasteboard`/`UIPasteboard` in `HistoryView.swift`, and `PhoneScreens.swift` for iOS |

## 5. The iOS app target (as built)
- `MelodiniqPhone` in `App/project.yml`: iPhone only, iOS 18, depends on the same package products as the Mac app plus `SystemPlayerSource`, **not** `AdapterSource`. Signing values come from the untracked `App/Local.xcconfig`.
- **One App ID for both apps** (decision 28): MusicKit and the CloudKit container already live on it.
- Info.plist (`App/iOS/Info.plist`): `NSAppleMusicUsageDescription`, `NSLocalNetworkUsageDescription`, and an ATS exception for plain-http servers with in-code enforcement (HTTPS unless the user allows that exact host), as on the Mac. App Store review of such an exception needs a justification.
- The controller is factored: `AppCore` (`MelodiniqCore`) holds settings, secrets, setup status, the debounced engine restart and the account actions; `AppController` (Mac) and `PhoneController` (iPhone) keep only platform pieces.
- Do **not** reintroduce a developer-key or dry-run option (decisions 11 and 13). New text goes into `Localizable.strings` + `Str.swift` (hard rule 4).
- Build and install on the connected iPhone: `scripts/ios-app.sh` (`record` saves session fixtures, `pull` fetches them).

## 6. UI on iOS
- `PhoneRootView` (Now Playing / History / Settings tabs) and a full-screen onboarding cover, in `Sources/MelodiniqUI/PhoneScreens.swift`, built from the shared blocks (`NowPlayingCard`, `ScrobbleProgressBar`, `ArtworkView`, `StatusIcon`, `Badge`, `RecentRow`) and the shared form sections (`ScrobblingSection`, `AppleMusicSection`, `ServerSection`). The iPhone gets iOS conventions where they differ
  (2026-10-26 HIG review): inset-grouped lists with large titles, a failed-count badge on the History tab, full-size row buttons, a labelled URL field
  with the URL keyboard, a full-width onboarding button, and iPhone wording (`phone.*` strings: no "Music.app", "the Settings tab"). Each difference is
  behind `#if os(iOS)`, so the Mac is unchanged.
- The Mac views stay Mac-shaped: `MenuBarContent` (fixed 340 pt popover, shortcut glyphs), `HistoryView` (`Table`), `SettingsView` (`TabView` whose panes size to their content), `OnboardingView` (fixed 520×520).
- Not built: an iPad layout; provenance/origin in the history detail.
- `ui-preview` is a **macOS** tool (AppKit hosting). iOS screens are checked in the iPhone 17 Pro Max simulator with `-previewScreens YES` (DEVELOPMENT.md "Verifying UI") and behaviour on the device. Do not claim an iOS layout works from the macOS harness.

## 7. iOS platform behaviour
### 7.1 Observing playback: the evidence (details and links in FINDINGS.md "iOS scrobbling" and the spike runs)
The macOS source works because a private-API workaround exposes what Music.app plays. iOS has no equivalent: **no public API delivers Music.app track changes to a suspended app** (Apple DTS, forums; VERIFIED on the device).

| Signal | Identity | Timing | Coverage | Status |
|---|---|---|---|---|
| `MPMusicPlayerController.systemMusicPlayer` (notifications + polling) | `playbackStoreID` = exact catalog ID | Real, but **only while our process runs** | Plays from Music.app, Siri, lock screen, CarPlay on this phone | **VERIFIED**: exact IDs (7 of 7, library items included), nothing delivered while suspended, burst on return. A library song with no store ID (never-matched local file) is untested |
| MusicKit `SystemMusicPlayer` | `currentEntry` only (no queue) | Same | Same | VERIFIED: lags the `MPMusicPlayerController` item by a beat; use one source per listen |
| Library `MPMediaItem.playCount` / `lastPlayedDate` diffs | persistent/store ID | Only the *last* play's time | Library items only | **VERIFIED**: recovers loops played while suspended; the count can lag 1–3 min |
| `/v1/me/recent/played/tracks` | Exact catalog ID (+ ISRC for `songs`) | **None** | Repeats collapsed; depth UNKNOWN | VERIFIED: no timestamp key. REPORTED: depth, per-surface gaps |
| Apple privacy export (Play Activity CSV) | **No track ID/ISRC** | Exact per-play times | Everything; manual, ~7 days late | CHECKED (published column list) |
| App's own player (`ApplicationMusicPlayer`) | Exact | Exact; stays alive legitimately | Only plays started in *our* app | LIKELY |

**Conclusion.** Exact timing plus exact identity together is available only from the system player, and only while our process is alive.
- The open-source scrobbler memor keeps itself alive with the `audio` background mode and a perpetual silent `AVAudioEngine` mixed with other audio (CHECKED by reading its source).
- **App Review rejects silent keep-alive (guideline 2.5.4).** Scrobblie ships an "Always-On Detection" mode on the App Store, LIKELY justified by a genuine background-audio feature (REPORTED; unverified).

### 7.2 Design, and the owner decision it depends on
- **Layer 1, live (built):** `SystemPlayerSource` polls the system player at 1 Hz while alive, plus notifications, and detects repeat-one by position wrap on the same item.
- **Layer 2, catch-up (built, off by default):** play-count diffs at engine start and when the app becomes active (CROSS_DEVICE §2). Not built: background refresh (`BGAppRefreshTask`), a Shortcuts "Music opened/closed" automation calling an App Intent, recently-played corroboration.
- **Layer 3, the Mac**, and cross-device dedup: CROSS_DEVICE §9.

**Owner decision (open): how is the iOS app distributed, and does it keep itself alive?**
- *Personal / ad-hoc / TestFlight-internal builds* can ship the silent-audio keep-alive: near-macOS accuracy while not force-quit, at a battery cost.
- *App Store* builds cannot. They get layer 1 only while the app is open or recently backgrounded, plus layers 2–3.
- Options: both flavours from one target with a compile flag, or our own player (`ApplicationMusicPlayer`) as the honest App Store way to stay alive.
- **Proposed battery policy:** keep alive only while Music plays; stop after a few minutes of pause; re-arm when the app opens, from the Music-opened automation or background refresh; "always on" as an opt-in. While alive, prefer notifications to a tight poll and sample position every few seconds (still under the 10 s gap rule).

**Still to settle on a device:** can a keep-alive audio session be (re)started from the background (e.g. an App Intent)? battery cost per hour? does it survive a phone call or Siri? Never infer background behaviour from the simulator.

### 7.3 Credentials and storage
- **Keychain accessibility (LIKELY a real bug if untreated):** `KeychainUserTokenStore.save` does not set `kSecAttrAccessible`. On iOS the default is *when unlocked*, so a background wake with the device locked would fail to read the server token. If background submission is in scope, store with `kSecAttrAccessibleAfterFirstUnlock` (iOS-only; keep macOS behaviour intact) and add a test that does not touch the real Keychain. The rules about one read per process and `exists()` still apply.
- **SQLite / files:** LIKELY default file protection allows reads after first unlock; verify, because a locked background wake must be able to open the queue.
- **Storefront** comes from `NativeAppleMusic.storefront()`; `AppleMusicAccess` falls back to `us`.

### 7.4 Networking
- Local-network servers need the Local Network permission and, for plain http, the ATS exception. On macOS a missing usage string gave error -1009 with `unsatisfied (Local network prohibited)`.
- Plain-http allowance is per exact host; keep that model.

### 7.5 MusicKit on iOS
Authorization and token vending work on a development-signed iPhone build with MusicKit enabled on the App ID (VERIFIED by the spike). The simulator LIKELY cannot authorize MusicKit; test on the device. Neither player API exposes an ISRC; the catalog lookup does.

### 7.6 Working in tandem with the macOS app
**The Mac cannot be assumed to be on.** The iPhone captures, resolves and submits on its own; the Mac helps when awake (CROSS_DEVICE).
Considered and kept out:
- **Rejected:** a custom-metadata side channel (iOS cannot write track metadata, MusicKit library writes are unavailable on macOS, playlists carry no times).
- **Optional backfill, default off:** an importer for Apple's Play Activity CSV could re-time listens *already identified exactly*. It has no track IDs, so any join is by metadata: owner call under rule 2.

### 7.7 Repeats on iOS (owner priority, decision 27)
- **While the process is alive** a repeat becomes its own listen by position wrap (VERIFIED: one listen per loop on the device fixture). Seeks never start a listen. `repeatMode` is readable; use it only as a hint.
- **While suspended** nothing is observed. Catch-up infers the count from the play-count delta (library songs only); those listens are `reconstructed`/`estimated` and carry the `melodiniq_*` keys, never `live`. Repeats of non-library streams while suspended are lost.
- Acceptance status: recorder and replay fixtures done; foreground repeat-one done; suspended repeat-one credits nothing live and catch-up yields the right count (device dry run); **not done:** "same song queued twice" on iOS, repeat-all, and a submitted (not dry-run) catch-up checked against the server for duplicates.

## 8. Testing and fixtures
- `swift test` runs on the **macOS host** and covers all portable logic; keep it green. It cannot exercise iOS APIs.
- iOS sessions are recorded as `PlayerSnapshot` JSONL by `PlayerSnapshotLog` (the app's `record` mode or the spike) and replayed through `SystemPlayerNormalizer` + `PlaybackTracker` on the Mac. Fixtures: `Tests/TrackerTests/Fixtures/ios-*.jsonl`. They are real listening data: private repos only.
- Behaviour that cannot be tested in CI (background wakes, Keychain while locked, permission prompts) needs a documented manual procedure and an entry in FINDINGS.md.

## 9. Order of work
The single roadmap is [CROSS_DEVICE.md §5](CROSS_DEVICE.md#5-order-of-work-current). iOS-specific items still open: the keep-alive/distribution decision (§7.2), Keychain accessibility and file protection (§7.3), an iPad layout, and a full device test (play → threshold → queued → resolved → submitted; kill the app mid-queue and relaunch).

## 10. Other editions on the same seam
A **Mac App Store** build can't use the macOS helper (private-API workaround, needs a non-sandboxed app). It would need a public-API `PlaybackSource` for the Mac and is expected to be less accurate (no loop counter). Unbuilt; see [ARCHITECTURE.md](ARCHITECTURE.md#distribution).

## 11. Rules that bite on iOS in particular
- No developer key or token in the app; MusicKit supplies credentials (rule 1). No catalog text search; no guessed `catalogID` (rule 2).
- No user-facing literals in code (rule 4). Verify UI by actually running/capturing it, not from a different platform's harness (rule 5).
- The tracker stays pure and clock-free (rule 6); platform differences belong in the source and the app shell, never in `Tracker`/`Pipeline`.
- Disclose changes to the owner's accounts and devices (rule 9): new App IDs, capabilities, certificates, provisioning profiles.

## 12. Windows: not pursued (decision 30)
The owner's Windows listening is scrobbled by their own Apple Music web-app wrapper; Melodiniq treats it as another scrobbler on the account (CROSS_DEVICE §9.5). The assessment made on 2026-10-25 (no track ID in Windows media controls, the developer-token conflict with rule 1, CloudKit from non-Apple clients, the Apple-only imports in "portable" targets) and the withdrawn research brief are in git history: `git show 434422d:docs/PORTABILITY.md` and `git show 434422d:docs/WINDOWS_RESEARCH_BRIEF.md`.
