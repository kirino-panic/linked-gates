# App/ (Xcode shells)

Two thin app targets over the Swift package one level up; all logic lives there (`AppCore` in `MelodiniqCore`, screens in `MelodiniqUI`, ...).
The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) and is not committed.

| Path | What |
|---|---|
| `project.yml` | Targets `Melodiniq` (macOS menu-bar app) and `MelodiniqPhone` (iPhone app); same App ID for both (decision 28) |
| `Sources/` | Mac shell: `MelodiniqApp`, `AppController` (menu bar, launch at login, the `--open-history` / `--probe-*` developer flags) |
| `iOS/` | iPhone shell: `PhoneController` (system-player source, play-count provider, catch-up trigger) and its `Info.plist` |
| `Base.xcconfig` | Ad-hoc signing defaults; includes the untracked `Local.xcconfig` (copy `Local.xcconfig.example`: bundle ID, team, signing style) |
| `Melodiniq.entitlements` | Empty: MusicKit needs no entitlement. iCloud/CloudKit entitlements are added only if sync is built (on hold, decision 33; docs/CROSS_DEVICE.md §8) |

Setup, building, signing, releasing and verifying UI: [docs/DEVELOPMENT.md](../docs/DEVELOPMENT.md).

UI layout and copy conventions: [AGENTS.md](../AGENTS.md#ui-conventions-for-future-agents). iPhone settings and onboarding use platform-specific presentation in `Sources/MelodiniqUI/PhoneSettings.swift` and `OnboardingView.swift`; keep account and playback logic behind `AppCore` / `AccountsActions`.
