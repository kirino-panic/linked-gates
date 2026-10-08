#!/bin/zsh
# Rebuilds the signed app, runs its native-MusicKit probe (system "Allow" sheet appears the first time), prints the verdict.
# Needs App/Local.xcconfig (bundle ID + team). See App/README.md.
set -e
cd "$(dirname "$0")/../App"
xcodegen generate >/dev/null
xcodebuild -project Melodiniq.xcodeproj -scheme Melodiniq -configuration Debug -derivedDataPath ../build/xcode -allowProvisioningUpdates build 2>&1 | grep -E "^\*\* BUILD|error:" || true
APP=../build/xcode/Build/Products/Debug/Melodiniq.app
echo "signed as: $(codesign -dv $APP 2>&1 | grep -E 'Identifier=|TeamIdentifier=' | tr '\n' ' ')"
REPORT="$HOME/Library/Application Support/melodiniq/musickit-probe.txt"
rm -f "$REPORT"; pkill -x Melodiniq || true
open -n $APP --args --probe-musickit
for i in {1..45}; do [[ -f "$REPORT" ]] && break; sleep 2; done
echo "---"; cat "$REPORT" 2>/dev/null || echo "no report (did the Allow sheet get dismissed?)"
pkill -x Melodiniq || true
