# Development guide

## Prerequisites
- macOS 15+ (developed on macOS 27 / Xcode 27), Swift 6.x toolchain (package uses tools-version 5.9, language mode 5).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- **Your own** Apple Developer account for the app (see "Signing with your own account"). The package, tests and CLI need none of this.
- A ListenBrainz-compatible server and a user token to submit to (the CLI prints payloads without one).

## First-time setup
```bash
./scripts/fetch-adapter.sh          # clones the playback helper source into vendor/ at the pinned commit (BSD-3; see THIRD_PARTY_NOTICES.md)
./scripts/build-adapter.sh          # compiles it (universal if the SDK allows) into build/adapter/ and runs its self-test
swift build && swift test           # everything should pass
```

## Signing with your own account
Linked Gate AIR ships **no** certificate, team ID or bundle ID. Every build is signed by whoever builds it, and Apple Music access (MusicKit) is tied to an App ID
on that person's account. Nothing personal is committed: your values live in the untracked `App/Local.xcconfig`.

1. **App ID.** In the [developer portal](https://developer.apple.com/account/resources/identifiers/list): Identifiers → **+** → App IDs → App, with a bundle ID of
   your own (e.g. `com.yourname.LinkedGateAIR`). Under **App Services**, enable **MusicKit**. Token vending can take several minutes to start working after that.
   MusicKit needs no entitlement and no provisioning profile.
2. **Local values.** `cp App/Local.xcconfig.example App/Local.xcconfig`, then set `PRODUCT_BUNDLE_IDENTIFIER` (step 1) and `DEVELOPMENT_TEAM` (your 10-character
   team ID, under Membership details). Keep `CODE_SIGN_STYLE = Automatic` and `CODE_SIGN_IDENTITY = Apple Development`.
3. **Xcode account.** Sign in to Xcode with that team (Settings → Accounts). `-allowProvisioningUpdates` lets `xcodebuild` create the development certificate.
4. **Check.** `scripts/check-signing.sh` fails if `Local.xcconfig` is missing, still has the example values, or has no team, and notes any certificate Xcode will
   have to create. It reads certificate metadata only (`security find-identity`), never a private key. The probe and release scripts run it first.

Without `Local.xcconfig` the app still builds, ad-hoc signed with a placeholder bundle ID (`Base.xcconfig`), but native MusicKit refuses to work.

## The app
1. Build and run:
   ```bash
   cd App && xcodegen generate && xcodebuild -project LinkedGateAIR.xcodeproj -scheme LinkedGateAIR -configuration Debug \
     -derivedDataPath ../build/xcode -allowProvisioningUpdates build
   open "../build/xcode/Build/Products/Debug/Linked Gate AIR.app"
   ```
2. First run: *Connect Apple Music* (macOS shows an Allow sheet), then the server URL and token. Plain-http servers need the per-host toggle; a server on the local
   network (192.168.x, 10.x, `.local`) additionally needs macOS **Local Network** access (an Allow prompt on first connection).

`scripts/probe-musickit.sh` rebuilds and runs the signed app's self-check (authorization, a MusicKit catalog lookup, library, history, the bundled helper) and prints a verdict.
The build phase copies `build/adapter` into `Linked Gate AIR.app/Contents/Resources/adapter` and signs it with the app's identity.

The executable is `Linked Gate AIR.app/Contents/MacOS/Linked Gate AIR`; the developer flags below are passed to it (quote the path).

## Day to day
| Task | How |
|---|---|
| Run all tests | `swift test` (filters: `--filter TrackerTests`, `--filter testName`) |
| See every screen with sample data | `swift run ui-preview ui-snapshots` then open the PNGs |
| Look at the real History or Settings window | launch the app with `--open-history` / `--open-settings`, then capture it (see "Verifying UI") |
| Run the CLI scrobbler | `swift run air-live [--live] [--submit-unmatched=yes\|no] [--events] [--no-record]` |
| Replay a recorded session | `swift run dry-run [--events] [--isrc id=ISRC] [--resolve] logs/<file>.jsonl` |
| Record a scenario to the evidence format | `swift run spike-logger <label>` (writes `logs/<time>-<label>.jsonl`; Enter adds a mark) |
| Look up ISRCs | `swift run resolve-isrc <catalogID>...` or `--from-log <file>` |
| Probe the user's library/history | `swift run air-probe --index` / `--match-log <file>` / `--watch` |
| Diagnose Keychain trust across rebuilds | launch the app with `--probe-keychain [--cleanup]` (creates/reads/deletes a throwaway item) |

### CLI environment
`LGAIR_AM_KEY_PATH` / `_KEY_ID` / `_TEAM_ID` (your own MusicKit `.p8`, never committed; `APPLE_MUSIC_*` is accepted as a fallback), `_STOREFRONT`, `_CACHE_PATH`,
`LGAIR_AM_USER_TOKEN` (Music User Token; otherwise Keychain via `air-auth`); `LGAIR_LB_URL`, `LGAIR_LB_TOKEN`, `LGAIR_LB_ALLOW_HTTP_HOST` (comma-separated exact
hosts), `LGAIR_SUBMIT_UNMATCHED`; `ADAPTER_DIR` (default `./vendor/mediaremote-adapter`). `air-auth` subcommands: *(none)* web sign-in, `status`, `logout`,
`listenbrainz`, `listenbrainz-logout`. The CLI's Keychain items are `linkedgates.air.*`; the app's are namespaced by its bundle ID.

## Tests and fixtures
- Replay tests drive the real tracker with **recorded sessions**: adapter logs in `Tests/TrackerTests/Fixtures/NN-*.jsonl`, one per scenario in [FINDINGS.md](../FINDINGS.md).
  To add one: record with `spike-logger` or `air-live`, **scrub it** (titles, artists, albums, composers, library and store IDs, other apps' window titles; keep
  timings, identifiers' shapes and the loop counters), copy it into `Fixtures/`, and assert on the replay results.
- The committed fixtures are already scrubbed: synthetic titles ("Song A", "Artist B", …) and same-length substitute IDs. The repository is public.
- Time-dependent code takes injected clocks/`now` closures; pipeline tests use fakes (`FakeISRC`, `FakeLibrary`, `FakeSubmitter`) and in-memory SQLite.
- Tests that touch the real Keychain use unique service names, clean up, and `XCTSkip` if the Keychain is unavailable.
- Anything that needs MusicKit, Local Network, a signed identity or notarization can't run in `swift test`; use the probes on a signed build.

## Strings (all UI wording)
`Sources/AIRStrings/Resources/en.lproj/Localizable.strings` is the single source for text; keys are typed in `Str.swift` (`Str.someKey.text`, `.with(args…)`; placeholders are
positional `%1$@`/`%1$d`). A test requires every key to exist in both places and every template to format safely. To see a wording change, edit the file and
re-run `ui-preview` (or rebuild the app). There is no runtime override file (decision 34).

## Verifying UI
1. `swift run ui-preview ui-snapshots` renders screens (light/dark) hosted in an off-screen key window. Good for content, states, spacing inside views, and artwork.
2. It **cannot** reproduce window chrome (the macOS 26+ glass toolbar wraps each toolbar item in a capsule). For toolbars/titlebars: build the app, activate it, open the window
   (`--open-history` or `--open-settings`), get its window ID (`CGWindowListCopyWindowInfo`, owner "Linked Gate AIR") and run `screencapture -x -o -l <id> out.png`.
   An inactive window renders flat; run `osascript -e 'tell application "Linked Gate AIR" to activate'` first. Window **sizing** also needs the real window: the harness
   showed Settings fine while the real window cut Accounts off.
3. The menu bar dropdown can't be opened from a script (System Events clicks don't open a `MenuBarExtra` window), so its chrome and shortcuts are checked by hand.
4. Look at the result. A screenshot taken immediately after launch may be blank; wait for the window to render and capture again. Say what you could not see.

For UI layout changes, read the conventions in [AGENTS.md](../AGENTS.md#ui-conventions-for-future-agents) and the [UI review](UI_REVIEW.md). Check light/dark appearance
and the relevant empty/error/connected states. Screenshot files belong in ignored `ui-snapshots/`; real-window captures may contain personal listening data, so never commit them.

## Signing and release
- Dev builds: Apple Development certificate (automatic). Release: Developer ID, cloud-signed by `xcodebuild -exportArchive` (no local Developer ID identity is needed if
  your account can use cloud-managed signing; the export re-signs the bundled helper too). `scripts/release.sh` runs signing check → archive → export → verify →
  notarize → staple → Gatekeeper check → DMG and generates its export options from `DEVELOPMENT_TEAM` in your `App/Local.xcconfig`.
- One-time notarization credentials (kept in your Keychain, never in the repo): `xcrun notarytool store-credentials lgair-notary` (your Apple ID, team ID and an
  app-specific password). `SKIP_NOTARIZE=1` stops after the signature checks; `NOTARY_PROFILE=name` selects another profile.
- First notarization of a new account can take a long time. Don't edit `release.sh` while it runs (zsh reads scripts incrementally).
- The DMG is notarized and stapled but not code-signed when the export used cloud-managed signing (there is no local key to sign it with); the app inside passes
  Gatekeeper. For a signed DMG, create a Developer ID Application certificate with a local key in Xcode.
- A dev build and a release build are different signing identities: the Keychain asks once for each ("Always Allow").

## Diagnostics
```bash
/usr/bin/log show --last 10m --info --debug --predicate 'subsystem == "linkedgates.air"' --style compact     # not `log`: zsh shadows it
"Linked Gate AIR.app/Contents/MacOS/Linked Gate AIR" --probe-musickit   # writes ~/Library/Application Support/Linked Gate AIR/musickit-probe.txt
sqlite3 ~/Library/Application\ Support/Linked\ Gate\ AIR/pipeline.sqlite "select id,state,outcome from pending_listens order by id desc limit 10"
```
Resetting app state: `defaults delete <your bundle id>` (settings), delete the app's Keychain item (service `<your bundle id>.listenbrainz`), remove files under
`~/Library/Application Support/Linked Gate AIR/`.
