# Development guide

## Prerequisites
- macOS 15+ (developed on macOS 27 / Xcode 27), Swift 6.x toolchain (package uses tools-version 5.9, language mode 5).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- An Apple Developer account for the app: a registered identifier with the **MusicKit** App Service enabled (see below). The package, tests and CLI need none of this.
- A ListenBrainz-compatible server and a user token to submit to (the CLI prints payloads without one).

## First-time setup
```bash
./scripts/fetch-adapter.sh          # clones the playback helper source into vendor/ at the pinned commit (BSD-3; see THIRD_PARTY_NOTICES.md)
./scripts/build-adapter.sh          # compiles it (universal if the SDK allows) into build/adapter/ and runs its self-test
swift build && swift test           # everything should pass
```
**The app** (menu-bar, `App/`):
1. In the developer portal: Identifiers → your bundle ID → **App Services → MusicKit** ✓. After enabling, token vending can take several minutes to start working.
2. `cp App/Local.xcconfig.example App/Local.xcconfig` and set `PRODUCT_BUNDLE_IDENTIFIER`, `DEVELOPMENT_TEAM`, `CODE_SIGN_STYLE = Automatic`, `CODE_SIGN_IDENTITY = Apple Development`. (Untracked on purpose.)
3. Be signed in to Xcode with that team (Settings → Accounts); `-allowProvisioningUpdates` lets `xcodebuild` create the development certificate.
4. Build and run:
   ```bash
   cd App && xcodegen generate && xcodebuild -project Melodiniq.xcodeproj -scheme Melodiniq -configuration Debug \
     -derivedDataPath ../build/xcode -allowProvisioningUpdates build
   open ../build/xcode/Build/Products/Debug/Melodiniq.app
   ```
5. First run: *Connect Apple Music* (macOS shows an Allow sheet), then the server URL and token. Plain-http servers need the per-host toggle; a server on the local
   network (192.168.x, 10.x, `.local`) additionally needs macOS **Local Network** access (an Allow prompt on first connection).
`scripts/probe-musickit.sh` rebuilds and runs the signed app's self-check (authorization, a MusicKit catalog lookup, library, history, the bundled helper) and prints a verdict.
The build phase copies `build/adapter` into `Melodiniq.app/Contents/Resources/adapter` and signs it with the app's identity.

**The iPhone app** (`MelodiniqPhone`, same App ID and `Local.xcconfig`): connect the iPhone (registered with the team), then `scripts/ios-app.sh`
(generates the project, builds, installs, launches). `scripts/ios-app.sh record` launches it with `-recordSessions YES`, so it writes `PlayerSnapshot`
sessions; `scripts/ios-app.sh pull` copies them off the device.

**The iPhone Simulator** (screens only): this Mac has the iOS 27.0 runtime (build 24A434) and a simulator named "Melodiniq iPhone 17 Pro Max", matching the
owner's phone. The iOS 27.1 runtime is installed too but only runs "iPhone Duo". Build with `-destination 'generic/platform=iOS Simulator'`, `xcrun simctl install`,
then `xcrun simctl launch <udid> <bundle id> -previewScreens YES …` (see "Verifying UI"). MusicKit, playback and catch-up still need the device.

## Day to day
| Task | How |
|---|---|
| Run all tests | `swift test` (filters: `--filter TrackerTests`, `--filter testName`) |
| Check iOS portability of a target | `swift build --target Pipeline --triple arm64-apple-ios18.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)"` |
| See every screen with sample data | `swift run ui-preview ui-snapshots` then open the PNGs |
| Look at the real History or Settings window | `Melodiniq --open-history` / `--open-settings`, then capture it (see "Verifying UI") |
| See the iPhone screens | Simulator + `-previewScreens YES` (see "Verifying UI") |
| Run the CLI scrobbler | `swift run melodiniq-live [--live] [--submit-unmatched=yes\|no] [--events] [--no-record]` |
| Replay a recorded session | `swift run dry-run [--events] [--isrc id=ISRC] [--resolve] logs/<file>.jsonl` |
| Record a scenario to the evidence format | `swift run spike-logger <label>` (writes `logs/<time>-<label>.jsonl`; Enter adds a mark) |
| Look up ISRCs | `swift run resolve-isrc <catalogID>...` or `--from-log <file>` |
| Probe the user's library/history | `swift run melodiniq-probe --index` / `--match-log <file>` / `--watch` |
| Diagnose Keychain trust across rebuilds | `Melodiniq --probe-keychain [--cleanup]` (creates/reads/deletes a throwaway item) |
| Try wording without rebuilding | copy `Localizable.strings` to `~/Library/Application Support/melodiniq/` and edit the copy (see "Strings") |
| Re-check CloudKit under a signing flavour | on hold: `scripts/probe-cloudkit.sh dev\|devid` and `Tools/CloudKitProbe` are on the `cloudkit` branch (decision 33) |

### CLI environment
`MELODINIQ_AM_KEY_PATH` / `_KEY_ID` / `_TEAM_ID` (MusicKit `.p8`; `APPLE_MUSIC_*` is accepted as a fallback), `_STOREFRONT`, `_CACHE_PATH`, `MELODINIQ_AM_USER_TOKEN`
(Music User Token; otherwise Keychain via `melodiniq-auth`); `MELODINIQ_LB_URL`, `MELODINIQ_LB_TOKEN`, `MELODINIQ_LB_ALLOW_HTTP_HOST` (comma-separated exact hosts),
`MELODINIQ_SUBMIT_UNMATCHED`; `ADAPTER_DIR` (default `./vendor/mediaremote-adapter`). `melodiniq-auth` subcommands: *(none)* web sign-in, `status`, `logout`,
`listenbrainz`, `listenbrainz-logout`. The CLI's Keychain items are `com.melodiniq.*`; the app's are namespaced by its bundle ID.

## Tests and fixtures
- Replay tests drive the real tracker with **recorded sessions**: adapter logs (`Tests/TrackerTests/Fixtures/NN-*.jsonl`, one per scenario in [FINDINGS.md](../FINDINGS.md)) and iPhone
  `PlayerSnapshot` logs (`ios-*.jsonl`). To add one: record with `spike-logger`/`melodiniq-live` (Mac) or `scripts/ios-app.sh record` (iPhone), copy the file into `Fixtures/`, assert on the replay results.
- Time-dependent code takes injected clocks/`now` closures; pipeline tests use fakes (`FakeISRC`, `FakeLibrary`, `FakeSubmitter`) and in-memory SQLite.
- Tests that touch the real Keychain use unique service names, clean up, and `XCTSkip` if the Keychain is unavailable.
- Anything that needs MusicKit, Local Network, a signed identity or notarization can't run in `swift test`; use the probes on a signed build.
- Fixtures are real listening data (titles, artists, local library IDs). Fine in a private repo; scrub before publishing.

## Strings (all UI wording)
`Sources/MelodiniqStrings/Resources/en.lproj/Localizable.strings` is the single source for text; keys are typed in `Str.swift` (`Str.someKey.text`, `.with(args…)`; placeholders are
positional `%1$@`/`%1$d`). A test requires every key to exist in both places and every template to format safely. To see a wording change, edit the file and
re-run `ui-preview` (or rebuild the app). There is no runtime override file any more (decision 34).

## Verifying UI
1. `swift run ui-preview ui-snapshots` renders screens (light/dark) hosted in an off-screen key window. Good for content, states, spacing inside views, and artwork.
2. It **cannot** reproduce window chrome (the macOS 26+ glass toolbar wraps each toolbar item in a capsule). For toolbars/titlebars: build the app, activate it, open the window
   (`Melodiniq --open-history` or `--open-settings`), get its window ID (`CGWindowListCopyWindowInfo`, owner "Melodiniq") and run `screencapture -x -o -l <id> out.png`.
   An inactive window renders flat; run `osascript -e 'tell application "Melodiniq" to activate'` first. Window **sizing** also needs the real window: the harness
   showed Settings fine while the real window cut Accounts off.
3. The menu bar dropdown can't be opened from a script (System Events clicks don't open a `MenuBarExtra` window), so its chrome and shortcuts are checked by hand.
4. iPhone: launch the Debug build in the simulator with `-previewScreens YES` plus `-previewTab 0|1|2` (Now Playing, History, Settings), `-previewState
   playing|paused|empty|denied` or `-previewOnboarding 0…3`, or `-previewSettingsPage apple|server|catchup`; it shows `PreviewData` with `MockAccounts` instead of the engine. Capture with
   `xcrun simctl io <udid> screenshot --type=png out.png`. Never judge an iOS layout from `ui-preview`.
5. Look at the result. A screenshot taken immediately after launch may be blank; wait for the screen to render and capture again. Say what you could not see.

For UI layout changes, read the conventions in [AGENTS.md](../AGENTS.md#ui-conventions-for-future-agents) and the [UI review](UI_REVIEW.md). Check normal and accessibility text sizes, light/dark appearance, and the relevant empty/error/connected states. Settings detail previews show the real components in isolation; also check navigation from the overview when changing routes.

```bash
# Use the already-booted iPhone 17 Pro Max simulator; inspect `xcrun simctl list devices booted` first.
xcodebuild -project App/Melodiniq.xcodeproj -scheme MelodiniqPhone \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/xcode-sim build
xcrun simctl install booted build/xcode-sim/Build/Products/Debug-iphonesimulator/Melodiniq.app
# Read the bundle ID from the built app. Stop its previous preview process before switching flags.
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' build/xcode-sim/Build/Products/Debug-iphonesimulator/Melodiniq.app/Info.plist)
xcrun simctl launch booted "$bundle_id" -previewScreens YES -previewTab 2
xcrun simctl terminate booted "$bundle_id"
xcrun simctl launch booted "$bundle_id" -previewScreens YES -previewSettingsPage server
mkdir -p ui-snapshots
xcrun simctl io booted screenshot ui-snapshots/phone-server.png
# Record the simulator's current values, test alternatives, then restore the original values.
xcrun simctl ui booted appearance
xcrun simctl ui booted content_size
xcrun simctl ui booted appearance dark
xcrun simctl ui booted content_size accessibility-extra-extra-extra-large
```

Do not reset the real app's onboarding or account settings for screenshots. `-previewScreens YES` bypasses the real engine and uses mock accounts. Screenshot files belong in ignored `ui-snapshots/`; real-window captures may contain personal listening data. For an authorized iPhone update, use `scripts/ios-app.sh` and verify both installation and launch messages. This preserves the app's data; it does not verify live playback or permissions.

## Signing and release
- Dev builds: Apple Development certificate (automatic). Release: Developer ID, cloud-signed by `xcodebuild -exportArchive` (no local Developer ID identity is needed; the export
  re-signs the bundled helper too). `scripts/release.sh` runs archive → export → verify → notarize → staple → Gatekeeper check → DMG and generates its export options from
  `DEVELOPMENT_TEAM` in `App/Local.xcconfig`.
- One-time notarization credentials (kept in the Keychain, never in the repo): `xcrun notarytool store-credentials melodiniq-notary` (Apple ID, team ID, app-specific password).
  `SKIP_NOTARIZE=1` stops after the signature checks; `NOTARY_PROFILE=name` selects another profile.
- First notarization of a new account can take a long time. Don't edit `release.sh` while it runs (zsh reads scripts incrementally).
- The DMG is notarized and stapled but not code-signed (cloud-managed Developer ID leaves no local key to sign it with); the app inside passes Gatekeeper. For a signed DMG, create a Developer ID Application certificate with a local key in Xcode.
- A dev build and a release build are different signing identities: the Keychain asks once for each ("Always Allow").

## Diagnostics
```bash
/usr/bin/log show --last 10m --info --debug --predicate 'subsystem == "app.melodiniq"' --style compact     # not `log`: zsh shadows it
Melodiniq --probe-musickit                       # writes ~/Library/Application Support/melodiniq/musickit-probe.txt
sqlite3 ~/Library/Application\ Support/melodiniq/pipeline.sqlite "select id,state,outcome from pending_listens order by id desc limit 10"
```
Resetting app state: `defaults delete <bundle id>` (settings), delete the app's Keychain item (service `<bundle id>.listenbrainz`), remove files under Application Support.
