# Cross-platform portability (macOS → iOS, and other editions)

**Audience:** an agent (or person) building the iOS app. Read [AGENTS.md](../AGENTS.md) first; its hard rules apply to every platform.
**Honesty convention used below** (same labels in [CROSS_DEVICE.md](CROSS_DEVICE.md) and [FINDINGS.md](../FINDINGS.md)):
**VERIFIED** = observed in this repo on a real build, or by compiling/running our own code · **CHECKED** = read first-hand from a primary source (official documentation, a vendor page, someone's source code) but not run here ·
**REPORTED** = secondhand (forum posts, reviews, anecdotes) · **LIKELY** = general platform knowledge or inference, untested · **UNKNOWN** = a question to answer by experiment.
Never promote CHECKED, REPORTED, LIKELY or UNKNOWN to VERIFIED without testing it, and record results in [FINDINGS.md](../FINDINGS.md).

## 1. Summary
| Layer | Shared with iOS? | Notes |
|---|---|---|
| `Tracker`, `ISRCResolver`, `MusicUser`, `MusicKitBridge`, `MelodiniqStrings`, `Pipeline`, `MelodiniqCore` | **Yes, unchanged** (compile-verified) | The scrobbling brain: tracker, queue, resolution, submission, engine, settings model |
| `MelodiniqUI` (SwiftUI) | **Compiles; needs iOS-appropriate layouts** | Several views are Mac-shaped (see §6); reuse pieces, redesign screens |
| `AdapterSource`, executables (`melodiniq-*`, `ui-preview`, …) | **No** (macOS only) | `AdapterSource` is wrapped in `#if os(macOS)`, so it is an empty module on iOS |
| `App/` (macOS menu-bar app) | **No** | AppKit, `MenuBarExtra`, `SMAppService`; its controller logic is mostly portable and should be factored out (§5) |
| The **playback source** | **Must be written for iOS** | The one genuinely new component (§3) |

## 2. What is verified
- **VERIFIED (2026-10-07, iPhoneOS 27.0 SDK):** every library target cross-compiles for `arm64-apple-ios18.0`:
  `Tracker ISRCResolver MusicUser MusicKitBridge MelodiniqStrings Pipeline MelodiniqCore MelodiniqUI` (and `AdapterSource`, trivially, because it is empty on iOS).
  ```bash
  for t in Tracker ISRCResolver MusicUser MusicKitBridge MelodiniqStrings Pipeline MelodiniqCore MelodiniqUI; do
    swift build --target $t --triple arm64-apple-ios18.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)" --scratch-path /tmp/ios-build
  done
  ```
  Caveat: this proves **compilation only**. Nothing has been linked into an iOS app, run in the simulator, or run on a device. Keep this loop green; add it to CI if CI exists.
- The package declares `platforms: [.macOS("15.0"), .iOS("18.0")]`.
- **VERIFIED on macOS** (and therefore the logic is proven; the platform APIs underneath are what differ): the tracker rules, queue/resolver/submitter, native MusicKit access
  (`MusicAuthorization`, `MusicDataRequest`) on development-signed and Developer ID-signed builds with **no provisioning profile and no entitlements**, only the MusicKit App Service on the identifier
  plus `NSAppleMusicUsageDescription`.
- **Not verified for iOS:** MusicKit authorization/tokens on iOS, any playback-observation API, background behaviour, Keychain accessibility behaviour, ATS/Local Network behaviour (all in §7).

## 3. The seam you implement: `PlaybackSource`
Everything downstream of `PlaybackEvent` is shared. An iOS edition = a new `PlaybackSource` + an iOS app shell.
```swift
public protocol PlaybackSource: Sendable {
    var displayName: String { get }
    func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>)
    func stop() async
}
```
(`Sources/MelodiniqCore/PlaybackSource.swift`; macOS reference implementation: `Sources/AdapterSource/AdapterSource.swift`; normalization reference: `Sources/Tracker/AdapterNormalizer.swift`.)

**Contract your source must honour** (the tracker's correctness depends on it; see [ARCHITECTURE.md](ARCHITECTURE.md) for why):
1. Emit events **in time order**, each carrying its own `at: Date` (when the position was valid). The tracker never reads the wall clock.
2. **Heartbeat:** while audio plays, emit `.position(at:position:rate:)` roughly **once per second**. The tracker refuses to credit gaps over 10 s between observations (sleep, stalls).
   If your platform cannot run a timer in the background, the gap rule means background time is **not credited**; see §7 for what that implies.
3. `trackChanged` when the playing item changes (cause `.newItem`) **or when the same item restarts via repeat-one** (cause `.repeatLoop`, with the new start position). The same song queued twice
   is two items. A seek (position jump with no item change) is `.seek`; it must **not** be reported as a track change or a loop.
4. `rateChanged` for play/pause/buffering. **Key everything on rate > 0, not on a "playing" flag**: on macOS the helper reported `playing: true` ~10 s before audio started.
   `playingNow` and `listened_at` are derived from the first `rate > 0`.
5. `TrackInfo.catalogID` **only when you have the exact Apple Music catalog song ID** for the playing item; otherwise set `libraryID` (any stable local identifier) and leave `catalogID` nil so the
   resolver takes the `LibraryIndex` path. Never put a guessed ID in `catalogID` (hard rule 2). `durationSeconds` may arrive refined later (`trackUpdated`). `artworkData` is optional, in-memory only.
6. `SourceStatus`: `.running`, `.starting`, `.restarting(reason)`, `.unavailable(userFacingReason)`. `start()` throws a `SourceError` if the source cannot work at all.
7. Both streams must finish when `stop()` is called.

**Illustrative skeleton (UNTESTED, to show the shape only):**
```swift
public final class SystemPlayerSource: PlaybackSource, @unchecked Sendable {
    public let displayName = "Apple Music (system player)"
    public func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>) {
        let (events, ev) = AsyncStream.makeStream(of: PlaybackEvent.self)
        let (status, st) = AsyncStream.makeStream(of: SourceStatus.self)
        st.yield(.running)
        // observe the player; map item changes → ev.yield(.trackChanged(...)); state changes → .rateChanged; a Timer/Task → .position once per second
        return (events, status)
    }
    public func stop() async { /* cancel observers, finish both continuations */ }
}
```

## 4. Module-by-module notes
| Target | iOS-relevant details |
|---|---|
| `Tracker` | Pure Swift/Foundation. Nothing to change. `LogReplay` replays **adapter-format** JSONL only (see §8 for recording iOS sessions) |
| `ISRCResolver` | CryptoKit + system SQLite: fine. `ISRCResolver.fromEnvironment` and `DeveloperTokenGenerator` are CLI paths (use `NativeAuthorizer`). **Path helper uses `NSHomeDirectory() + "/Library/Application Support/melodiniq"`** (`ISRCResolver.swift`): pass an explicit `cachePath`/support directory on iOS |
| `MusicUser` | `AppleMusicUserAPI`, `LibraryIndex`, token stores. `KeychainUserTokenStore` is generic-password based: see Keychain notes in §7. `LocalAuthServer` (`NWListener`) is the CLI's web sign-in and **must not be used on iOS** (it compiles, but native MusicKit replaces it) |
| `MusicKitBridge` | `MusicKitTransport` and `NativeAppleMusic` use `MusicDataRequest` / `MusicAuthorization`, which exist on iOS 15+; behaviour on iOS is **UNKNOWN until tested** |
| `Pipeline` | SQLite queue (`SQLiteDB`), resolver, `ListenBrainzSubmitter` (URLSession). Portable. Queue survives restarts, which matters more on iOS where the process is killed often |
| `MelodiniqStrings` | Portable. `Strings.defaultOverrideURL` uses `NSHomeDirectory()`: harmless on iOS (the override file simply won't exist); don't rely on hand-edited overrides there |
| `MelodiniqCore` | `MelodiniqEngine`, `EngineModel`, `AppSettings`, `SettingsConfiguration`, `AppleMusicAccess`. **`EnvironmentConfiguration.defaultSupportDirectory()` uses `NSHomeDirectory()`**: the app should always pass its own `supportDirectory` (e.g. from `FileManager.urls(for: .applicationSupportDirectory…)`) |
| `MelodiniqUI` | See §6. One platform branch exists: `PlatformImage` (`NSImage`/`UIImage`) in `NowPlayingCard.swift`, and a guarded `NSPasteboard`/`UIPasteboard` in `HistoryView.swift` |

## 5. Building the iOS app target
1. Add an iOS application target to `App/project.yml` (XcodeGen), `platform: iOS`, deployment target 18.0, depending on the same package products the macOS target uses
   (`MelodiniqCore`, `MelodiniqUI`, `MelodiniqStrings`, `MusicKitBridge`, `Tracker`, `ISRCResolver`, `MusicUser`, `Pipeline`), **not** `AdapterSource`. Keep signing values in the untracked `App/Local.xcconfig`.
2. **Bundle ID / App ID (decision for the owner):** the MusicKit **App Service** must be enabled on the iOS identifier (portal → Identifiers → App Services → MusicKit; it can take minutes to propagate).
   Whether iOS shares the macOS identifier (universal purchase) or gets its own is an owner decision; the current identifier is in the untracked `App/Local.xcconfig`.
3. **Info.plist keys:** `NSAppleMusicUsageDescription` (needed for the MusicKit authorization prompt) and, for servers on a local network, `NSLocalNetworkUsageDescription`.
   For plain-http servers (Tailscale/LAN) an ATS exception is required; the macOS app uses `NSAllowsArbitraryLoads` with in-code enforcement (HTTPS unless the user allows that exact host): see `App/project.yml`. App Store review of such an exception needs a justification.
4. **Factor the controller.** `App/Sources/AppController.swift` mixes portable logic (setup status, engine restart on settings change with debounce, `connectAppleMusic`, `saveListenBrainzToken`, `testServer`, local-network detection)
   with macOS-only pieces (`NSApp.activate`, `NSWindow` onboarding, `SMAppService` launch-at-login, the probe flags). Move the portable part into a shared type (new file in `MelodiniqCore`, or a shared `App/Shared/` folder compiled into both targets) and keep thin platform shims. It implements `AccountsActions`, which the shared UI already consumes.
5. Settings/secrets: reuse `AppSettings`, `Secrets.keychain(prefix: Bundle.main.bundleIdentifier!)`, `SettingsConfiguration.make`. Do **not** reintroduce a developer-key or dry-run option (decisions 11 and 13).
6. Strings: add user-facing text to `Localizable.strings` + `Str.swift` like everywhere else (hard rule 4).

## 6. UI adaptation (what is Mac-shaped)
| View | Reuse? | iOS notes |
|---|---|---|
| `NowPlayingCard`, `ScrobbleProgressBar`, `ArtworkView`, `StatusIcon`, `Badge`, `RecentRow` | **Yes, as building blocks** | Pure SwiftUI; artwork decoding is cached |
| `MenuBarContent` (popover, fixed 340 pt width, shortcut glyphs `⌘Y` etc.) | **Redesign** | On iOS this becomes the main screen (now playing + recent). Drop shortcut hints; the footer actions become navigation |
| `HistoryView` | **Redesign** | Uses `Table` (multi-column). LIKELY (verify): on iPhone (compact width) a `Table` collapses to its first column; use a `List` with `RecentRow`-like rows and a filter control. Mac-only: fixed min size, `contextMenu(forSelectionType:)` |
| `SettingsView` | **Adapt** | `TabView` with a fixed 540 pt frame is a Mac settings window; on iOS use a `Form`/`NavigationStack` with the same `GeneralSettings`/`AccountsSettings` sections (they are plain grouped `Form`s) |
| `AccountSections` (`AppleMusicSection`, `ServerSection`) | **Yes** | Uses `LabeledContent`, `SecureField`, `.textSelection`; check keyboard/URL field behaviour on iOS |
| `OnboardingView` | **Adapt** | Fixed 520×520; make it a full-screen flow |
| `FilterTabs` was removed; History uses the native segmented `Picker` | n/a | The "em-space padded labels" trick is Mac glass-toolbar specific |
Everything reads state from `EngineModel` and acts through `AccountsActions`; build iOS screens against those and the sample data in `PreviewData` / `MockAccounts`.
`ui-preview` is a **macOS** tool (AppKit hosting); for iOS use SwiftUI previews or simulator screenshots. Do not claim an iOS layout works from the macOS harness.

## 7. iOS platform questions (VERIFY, do not assume)
### 7.1 Observing playback: what the evidence says (desk research 2026-10-07; details and links in FINDINGS.md "iOS scrobbling")
The macOS source works because a private-API workaround exposes what Music.app plays. iOS has no equivalent. **No public API delivers Music.app track changes to a suspended app** (Apple DTS; several forum threads). Every reliable iOS scrobbler is built from the signals below.

| Signal | Identity | Timing | Coverage | Status |
|---|---|---|---|---|
| `MPMusicPlayerController.systemMusicPlayer` (notifications + polling `nowPlayingItem`, `currentPlaybackTime`, `playbackState`) | `playbackStoreID`: LIKELY the catalog ID for Apple Music items; nil `nowPlayingItem` for home sharing | Real, but **only while our process runs** | Plays from Music.app, Siri, lock screen, CarPlay on this phone | Notifications stopping when suspended: REPORTED (forums, Apple DTS replies). Exactness of `playbackStoreID` for library-view plays: UNKNOWN |
| MusicKit `SystemMusicPlayer` | `currentEntry` only (no queue) | Same | Same | REPORTED (Apple engineer on the forums) |
| Library `MPMediaItem.playCount` / `lastPlayedDate` diffs | persistent ID → `LibraryIndex` | Only the *last* play's time; earlier repeats untimed | Library items only; counts reported to lag or stay nil for streams | REPORTED limits (vendor FAQ, forums) |
| `/v1/me/recent/played/tracks` | Exact catalog ID (+ ISRC for `songs`) | **None** | Repeats collapsed; depth now UNKNOWN (50 in 2021, ~160–200 in 2026 reports); some playback surfaces silently missing on some accounts since Aug 2026 | VERIFIED by our probe: no timestamp key, `limit` 10, paged by `offset`. REPORTED (forums): depth, per-surface gaps |
| Apple privacy export (Play Activity CSV) | **No track ID/ISRC** | Exact per-play times, duration, end reason, repeat flag | Everything; manual, ~7 days late | CHECKED (published column list) |
| App's own player (`ApplicationMusicPlayer`) | Exact | Exact; stays alive legitimately (it is playing audio) | Only plays started in *our* app | LIKELY |

**Conclusion.** Exact timing plus exact identity together is available only from the system player, and only while our process is alive.
- The open-source scrobbler memor keeps itself alive with the `audio` background mode and a perpetual silent `AVAudioEngine` mixed with other audio (CHECKED by reading its source). It restarts the engine after interruptions, media-services resets and route changes.
- Marvis Pro LIKELY combines live observation kept alive during playback with a "bulk scrobble" catch-up that synthesises timestamps. Its keep-alive mechanism is UNKNOWN.
- **App Review rejects silent keep-alive (guideline 2.5.4).** Whether we use it depends on how the iOS app is distributed (§7.2).

### 7.2 Recommended design and the owner decision it depends on
**Layer 1 — live (exact).** `SystemPlayerSource`: poll `systemMusicPlayer` at 1 Hz while alive, plus notifications.
- Emits the §3 contract: `catalogID` from `playbackStoreID` only once verified exact, otherwise `libraryID` = persistent ID.
- Detects repeat-one by a **position wrap on the same item**, since notifications reportedly do not fire for repeats (Marvis developer, 2021).
- Every listen it produces has real `listened_at` and real play time, as on macOS.

**Layer 2 — catch-up (reconstructed).** Runs at launch, on `BGAppRefreshTask`, and on a Shortcuts "Music is opened/closed" automation that calls an App Intent.
- Diffs library play counts and reads recently-played.
- Produces **candidate** listens with an `estimated` timing flag, deduplicated against layer 1.
- Candidates follow a policy like bijou.fm's "trusted sources": auto-submit only what is corroborated, hold the rest for review. This matches "never guessed" (hard rule 2).
- **Needs:** a new listen provenance (live / reconstructed) in the queue and the UI. The tracker stays pure; reconstruction lives beside it, not inside it.

**Layer 3 — the Mac** (§7.6).

**Owner decision (open): how is the iOS app distributed?**
- *Personal / ad-hoc / TestFlight-internal builds* can ship the silent-audio keep-alive. That gives near-macOS accuracy while the app is not force-quit, at a battery cost.
- *App Store* builds cannot. They get layer 1 only while the app is open or recently backgrounded, plus layers 2–3.
- Options: build both flavours from one target with a compile flag (as koan does), or offer our own player (`ApplicationMusicPlayer`) as the honest App Store way to stay alive.
- **Counter-evidence:** Scrobblie ships on the App Store with an "Always-On Detection" mode (FINDINGS.md), so some keep-alive does pass review.
  - LIKELY reason: it has a genuine background-audio feature (microphone song recognition) that justifies the mode. Unverified.
  - Its battery drain is LIKELY from staying alive while **idle**.
  - Its off setting stays alive only during playback and catches up afterwards.

**Battery policy for the keep-alive (proposed).**
- Keep alive only while Music plays; stop after a few minutes of pause. The audio hardware is already on during playback, so the marginal cost is LIKELY small.
- After the stop, rely on catch-up plus a cheap re-arm path: app opened, the Music-opened automation, background refresh.
- Expose "always on" as an opt-in for users who accept the drain.
- While alive:
  - prefer notifications over a tight poll;
  - sample position every few seconds, still under the tracker's 10 s gap rule;
  - update any Live Activity sparingly.

**Unknowns to settle on a device first:**
1. Can a keep-alive audio session be (re)started from the background, e.g. from the App Intent? If not, the user must open the app after a force-quit or reboot.
2. Is `playbackStoreID` exact for library-view plays?
3. Do notifications or polling see repeat-one?
4. What is the battery cost per hour?
5. Does the keep-alive survive a phone call or Siri?

Anything involving background modes, BGTaskScheduler or audio sessions needs a device test; never infer it from the simulator.

### 7.3 Credentials and storage
- **Keychain accessibility (LIKELY a real bug if untreated):** `KeychainUserTokenStore.save` does not set `kSecAttrAccessible`. On iOS the default for generic-password items is *when unlocked*, so a background wake with the device locked
  would fail to read the server token. If background submission is in scope, store with `kSecAttrAccessibleAfterFirstUnlock` (iOS-only parameter; keep macOS behaviour intact) and add a test that does not touch the real Keychain.
  The macOS prompt problem (hard rule 3) does not exist on iOS, but the rules about one read per process and `exists()` still reduce work.
- **SQLite / files:** `pipeline.sqlite` and `library-index.json` live in Application Support. LIKELY: default file protection allows reads after first unlock; verify, because a locked-device background wake must be able to open the queue.
- **Storefront** comes from `NativeAppleMusic.storefront()` (`MusicDataRequest.currentCountryCode`); `AppleMusicAccess` falls back to `us`.

### 7.4 Networking
- Local-network servers need the Local Network permission (usage string above) and, for plain http, an ATS exception. Both were hit on macOS: error -1009 with `unsatisfied (Local network prohibited)` in the system log when the usage string was missing.
- Tailscale/plain-http allowance is per exact host (`MELODINIQ_LB_ALLOW_HTTP_HOST` in the CLI, a toggle in the app); keep that model.

### 7.5 MusicKit on iOS
- **UNKNOWN:** whether token vending works the same way. On macOS the first attempt failed with `.developerTokenRequestFailed` until the App Service had propagated, then worked with no profile/entitlements.
  *LIKELY:* the iOS Simulator cannot authorize MusicKit; plan on a real device. Write an iOS equivalent of `scripts/probe-musickit.sh` (authorization → catalog lookup → library → recently played) as the first thing you build.

### 7.6 Working in tandem with the macOS app
The full design is in **[CROSS_DEVICE.md](CROSS_DEVICE.md)**: listen identity, catch-up, coverage windows and an iCloud (CloudKit) record shared by both apps.
**The Mac cannot be assumed to be on**; it is more often off or asleep while the iPhone plays. So the iPhone captures, resolves and submits on its own, and the Mac helps when awake.
Considered and kept out of the design:
- **Rejected:** a custom-metadata side channel.
  - iOS cannot write track metadata (`MPMediaItem` is get-only); only playlists are writable.
  - MusicKit library writes are unavailable on macOS.
  - Playlist membership carries no times and syncs slowly.
  - Synced play counts reaching the Mac are reported unreliable for years.
- **Optional backfill:** an importer for Apple's privacy export (Play Activity CSV) could re-time and count repeats for listens *already identified exactly*.
  - The export has no track IDs, so any join is by metadata. Owner call under rule 2; default off.

### 7.7 Repeats on iOS: guarantees, limits, acceptance (owner priority, 2026-10-07)
**Goal:** every repeat that Melodiniq can observe becomes its own listen, exactly as on macOS (scenarios 5, 6, 9).

What can be guaranteed:
- **While the process is alive** the tracker sees the same events as on the Mac. A repeat is a new listen if the item changes (`.repeatLoop`/`.newItem`) or the position wraps (tail 5 s to head 3 s fallback). Seeks never start a listen.
- Repeat-one and repeat-all both depend on position wrap if the system player reports no item change (REPORTED: repeat-one posts no notification). `MPMusicPlayerController.repeatMode` is probably readable (LIKELY); read it only as a hint, never as a reason to count a listen.

What cannot be guaranteed:
- **While suspended** nothing is observed. Catch-up can only infer a repeat count from the library play-count delta (one count per library item; last play timed). Recently-played collapses repeats. These listens are `reconstructed`, `timing: estimated`, and carry the `melodiniq_*` keys.
- Library-view plays may not expose a catalog ID (device spike question 2).

Policy (owner decision pending detail): unobserved repeats are submitted only as flagged estimates, never as `live`; a setting can turn reconstructed repeats off.

Acceptance before iOS repeats are called done:
1. A `PlaybackEvent` recorder on the device writes raw system-player events to a fixture.
2. Device spike scenarios mirroring macOS 5, 6 and 9 (repeat-one, repeat-all single track, same track queued twice), each foreground and briefly backgrounded.
3. Replay fixtures through the unchanged `PlaybackTracker`; counts must equal what was played, by ear.
4. Suspended-app repeat: verify catch-up yields the right count, flagged estimated, with no live duplicate.

## 8. Testing and fixtures
- `swift test` runs on the **macOS host** and covers all portable logic; keep it green. It cannot exercise iOS APIs.
- The replay fixtures are **adapter-format** logs. An iOS source emits `PlaybackEvent`s directly, so its recorded sessions need a **new fixture format**: make `PlaybackEvent` (and `TrackInfo`, already `Codable`) round-trippable, add a recorder in the iOS source (debug flag),
  a replay helper beside `LogReplay`, and commit anonymised sessions for each scenario in FINDINGS.md (repeat-one, seek, pause/resume, skip, same song queued twice, library vs catalog plays). Fixtures with real listening data belong only in private repos.
- Any behaviour you cannot test in CI (background wakes, Keychain access while locked, permission prompts) needs a documented manual procedure and an entry in FINDINGS.md.

## 9. Suggested order of work
**Mac first (decided 2026-10-07):** listen identity, catch-up and iCloud sync are built and verified on the Mac before the iOS app ([CROSS_DEVICE.md §5](CROSS_DEVICE.md#5-order-of-work-mac-first-decided-2026-10-07)).
Steps 1–2 below can run early in parallel, because their answers shape the shared listen record. Steps 3–6 come after that work.
1. **Spike the signed iOS build with MusicKit** (probe above). Outcome: tokens vend or not, and on which identifier.
2. **Spike playback observation** (§7.1): a throwaway logger in the style of `spike-logger` that records raw player state/notifications to JSONL for each scenario, with and without the silent keep-alive. Answer the §7.2 unknowns. Decide the source from evidence. In parallel, measure recently-played latency and depth from the Mac (`melodiniq-probe --watch`).
3. Implement the `PlaybackSource`, with the contract in §3, plus the event recorder/replay (§8) and tests from recorded sessions.
4. Factor the controller (§5.4) and build the iOS shell around `EngineModel`; adapt screens (§6).
5. Decide background behaviour with the owner (§7.2) and implement it; then Keychain accessibility and file-protection checks (§7.3).
6. Device test the whole path: play → threshold → queued → resolved (catalog-context and library-view) → submitted; kill the app mid-queue and relaunch.

## 10. Other editions on the same seam
A **Mac App Store** build can't use the macOS helper (private-API workaround, needs a non-sandboxed app). It would need its own public-API `PlaybackSource` for the Mac and is expected to be less accurate (no loop counter). Unbuilt; see [ARCHITECTURE.md](ARCHITECTURE.md#distribution-constraints-decided-partly-verified).

## 11. Rules that bite on iOS in particular
- No developer key or token in the app; MusicKit supplies credentials (rule 1). No catalog text search; no guessed `catalogID` (rule 2).
- No user-facing literals in code (rule 4). Verify UI by actually running/capturing it, not from a different platform's harness (rule 5).
- The tracker stays pure and clock-free (rule 6); platform differences belong in the source and the app shell, never in `Tracker`/`Pipeline`.
- Disclose changes to the owner's accounts and devices (rule 9): new App IDs, capabilities, certificates, provisioning profiles.

## 12. A Windows edition (contemplated 2026-10-25; **dropped the same day, decision 30**)
**Status: not being pursued.** The owner's Windows listening is scrobbled by their own Apple Music web-app wrapper; Melodiniq treats it as another scrobbler on the account (CROSS_DEVICE §9.5). Kept as a record of what was learned. Labels as at the top of this file. The research brief [WINDOWS_RESEARCH_BRIEF.md](WINDOWS_RESEARCH_BRIEF.md) is not to be run. The owner was considering Windows. The sections below say what carries over and what would stop it. Nothing here has been prototyped.

**What carries over by design:** the seams are platform-neutral: `PlaybackSource`, `PlaybackEvent`, the pure `PlaybackTracker`, `TrackResolving`, `Submitter`, `HTTPTransport`, `UserTokenStore`, `RequestAuthorizer`, and (planned) the sync store protocol (CROSS_DEVICE.md §9.3). A Windows edition would be a new source, a new shell and new implementations of those seams.

**Apple-only code inside the "portable" targets (a debt to pay before any non-Apple build; VERIFIED by grep 2026-10-25):**
| Where | What | Windows replacement |
|---|---|---|
| `ISRCResolver`, `Pipeline` | `import SQLite3` (the SQLite module Apple ships) | vendor the SQLite amalgamation |
| `ISRCResolver`, `Pipeline` | `import CryptoKit` (JWT signing; the catch-up UUID hash) | a small local SHA-256 / ES256, or swift-crypto (the repo has a no-third-party rule) |
| `MusicUser` | `import Security` (Keychain), `import Network` | Windows Credential Manager |
| `MelodiniqCore`, `MelodiniqStrings` | `import os` (`Logger`) | a logging shim |
| UI | SwiftUI, `MenuBarExtra`, `SMAppService` | **no SwiftUI on Windows**: a different UI layer (WinUI, or a cross-platform toolkit) over the shared core |
Swift itself: an official Windows toolchain with Foundation has existed since 2020 (REPORTED, forum and press posts of that era); whether SwiftPM, `swift test` and this package build cleanly there today is UNKNOWN (a current check is needed; the search for it returned only old posts). The alternative is rewriting the core in another language, which gives up the tested tracker and pipeline.

**Hard problems (each could stop the edition or change a hard rule):**
1. **Apple Music access without native MusicKit.** Apple's Music API needs a *developer token*, an ES256 JWT signed with a MusicKit `.p8` key (CHECKED, Apple docs), plus a *Music User Token* from a browser-style `authorize()` flow (MusicKit JS; REPORTED: expires after about six months, no automatic renewal). **Hard rule 1 forbids shipping, storing or asking for that key in an app.** A Windows app would therefore need a developer-token service the owner runs (cost, abuse and uptime to manage), or rule 1 would need an explicit exception. **Owner decision needed; this is the biggest question.**
2. **An exact catalog ID for what is playing (hard rule 2).** The Apple Music app for Windows is still labelled a Preview and gained Windows media controls in 2023 (REPORTED, 9to5Mac). Windows exposes now-playing through the System Media Transport Controls, whose documented music properties are title, artist, album artist, album, track number and genres: **no track ID** (CHECKED, Microsoft docs). Whether the Apple Music app publishes any identifier somewhere else is UNKNOWN and needs a runtime inspection of its SMTC session. Without an ID, plays can only be resolved by exact-field lookup in the user's own library (`LibraryIndex`, refuse if ambiguous), so streamed plays outside the library would fall under the *submit-unmatched* setting. This is the same limitation as a Mac App Store edition (§10).
3. **Reading Apple's iCloud data.** CloudKit's native API and `CKSyncEngine` are Apple-only. CloudKit Web Services can reach the private database, but only with a user *web auth token* obtained through an Apple ID browser sign-in; the server-to-server key reaches the public database only (REPORTED, Apple developer forum threads). Developers report unresolved "private db access disabled" and HTTP 421 failures even after a successful sign-in (REPORTED). Whether it works reliably for this container is UNKNOWN and would need a spike. Hence the backend-neutral guardrail in CROSS_DEVICE.md.
4. **Background behaviour is easier, not harder.** A Windows app can run as a tray program like the Mac menu-bar app, so live capture should be continuous and catch-up much less necessary. It would be one more device in the sync, with its own device ID.

**What would settle it (cheapest first):** (a) inspect the Apple Music for Windows SMTC session while it plays (does anything identify the song?); (b) check that `swift build && swift test` pass on the current Windows toolchain for `Tracker` alone; (c) decide the developer-token question; (d) a CloudKit Web Services read of the private zone from a non-Apple client.

Sources used for the labels above: [CloudKit web auth token (Apple forums)](https://developer.apple.com/forums/thread/84754), [Sign in with Apple to CloudKit requests](https://developer.apple.com/forums/thread/119159), [CloudKit Web Services setup (archive)](https://developer.apple.com/library/content/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/SettingUpWebServices.html), [Apple Music for Windows media controls (9to5Mac)](https://9to5mac.com/2023/04/25/apple-music-windows-media-keys-lyrics-more/), [MusicDisplayProperties (Microsoft)](https://learn.microsoft.com/hi-in/uwp/api/windows.media.musicdisplayproperties?view=winrt-26100), [Generating developer tokens (Apple)](https://developer.apple.com/documentation/applemusicapi/generating-developer-tokens.md), [MusicKit JS user token issues (Apple forums)](https://developer.apple.com/forums/thread/703942), [Swift on Windows status (Swift forums)](https://forums.swift.org/t/swift-on-windows-status/15024).

