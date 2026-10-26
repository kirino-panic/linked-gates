# Melodiniq: guide for AI agents (and humans in a hurry)

Melodiniq scrobbles **Apple Music playback on macOS** to a **ListenBrainz-compatible server**, with an **exact catalog ID and ISRC** on every
scrobble. It has a menu-bar app (SwiftUI, macOS 15+) and an iPhone app (iOS 18+) built on the same portable Swift package.

- Human overview: [README.md](README.md) · Architecture: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) · Workflow: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)
- iOS / cross-platform work: [docs/PORTABILITY.md](docs/PORTABILITY.md) · Multi-device plan (listen identity, catch-up, iCloud sync on hold): [docs/CROSS_DEVICE.md](docs/CROSS_DEVICE.md)
- UI conventions and verification evidence: [docs/UI_REVIEW.md](docs/UI_REVIEW.md)
- Why things are the way they are: [docs/DECISIONS.md](docs/DECISIONS.md) · Raw evidence and experiment log: [FINDINGS.md](FINDINGS.md)

## The one-paragraph model
The **scrobbler is the source of truth for what happened and when** (real play time, repeats, skips, pauses). The **Apple Music API only enriches
what the track is** (catalog ID, ISRC). Nothing from the API decides whether a listen occurred, with one **owner-approved exception**: flagged *catch-up* (reconstructed) listens, which are never presented as exact ([docs/CROSS_DEVICE.md](docs/CROSS_DEVICE.md)). A *source* turns Music.app activity into
`PlaybackEvent`s; a pure *tracker* decides when a listen happened; a persistent *pipeline* enriches it and submits it. Listens are queued with their
real `listened_at`, so outages and slow lookups lose nothing.

## Built, and still planned (cross-device)
The full status table and order of work is [docs/CROSS_DEVICE.md](docs/CROSS_DEVICE.md) §5. In short:
- **Listen identity (built, in both apps):** every queued listen has a `uuid`, origin device, provenance (`live`/`reconstructed`) and timing (`exact`/`estimated`); submitted listens carry `melodiniq_*` keys in `additional_info`.
- **iPhone app (built, development build on the owner's iPhone):** target `MelodiniqPhone` (`App/iOS`), `SystemPlayerSource` + `SystemPlayerNormalizer` (tested on real device sessions), foreground only. Shared controller logic is `AppCore`.
- **Catch-up (built, iPhone only, off by default):** `Pipeline/CatchUp.swift` turns play-count diffs into flagged `reconstructed`/`estimated` listens; the engine runs it when the setting is on and a provider exists (`MediaLibraryPlayCounts`, iOS only; the Mac has none).
- **Other-scrobblers check (built, on by default, catch-up listens only):** `Pipeline/OtherScrobblers.swift` reads the ListenBrainz account back and drops a catch-up listen another scrobbler already sent; it fails closed (waits or holds). [docs/CROSS_DEVICE.md](docs/CROSS_DEVICE.md) §9.5, decisions 31–32.

**On hold:** **CloudKit sync (decision 33, 2026-10-26).** Its design is [docs/CROSS_DEVICE.md](docs/CROSS_DEVICE.md) §9; all its code (sync seam, CloudKit probe) is on the `cloudkit` branch, not `main`. Don't build CloudKit features on `main`; §5 there lists what would bring it back. If it resumes, keep CloudKit types inside the CloudKit store implementation (the `ListenSyncStore` protocol is what makes the merge logic testable).
**Still planned:** the iOS keep-alive/distribution decision. Catch-up on by default is not planned while CloudKit is on hold. **No Windows edition** (decision 30). Dedup matches on IDs and time (ISRC, catalog ID), **never on title/artist**: transformers downstream rewrite text.
Read [docs/CROSS_DEVICE.md](docs/CROSS_DEVICE.md) and [docs/PORTABILITY.md](docs/PORTABILITY.md) before changing the queue schema, `ListenRecord`, or `PlaybackEvent`.

Two rules that follow from the evidence (FINDINGS.md):
- An **estimated time must never be submitted or shown as exact**.
- **Library play counts sync between devices (eventually).** Do not enable catch-up on two devices while CloudKit is on hold (or before another way to share each device's listens exists), or each will reconstruct the other's plays.

## Hard rules (each one cost something to learn)
1. **Never ship, store or ask for an Apple developer key/token in the app.** Apple Music access in the app is native MusicKit only
   (`MusicKitBridge`); Apple supplies the credentials. The `.p8`/JWT path (`JWTAuthorizer`, `melodiniq-auth`, `EnvironmentConfiguration`) exists for the **CLI only**.
2. **No catalog text search to find ISRCs.** The owner does not trust fuzzy matching. Catalog-context plays carry the exact catalog ID; library-view plays
   are resolved by `LibraryIndex` (exact-field lookup inside the user's own library, refuse if ambiguous); history is only a tiebreaker. Unresolvable
   listens follow the *submit-unmatched* setting; they are never guessed.
3. **Keychain: never read secret data just to check presence.** Use `UserTokenStore.exists()` (attribute-only, never prompts). Read each secret at most
   once per process (`CachedUserTokenStore`). The app uses its **own** items under its bundle-ID namespace; the CLI uses `com.melodiniq.*`. Reading an item
   another binary created makes macOS demand the login password, and rebuilt/differently-signed builds are "other binaries" (this produced 40 prompts once).
4. **No user-facing string literals in code.** Text lives in `Sources/MelodiniqStrings/Resources/en.lproj/Localizable.strings` with typed keys in `Str.swift`
   (a test enforces the two stay in sync). The owner hand-edits wording in that file. Tests must never hard-code wording.
5. **Window and toolbar visuals must be verified on the REAL window**, not the `ui-preview` harness (it cannot render the macOS 26+ glass toolbar).
   See "Verification" below.
6. **The tracker is pure.** It takes events with their own timestamps; it never reads the wall clock. Heartbeat ticks come from the source.
7. **The app has no dry-run mode and no developer-key UI** (removed on purpose). With no server configured, listens queue and are sent when one is added.
8. **The playback helper is a private-API workaround** (see below). Keep everything adapter-specific behind `PlaybackSource` / `AdapterNormalizer`.
9. **Disclose anything that changes the owner's machine or accounts**: certificates, App ID services, Keychain items, `defaults delete`, installed tools.
   Never ask for passwords/tokens in chat; have the owner run credential commands in their own terminal.
10. **Do not commit secrets or personal data.** Ignored on purpose: `App/Local.xcconfig` (bundle ID/team), `build/`, `logs/`, `vendor/`, `*.p8`, `.env`, `ui-snapshots/`.
    Note `Tests/TrackerTests/Fixtures/*.jsonl` are **real listening sessions** (titles, artists, local library IDs); fine while private, scrub before going public.

## Repo map (SwiftPM targets, `Sources/<name>`)
| Target | Role | Platforms |
|---|---|---|
| `Tracker` | `TrackInfo`, `PlaybackEvent`, `AdapterNormalizer` (adapter JSON → events), `PlaybackTracker` (events → `playingNow` / `listen`), `SystemPlayerNormalizer` + `PlayerSnapshotLog` (iOS snapshots → events, recorder format), `ScrobbleEngine` (normalizer+tracker, used by replay), `LogReplay`, `ListenBrainzPayload` | portable |
| `ISRCResolver` | `ISRCResolver` (catalog ID → ISRC, SQLite cache), `RequestAuthorizer` (`JWTAuthorizer` / `NativeAuthorizer`), `DeveloperTokenGenerator` (CLI), `HTTPTransport` | portable |
| `MusicUser` | `AppleMusicUserAPI` (`/v1/me/...`, paging, retry), `LibraryIndex`, Keychain token stores, web sign-in server (CLI) | portable |
| `MusicKitBridge` | `MusicKitTransport` (an `HTTPTransport` over `MusicDataRequest`), `NativeAppleMusic` | Apple platforms |
| `Pipeline` | persistent queue (SQLite) with listen identity, `ListenResolver`, `MatchCache`, `ScrobblePipeline`, `CatchUp` (play-count diffs → flagged reconstructed listens), `ListenBrainzSubmitter` (also `recentListens` for read-back), providers | portable |
| `MelodiniqStrings` | `Strings`, `Str` | portable |
| `MelodiniqCore` | `PlaybackSource` protocol, `MelodiniqEngine` (actor), `EngineModel` (`@Observable`), `AppCore` (shared app controller), `AppSettings`, `SettingsConfiguration`, `EnvironmentConfiguration` | portable |
| `AdapterSource` | the macOS `PlaybackSource`: runs the helper process, heartbeat, restart | macOS only |
| `SystemPlayerSource` | the iOS `PlaybackSource` + `MediaLibraryPlayCounts`: reads the system Music player into `PlayerSnapshot`s for `SystemPlayerNormalizer` (in `Tracker`); foreground only | iOS only |
| `MelodiniqUI` | SwiftUI screens (Mac popover, history, settings, onboarding; iPhone tabs in `PhoneScreens.swift`, settings in `PhoneSettings.swift`), preview data | portable |
| executables | `melodiniq-live` (CLI driver), `melodiniq-auth`, `melodiniq-probe`, `resolve-isrc`, `dry-run`, `ui-preview` (screen renders), `spike-logger` (evidence logger) | macOS |

The Xcode project lives in `App/` (generated from `App/project.yml` with XcodeGen; the `.xcodeproj` is not committed) with two thin shells: `Melodiniq` (macOS, `App/Sources`,
`AppController`) and `MelodiniqPhone` (iPhone, `App/iOS`, `PhoneController`). Both wrap `AppCore`, which wires settings/Keychain/engine and implements `AccountsActions`.
`Tools/` holds throwaway probes whose questions are answered (`IOSPlaybackSpike`; `CloudKitProbe` is on the `cloudkit` branch); keep them for re-checks, don't build on them.

## Commands
```bash
swift build && swift test                       # package + all tests (should be green; keep it green)
swift run ui-preview ui-snapshots                # render every screen to PNG (light+dark) from sample data
swift run melodiniq-live [--live]                # CLI scrobbler (dry-run printer unless --live); needs MELODINIQ_* env
./scripts/fetch-adapter.sh && ./scripts/build-adapter.sh   # once: playback helper (vendor/ + build/adapter/)
cd App && xcodegen generate && xcodebuild -project Melodiniq.xcodeproj -scheme Melodiniq -configuration Debug \
  -derivedDataPath ../build/xcode -allowProvisioningUpdates build
scripts/probe-musickit.sh                        # signed-build check: MusicKit auth + catalog/library/history + helper
scripts/release.sh                               # Developer ID export, notarize, staple, DMG
scripts/ios-app.sh [record|pull]                 # build/install/launch the iPhone app (target MelodiniqPhone) on the connected iPhone
xcodebuild -project App/Melodiniq.xcodeproj -scheme MelodiniqPhone -destination 'generic/platform=iOS Simulator' build   # iPhone app for the Simulator
scripts/spike-ios.sh [pull]                      # build/install the iOS device spike on the connected iPhone; `pull` copies its logs to logs/ios-spike/
```
Full setup (signing values, MusicKit service, notarization profile): [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Verification: what "done" means here
- `swift test` passes. New behaviour has a test; **regressions get a test written first and watched failing** (the duplicate-submission and Keychain bugs both did).
- Replayable evidence beats reasoning: real adapter logs live in `Tests/TrackerTests/Fixtures` and drive the tracker tests. Record new scenarios with
  `spike-logger` or `melodiniq-live` (it records `logs/*-live.jsonl`).
- UI: render with `ui-preview` for content/states, then **capture the real window** for chrome and sizing: launch `Melodiniq --open-history` or
  `--open-settings` (dev flags), find its CGWindowID (`CGWindowListCopyWindowInfo`), `screencapture -x -o -l <id>`, and read the image. Activate the app
  first or the glass renders flat/inactive. The harness hid a real bug once: the Settings window kept one fixed height (Accounts cut off).
- iPhone UI: run it in the **iPhone 17 Pro Max simulator** (iOS 27.0 runtime) launched with `-previewScreens YES` (Debug only; `-previewTab 0|1|2`,
  `-previewState playing|paused|empty|denied`, `-previewOnboarding 0…3`, `-previewSettingsPage apple|server|catchup`), and capture with `xcrun simctl io <udid> screenshot`. The simulator has no
  Apple Music or playback, so anything behavioural still needs the device (`scripts/ios-app.sh`).
- Design changes follow the Apple HIG (the `hig-*` skills). Contrast: small text needs 4.5:1; tinted text on a pale tint of itself fails.
- Anything involving MusicKit, Keychain, Local Network, signing or notarization can only be verified in a **signed build on a real machine**; say so
  when you could not.
- Report faithfully: if a check is unrun or a hypothesis unproven, say that plainly.

## UI conventions for future agents
The owner reviewed both apps and requested these conventions; preserve them when extending the UI. See [docs/UI_REVIEW.md](docs/UI_REVIEW.md) for rationale and recorded verification limits.

- **Share behavior, adapt presentation.** Keep the Mac popover compact and its Settings panes native. iPhone Settings lives in `PhoneSettings.swift`: a short overview links to Apple Music, Scrobble Server, and Catch-up; Advanced is inside Catch-up. Do not flatten these into a long form or put unrelated account descriptions between sections.
- **Keep onboarding balanced.** On iPhone, center each step's message, setup card, and navigation as one group. Let the whole group scroll when text or the keyboard consumes space. Do not pin the message at the top and the button far away at the bottom.
- **Finish with a brief confirmation.** The owner explicitly asked to remove the foreground-tracking explanation from the final onboarding screen. Keep the real foreground/library/estimated-time limitations on the Catch-up settings page; do not imply background live tracking exists.
- **Use a clear hierarchy.** iPhone setting labels use `.body`; descriptions/status summaries use `.subheadline` and `UIStyle.secondaryText` via `PhoneSettingsNote`. Keep descriptions inside their relevant group. Name account actions explicitly (the localized Save Token and Test Connection keys), separate stored-token status from the editable field, and disable async actions while busy.
- **Keep large text functional.** Use semantic font sizes, wrapping and stacked layouts on iPhone, scaled status-icon widths, and at least 44-point touch targets. Keep progress animation conditional on Reduce Motion. Avoid compounding `.secondary` styles inside form footers; verify actual light/dark contrast.
- **Reuse the real components in previews.** `PhoneSettingsPreview` is Debug-only and uses mock accounts. Its direct-entry screenshots don't verify navigation back to the overview, keyboard behavior, real credential flows, or playback. Inspect screenshots after launch has finished; a successful screenshot command can still capture a blank launch screen.
- **Preserve the owner's state.** Use preview flags instead of resetting onboarding, credentials, or app defaults to see first-run screens. A device update uses `scripts/ios-app.sh`; report build, install, launch, and behavior verification separately. Never call installation alone a playback test.

## Conventions
- Swift tools 5.9, language mode 5, macOS 15 / iOS 18 floor. Portable targets must keep cross-compiling for iOS:
  `swift build --target <T> --triple arm64-apple-ios18.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)"` (Xcode's `xcodebuild` is not needed for this).
- Public types crossing actors are `Sendable`. UI state is `@MainActor @Observable`. Prefer small inspectable pieces over frameworks.
- Persistence: SQLite via the system library (`SQLiteDB` in `Pipeline`, one shared store). No third-party Swift dependencies.
- Diagnostics: `os.Logger` subsystem `app.melodiniq`. Use `.notice` for things you need in `log show` (`.info` needs `--info`); note zsh shadows `log`, use `/usr/bin/log`.
- Comments explain *why*, especially anything learned from a failure.

## Gotchas (symptom → cause → fix)
| Symptom | Cause | Fix |
|---|---|---|
| zsh: `command not found: head/tr/curl` mid-script | A loop variable named `path` overwrote `$PATH` (zsh ties them) | Never name a zsh variable `path`; use `p` or `file` |
| MusicKit `.developerTokenRequestFailed` | MusicKit App Service not enabled on the identifier, or just enabled (propagation takes minutes) | Portal → Identifiers → App Services → MusicKit; wait; `scripts/probe-musickit.sh`. No profile/entitlement is needed |
| `unsatisfied (Local network prohibited)`, error -1009 on a 192.168.x/10.x server | Missing `NSLocalNetworkUsageDescription`; macOS blocks silently | Already in `project.yml`; user must Allow the prompt / System Settings → Local Network |
| Repeated Keychain password prompts | See hard rule 3; or switching between differently-signed builds | Namespaced items, `exists()`, cache; "Always Allow" once per build flavour |
| Crash `dispatch_main` after an `await` in `main.swift` | `dispatchMain()` traps after a real suspension | `await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }` |
| Duplicate scrobbles | `processDue` is reentrant at every `await` | Single pass guard + atomic row claim (already in `ScrobblePipeline`; keep it) |
| zsh script: `for f in $VAR` iterates once | zsh does not word-split unquoted variables | Use arrays; `\| grep -q` under `pipefail` trips on SIGPIPE, capture output first |
| `playing: true` but silence | Adapter reports `playing` before audio; buffering can take ~10 s | Key on `playbackRate > 0`; start `listened_at` there |
| Same song queued twice looks like one track | New item arrives as a *diff*, not a full payload | Detect boundaries by `contentItemIdentifier`, never by title |
| Adapter `timestamp` is whole seconds | Truncated by the helper | Anchor positions on receipt time |
| Release script edit mid-run corrupts it | zsh reads scripts incrementally | Don't edit a running script |
| A Settings pane is cut off or has empty space | A grouped `Form` is a scroll view with no height of its own, so the window kept one height | `.settingsPane()` (sizes the form to its content); check on the real window |
| `simctl create` fails "Incompatible device" for an iPhone | The iOS 27.1 runtime (24A94425) only supports "iPhone Duo"; `-downloadPlatform iOS` then fetches 27.0 as well | Use the iOS 27.0 runtime (24A434) for standard iPhones: `xcodebuild -downloadPlatform iOS -buildVersion 24A434` |
| The menu bar dropdown won't open from a script; test keys land in another app | System Events `click`/`AXPress` on the status item doesn't open a `MenuBarExtra` window, and `keystroke` goes to whatever app is in front | Open it by hand; never send keystrokes without a confirmed target |

## Things that look reasonable but are wrong here
- Adding a "search the catalog by title/artist" fallback. (Rule 2.)
- Putting the `.p8` in the app, an env var, or a UI field for end users. (Rule 1.)
- Re-reading Keychain secrets on settings changes or to render status. (Rule 3.)
- Hard-coding wording in tests or views. (Rule 4.)
- Calling a toolbar/window change finished from a harness render. (Rule 5.)
- Reading wall-clock time inside `PlaybackTracker`. (Rule 6.)
