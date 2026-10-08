# iOS playback spike (throwaway)

Answers the device questions in `docs/CROSS_DEVICE.md` §5 step 0 and `docs/PORTABILITY.md` §9 step 2. It logs what the **system Music player**
reports (now-playing item, state, position, repeat mode, app lifecycle) to `Documents/spike-<time>.jsonl`, one JSON object per line, plus a
1 s heartbeat so suspension shows up as a gap. It does not scrobble, call any server or read any secret.

Run: `scripts/spike-ios.sh` (generates the project, builds for the connected iPhone, installs, launches).
Pull logs: `scripts/spike-ios.sh pull` (copies them to `logs/ios-spike/`, which is git-ignored).
Uses the real bundle ID, so installing it replaces nothing on the Mac but shares the App ID with the Mac app.
