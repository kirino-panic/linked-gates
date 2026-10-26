# iOS playback spike (throwaway)

Answered the iOS device questions (results: FINDINGS.md "iOS device spike" and the runs after it; summary in `docs/PORTABILITY.md` §2 and §7). Kept for re-checks; new device recordings should use the real app (`scripts/ios-app.sh record`). It logs what the **system Music player**
reports (now-playing item, state, position, repeat mode, app lifecycle) to `Documents/spike-<time>.jsonl`, one JSON object per line, plus a
1 s heartbeat so suspension shows up as a gap. It does not scrobble, call any server or read any secret.

Run: `scripts/spike-ios.sh` (generates the project, builds for the connected iPhone, installs, launches).
Pull logs: `scripts/spike-ios.sh pull` (copies them to `logs/ios-spike/`, which is git-ignored).
Uses the real bundle ID, so installing it replaces nothing on the Mac but shares the App ID with the Mac app.
