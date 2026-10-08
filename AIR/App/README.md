# Melodiniq.app (macOS menu-bar app)

The app is a thin shell: all logic lives in the Swift package one level up (`MelodiniqCore`, `MelodiniqUI`, `Pipeline`, ...).
The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and is not committed.

```bash
./scripts/build-adapter.sh                      # once: universal playback helper -> build/adapter/
cd App && xcodegen generate                     # (re)create Melodiniq.xcodeproj
xcodebuild -project Melodiniq.xcodeproj -scheme Melodiniq -configuration Debug -derivedDataPath ../build/xcode build
open ../build/xcode/Build/Products/Debug/Melodiniq.app
```

- The build phase copies `build/adapter` into `Melodiniq.app/Contents/Resources/adapter` and signs it with the app's identity.
- Local builds are ad-hoc signed. For distribution: set `DEVELOPMENT_TEAM` and a Developer ID identity in `project.yml`, then notarize.
- Design review without launching the app: `swift run ui-preview ui-snapshots` renders every screen to PNG (light and dark).
- Diagnostics: `/usr/bin/log show --last 5m --predicate 'subsystem == "app.melodiniq"'`.

## Editing the app's text
All strings are in `Sources/MelodiniqStrings/Resources/en.lproj/Localizable.strings` (edit and rebuild), or copy that file to
`~/Library/Application Support/melodiniq/Localizable.strings` and edit the copy to see changes without rebuilding.

## Signing and native MusicKit
`Base.xcconfig` holds ad-hoc defaults and includes `Local.xcconfig` (untracked). Copy `Local.xcconfig.example` to `Local.xcconfig` and set your
bundle ID, `DEVELOPMENT_TEAM`, and `CODE_SIGN_STYLE = Automatic`, then `xcodegen generate` and rebuild. The bundle ID must be registered in your
developer account with the **MusicKit** app service enabled. In Settings → Accounts choose "Apple Music (recommended)" and click "Connect Apple Music…":
it requests access and runs a real test lookup, so a failure message tells you whether the token path works for this build.

Verified: with MusicKit enabled on the identifier (portal → Identifiers → App Services), a development-signed build gets Apple Music tokens with no profile or entitlements. `scripts/probe-musickit.sh` re-checks authorization, a catalog lookup, library, recently played and the bundled playback helper. The app has no developer-key UI; the `.p8`/JWT path exists only in the CLI. Not yet verified: Developer ID signing / notarization.

Developer aids: `Melodiniq --open-history` opens the History window at launch; capture the real window with `screencapture -x -o -l <CGWindowID>` (get the ID from CGWindowListCopyWindowInfo). The off-screen `ui-preview` harness does not reproduce the glass toolbar, so use the real window for window chrome.

## Releasing (Developer ID)
`scripts/release.sh` archives, exports with Developer ID, verifies the signatures (including the bundled playback helper), notarizes, staples and builds a DMG into `build/release/`.
One-time: `xcrun notarytool store-credentials melodiniq-notary` (Apple ID, team ID, app-specific password; kept in your Keychain). `SKIP_NOTARIZE=1` stops after the signature checks.
