# App/ (Xcode shell)

One thin macOS app target over the Swift package one level up; all logic lives there (`AppCore` in `AIRCore`, screens in `AIRUI`, ...).
The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) and is not committed.

| Path | What |
|---|---|
| `project.yml` | Target `LinkedGateAIR` (macOS menu-bar app, product `Linked Gate AIR.app`) |
| `Sources/` | Mac shell: `LinkedGateAIRApp`, `AppController` (menu bar, launch at login, the `--open-history` / `--probe-*` developer flags) |
| `Base.xcconfig` | Ad-hoc signing defaults with a placeholder bundle ID; includes the untracked `Local.xcconfig` |
| `Local.xcconfig.example` | Copy to `Local.xcconfig` and put **your own** bundle ID and team in it (docs/DEVELOPMENT.md, "Signing with your own account") |
| `LinkedGateAIR.entitlements` | Empty: MusicKit needs no entitlement |

Setup, building, signing, releasing and verifying UI: [docs/DEVELOPMENT.md](../docs/DEVELOPMENT.md).

UI layout and copy conventions: [AGENTS.md](../AGENTS.md#ui-conventions-for-future-agents). Keep account and playback logic behind `AppCore` / `AccountsActions`.
