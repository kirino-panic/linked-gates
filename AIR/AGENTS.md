# Linked Gate AIR: guide for AI agents (and humans in a hurry)

Linked Gate AIR scrobbles **Apple Music playback on macOS** to a **ListenBrainz-compatible server**, with an **exact catalog ID and ISRC** on every
scrobble. It is a menu-bar app (SwiftUI, macOS 15+) on top of a Swift package. This folder is `AIR/` in the public `linked-gates` repository.

- Human overview: [README.md](README.md) · Architecture: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) · Workflow and signing: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md)
- UI conventions and verification evidence: [docs/UI_REVIEW.md](docs/UI_REVIEW.md)
- Why things are the way they are: [docs/DECISIONS.md](docs/DECISIONS.md) · Raw evidence and experiment log: [FINDINGS.md](FINDINGS.md)

## The one-paragraph model
The **scrobbler is the source of truth for what happened and when** (real play time, repeats, skips, pauses). The **Apple Music API only enriches
what the track is** (catalog ID, ISRC). Nothing from the API decides whether a listen occurred. A *source* turns Music.app activity into
`PlaybackEvent`s; a pure *tracker* decides when a listen happened; a persistent *pipeline* enriches it and submits it. Listens are queued with their
real `listened_at`, so outages and slow lookups lose nothing.

## Scope
- **Mac only.** The iPhone app (target, `SystemPlayerSource`, phone screens), catch-up from play counts and the other-scrobblers check are **shelved** on the
  `ios-shelved` branch (decision 35), together with their design docs (`docs/CROSS_DEVICE.md`, `docs/PORTABILITY.md`). Don't rebuild them on `main` unasked.
- **Listen identity stays:** every queued listen has a `uuid`, origin device, provenance (`live`/`reconstructed`) and timing (`exact`/`estimated`); submitted
  listens carry `linkedgate_air_*` keys in `additional_info`. The Mac produces only `live`/`exact`. An **estimated time must never be submitted or shown as exact**.
- Dedup matches on IDs and time (ISRC, catalog ID), **never on title/artist**: transformers downstream rewrite text.
- Keep the non-UI targets free of AppKit (only `AdapterSource`, `AIRUI` and the executables are Mac-specific), so an iOS edition could come back without a rewrite.
- No Windows edition (decision 30). No Mac App Store edition is built (the helper needs a non-sandboxed app).

## Hard rules (each one cost something to learn)
1. **Never ship, store or ask for an Apple developer key/token in the app.** Apple Music access in the app is native MusicKit only
   (`MusicKitBridge`); Apple supplies the credentials. The `.p8`/JWT path (`JWTAuthorizer`, `air-auth`, `EnvironmentConfiguration`) exists for the **CLI only**.
2. **No catalog text search to find ISRCs.** The owner does not trust fuzzy matching. Catalog-context plays carry the exact catalog ID; library-view plays
   are resolved by `LibraryIndex` (exact-field lookup inside the user's own library, refuse if ambiguous); history is only a tiebreaker. Unresolvable
   listens follow the *submit-unmatched* setting; they are never guessed.
3. **Keychain: never read secret data just to check presence.** Use `UserTokenStore.exists()` (attribute-only, never prompts). Read each secret at most
   once per process (`CachedUserTokenStore`). The app uses its **own** items under its bundle-ID namespace; the CLI uses `linkedgates.air.*`. Reading an item
   another binary created makes macOS demand the login password, and rebuilt/differently-signed builds are "other binaries" (this produced 40 prompts once).
4. **No user-facing string literals in code.** Text lives in `Sources/AIRStrings/Resources/en.lproj/Localizable.strings` with typed keys in `Str.swift`
   (a test enforces the two stay in sync). The owner hand-edits wording in that file. Tests must never hard-code wording.
5. **Window and toolbar visuals must be verified on the REAL window**, not the `ui-preview` harness (it cannot render the macOS 26+ glass toolbar).
   See "Verification" below.
6. **The tracker is pure.** It takes events with their own timestamps; it never reads the wall clock. Heartbeat ticks come from the source.
7. **The app has no dry-run mode and no developer-key UI** (removed on purpose). With no server configured, listens queue and are sent when one is added.
8. **The playback helper is a private-API workaround** (see below). Keep everything adapter-specific behind `PlaybackSource` / `AdapterNormalizer`.
9. **Disclose anything that changes the owner's machine or accounts**: certificates, App ID services, Keychain items, `defaults delete`, installed tools.
   Never ask for passwords/tokens in chat; have the owner run credential commands in their own terminal.
10. **The repository is public. Commit no secrets and no personal data.** No team ID, bundle ID, certificate, `.p8`, token, server address, account name or
    listening history. Signing values live only in the untracked `App/Local.xcconfig` (decision 36). Ignored on purpose: `App/Local.xcconfig`, `build/`, `logs/`,
    `vendor/`, `*.p8`, `.env`, `ui-snapshots/`. Recorded sessions (`logs/*.jsonl`, real-window captures) contain real titles and library IDs: **scrub before adding a
    fixture** (docs/DEVELOPMENT.md, "Tests and fixtures"). The committed fixtures use synthetic titles and substitute IDs.
11. **Signing belongs to whoever builds.** Never hard-code a team, bundle ID or signing identity in `project.yml`, the xcconfigs, scripts or docs. Scripts that sign
    run `scripts/check-signing.sh` first.

## Repo map (SwiftPM targets, `Sources/<name>`; package `AIR`)
| Target | Role |
|---|---|
| `Tracker` | `TrackInfo`, `PlaybackEvent`, `AdapterNormalizer` (adapter JSON → events), `PlaybackTracker` (events → `playingNow` / `listen`), `ScrobbleEngine` (normalizer+tracker, used by replay), `LogReplay`, `ListenBrainzPayload` |
| `ISRCResolver` | `ISRCResolver` (catalog ID → ISRC, SQLite cache), `RequestAuthorizer` (`JWTAuthorizer` / `NativeAuthorizer`), `DeveloperTokenGenerator` (CLI), `HTTPTransport` |
| `MusicUser` | `AppleMusicUserAPI` (`/v1/me/...`, paging, retry), `LibraryIndex`, Keychain token stores, web sign-in server (CLI) |
| `MusicKitBridge` | `MusicKitTransport` (an `HTTPTransport` over `MusicDataRequest`), `NativeAppleMusic` |
| `Pipeline` | persistent queue (SQLite) with listen identity, `ListenResolver`, `MatchCache`, `ScrobblePipeline`, `ListenBrainzSubmitter` (also `recentListens` for diagnostics), providers |
| `AIRStrings` | `Strings`, `Str` |
| `AIRCore` | `PlaybackSource` protocol, `AIREngine` (actor), `EngineModel` (`@Observable`), `AppCore` (app controller logic), `AppSettings`, `SettingsConfiguration`, `EnvironmentConfiguration` |
| `AdapterSource` | the macOS `PlaybackSource`: runs the helper process, heartbeat, restart |
| `AIRUI` | SwiftUI screens (popover, history, settings, onboarding), preview data |
| executables | `air-live` (CLI driver), `air-auth`, `air-probe`, `resolve-isrc`, `dry-run`, `ui-preview` (screen renders), `spike-logger` (evidence logger) |

The Xcode project lives in `App/` (generated from `App/project.yml` with XcodeGen; the `.xcodeproj` is not committed): target and scheme `LinkedGateAIR`, product
`Linked Gate AIR.app`, shell in `App/Sources` (`AppController`) wrapping `AppCore`, which wires settings/Keychain/engine and implements `AccountsActions`.

## Commands
```bash
swift build && swift test                       # package + all tests (should be green; keep it green)
swift run ui-preview ui-snapshots                # render every screen to PNG (light+dark) from sample data
swift run air-live [--live]                      # CLI scrobbler (dry-run printer unless --live); needs LGAIR_* env
./scripts/fetch-adapter.sh && ./scripts/build-adapter.sh   # once: playback helper (vendor/ + build/adapter/)
scripts/check-signing.sh                         # are YOUR bundle ID and team in App/Local.xcconfig? (run by the scripts below)
cd App && xcodegen generate && xcodebuild -project LinkedGateAIR.xcodeproj -scheme LinkedGateAIR -configuration Debug \
  -derivedDataPath ../build/xcode -allowProvisioningUpdates build
scripts/probe-musickit.sh                        # signed-build check: MusicKit auth + catalog/library/history + helper
scripts/release.sh                               # Developer ID export, notarize, staple, DMG
```
Full setup (your own App ID with MusicKit, `Local.xcconfig`, notarization profile): [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Verification: what "done" means here
- `swift test` passes. New behaviour has a test; **regressions get a test written first and watched failing** (the duplicate-submission and Keychain bugs both did).
- Replayable evidence beats reasoning: scrubbed adapter logs live in `Tests/TrackerTests/Fixtures` and drive the tracker tests. Record new scenarios with
  `spike-logger` or `air-live` (it records `logs/*-live.jsonl`), then scrub them before committing.
- UI: render with `ui-preview` for content/states, then **capture the real window** for chrome and sizing: launch the app with `--open-history` or
  `--open-settings` (dev flags), find its CGWindowID (`CGWindowListCopyWindowInfo`, owner "Linked Gate AIR"), `screencapture -x -o -l <id>`, and read the image.
  Activate the app first or the glass renders flat/inactive. The harness hid a real bug once: the Settings window kept one fixed height (Accounts cut off).
- Design changes follow the Apple HIG (the `hig-*` skills). Contrast: small text needs 4.5:1; tinted text on a pale tint of itself fails.
- Anything involving MusicKit, Keychain, Local Network, signing or notarization can only be verified in a **signed build on a real machine**; say so
  when you could not.
- Report faithfully: if a check is unrun or a hypothesis unproven, say that plainly.

## UI conventions for future agents
The owner reviewed the app and requested these conventions; preserve them when extending the UI. See [docs/UI_REVIEW.md](docs/UI_REVIEW.md) for rationale and recorded verification limits.

- **Keep the popover compact and Settings panes native.** Settings panes size to their content (`.settingsPane()`).
- **Finish onboarding with a brief confirmation.**
- **Use a clear hierarchy.** Labels in body text; descriptions in caption text with `UIStyle.secondaryText`. Name account actions explicitly, separate stored-token
  status from the editable field, and disable async actions while busy.
- **Avoid compounding `.secondary` styles inside form footers; verify actual light/dark contrast.**
- **Preserve the owner's state.** Use preview data instead of resetting onboarding, credentials, or app defaults to see first-run screens.

## Conventions
- Swift tools 5.9, language mode 5, macOS 15 floor (the package still declares iOS 18 so the non-UI targets stay portable).
- Public types crossing actors are `Sendable`. UI state is `@MainActor @Observable`. Prefer small inspectable pieces over frameworks.
- Persistence: SQLite via the system library (`SQLiteDB` in `Pipeline`, one shared store). No third-party Swift dependencies.
- Diagnostics: `os.Logger` subsystem `linkedgates.air`. Use `.notice` for things you need in `log show` (`.info` needs `--info`); note zsh shadows `log`, use `/usr/bin/log`.
- Comments explain *why*, especially anything learned from a failure.
- Commits in this repository are authored as `kirino-panic` with the GitHub noreply address; never commit under another identity or email.

## Gotchas (symptom → cause → fix)
| Symptom | Cause | Fix |
|---|---|---|
| zsh: `command not found: head/tr/curl` mid-script | A loop variable named `path` overwrote `$PATH` (zsh ties them) | Never name a zsh variable `path`; use `p` or `file` |
| MusicKit `.developerTokenRequestFailed` | MusicKit App Service not enabled on your identifier, or just enabled (propagation takes minutes), or no `Local.xcconfig` (placeholder bundle ID) | Portal → Identifiers → App Services → MusicKit; wait; `scripts/check-signing.sh`; `scripts/probe-musickit.sh`. No profile/entitlement is needed |
| `unsatisfied (Local network prohibited)`, error -1009 on a 192.168.x/10.x server | Missing `NSLocalNetworkUsageDescription`; macOS blocks silently | Already in `project.yml`; user must Allow the prompt / System Settings → Local Network |
| Repeated Keychain password prompts | See hard rule 3; or switching between differently-signed builds | Namespaced items, `exists()`, cache; "Always Allow" once per build flavour |
| Crash `dispatch_main` after an `await` in `main.swift` | `dispatchMain()` traps after a real suspension | `await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }` |
| Duplicate scrobbles | `processDue` is reentrant at every `await` | Single pass guard + atomic row claim (already in `ScrobblePipeline`; keep it) |
| zsh script: `for f in $VAR` iterates once | zsh does not word-split unquoted variables | Use arrays; `\| grep -q` under `pipefail` trips on SIGPIPE, capture output first |
| A script breaks on the app path | The product name has spaces (`Linked Gate AIR.app`) | Quote every app path; `pkill -x "Linked Gate AIR"` |
| `playing: true` but silence | Adapter reports `playing` before audio; buffering can take ~10 s | Key on `playbackRate > 0`; start `listened_at` there |
| Same song queued twice looks like one track | New item arrives as a *diff*, not a full payload | Detect boundaries by `contentItemIdentifier`, never by title |
| Adapter `timestamp` is whole seconds | Truncated by the helper | Anchor positions on receipt time |
| Release script edit mid-run corrupts it | zsh reads scripts incrementally | Don't edit a running script |
| A Settings pane is cut off or has empty space | A grouped `Form` is a scroll view with no height of its own, so the window kept one height | `.settingsPane()` (sizes the form to its content); check on the real window |
| The menu bar dropdown won't open from a script; test keys land in another app | System Events `click`/`AXPress` on the status item doesn't open a `MenuBarExtra` window, and `keystroke` goes to whatever app is in front | Open it by hand; never send keystrokes without a confirmed target |

## Things that look reasonable but are wrong here
- Adding a "search the catalog by title/artist" fallback. (Rule 2.)
- Putting the `.p8` in the app, an env var, or a UI field for end users. (Rule 1.)
- Re-reading Keychain secrets on settings changes or to render status. (Rule 3.)
- Hard-coding wording in tests or views. (Rule 4.)
- Calling a toolbar/window change finished from a harness render. (Rule 5.)
- Reading wall-clock time inside `PlaybackTracker`. (Rule 6.)
- Putting a team ID, bundle ID or signing identity into tracked files "just as a default". (Rules 10–11.)
- Committing a freshly recorded log as a fixture without scrubbing it. (Rule 10.)
