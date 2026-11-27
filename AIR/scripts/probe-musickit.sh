#!/bin/zsh
# Rebuilds the signed app, runs its native-MusicKit probe (system "Allow" sheet appears the first time), prints the verdict.
# Needs your own App/Local.xcconfig (bundle ID + team): see docs/DEVELOPMENT.md, "Signing with your own account".
set -e
cd "$(dirname "$0")/.."
scripts/check-signing.sh
cd App
xcodegen generate >/dev/null
xcodebuild -project LinkedGateAIR.xcodeproj -scheme LinkedGateAIR -configuration Debug -derivedDataPath ../build/xcode -allowProvisioningUpdates build 2>&1 | grep -E "^\*\* BUILD|error:" || true
APP="../build/xcode/Build/Products/Debug/Linked Gate AIR.app"
echo "signed as: $(codesign -dv "$APP" 2>&1 | grep -E 'Identifier=|TeamIdentifier=' | tr '\n' ' ')"
REPORT="$HOME/Library/Application Support/Linked Gate AIR/musickit-probe.txt"
rm -f "$REPORT"; pkill -x "Linked Gate AIR" || true
open -n "$APP" --args --probe-musickit
for i in {1..45}; do [[ -f "$REPORT" ]] && break; sleep 2; done
echo "---"; cat "$REPORT" 2>/dev/null || echo "no report (did the Allow sheet get dismissed?)"
pkill -x "Linked Gate AIR" || true
