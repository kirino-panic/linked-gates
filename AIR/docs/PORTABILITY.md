# Cross-platform portability (macOS → iOS, and other editions)

**Audience:** an agent (or person) building the iOS app. Read [AGENTS.md](../AGENTS.md) first; its hard rules apply to every platform.
**Honesty convention used below:** **VERIFIED** = checked in this repo on a real build or by compiling; **LIKELY** = general platform knowledge not yet tested here;
**UNKNOWN** = a question you must answer by experiment. Do not promote a LIKELY or UNKNOWN to a fact without testing it, and record results in [FINDINGS.md](../FINDINGS.md).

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
### 7.1 Observing playback: the central unknown
The macOS source works because a private-API workaround exposes what Music.app plays. iOS has no equivalent and apps are sandboxed. Candidate public sources to **evaluate by experiment**:
- **MusicKit's `SystemMusicPlayer`** (state, queue's current entry) and/or **`MPMusicPlayerController.systemMusicPlayer`** (`nowPlayingItem`, `playbackState`, `currentPlaybackTime`, playback notifications).
  *LIKELY:* the latter exposes a store identifier for streamed items (`MPMediaItem.playbackStoreID`) that may be the catalog song ID; *UNKNOWN:* whether it is exact for every kind of item, and whether it works for songs played from the Library view.
- **Library play counts / last-played dates** (`MPMediaLibrary`, `MPMediaItem.lastPlayedDate`/`playCount`) for after-the-fact detection. *LIKELY* only covers library items and gives no real-time play time.
- **The app's own player** (`ApplicationMusicPlayer`): full control and exact IDs, but only scrobbles what *this* app plays, not Music.app.
For each candidate, record: what identity you get (catalog ID? persistent ID?), whether position/rate are available, whether repeat-one and seek can be told apart, and what happens with the app in the background. Write the answers into FINDINGS.md before building on one.

### 7.2 Background execution (UNKNOWN, likely the hardest constraint)
- iOS suspends apps shortly after they leave the foreground. The engine's tick loop, the process loop and the source heartbeat will not run while suspended; per the heartbeat contract, un-observed time is **not credited**.
- Decide and document the product behaviour (foreground-only? Background App Refresh reconciliation? only the app's own player?). The persistent queue already makes *submission* resilient; *observation* is what is limited.
- Anything involving background modes, BGTaskScheduler, or audio background mode needs a device test; do not infer from the simulator.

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

## 8. Testing and fixtures
- `swift test` runs on the **macOS host** and covers all portable logic; keep it green. It cannot exercise iOS APIs.
- The replay fixtures are **adapter-format** logs. An iOS source emits `PlaybackEvent`s directly, so its recorded sessions need a **new fixture format**: make `PlaybackEvent` (and `TrackInfo`, already `Codable`) round-trippable, add a recorder in the iOS source (debug flag),
  a replay helper beside `LogReplay`, and commit anonymised sessions for each scenario in FINDINGS.md (repeat-one, seek, pause/resume, skip, same song queued twice, library vs catalog plays). Fixtures with real listening data belong only in private repos.
- Any behaviour you cannot test in CI (background wakes, Keychain access while locked, permission prompts) needs a documented manual procedure and an entry in FINDINGS.md.

## 9. Suggested order of work
1. **Spike the signed iOS build with MusicKit** (probe above). Outcome: tokens vend or not, and on which identifier.
2. **Spike playback observation** (§7.1): a throwaway logger in the style of `spike-logger` that records raw player state/notifications to JSONL for each scenario. Decide the source from evidence.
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
