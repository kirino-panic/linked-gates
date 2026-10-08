#!/bin/zsh
# CloudKit feasibility probe (docs/CROSS_DEVICE.md §4/§7). Builds Tools/CloudKitProbe, runs it OUTSIDE Xcode, prints the verdict.
#   scripts/probe-cloudkit.sh dev    development-signed build (checks the portal setup works at all)
#   scripts/probe-cloudkit.sh devid  Developer ID export (the real question); NOTARIZE=1 also notarizes + staples first
# Needs the throwaway App ID + container from Tools/CloudKitProbe/README.md.
set -euo pipefail
cd "$(dirname "$0")/../Tools/CloudKitProbe"
MODE="${1:-dev}"
REPORT="$HOME/Library/Application Support/melodiniq/cloudkit-probe.txt"
xcodegen generate >/dev/null
OUT=../../build/cloudkit-probe; rm -rf $OUT; mkdir -p $OUT
if [[ "$MODE" == dev ]]; then
  xcodebuild -project CloudKitProbe.xcodeproj -scheme CloudKitProbe -configuration Debug -derivedDataPath $OUT/dd -allowProvisioningUpdates build 2>&1 | grep -E "^\*\* BUILD|error:" || true
  APP=$OUT/dd/Build/Products/Debug/CloudKitProbe.app
else
  TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' ../../App/Local.xcconfig | tr -d ' \r' | head -1)
  cat > $OUT/Export.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>method</key><string>developer-id</string><key>teamID</key><string>$TEAM</string>
<key>signingStyle</key><string>automatic</string><key>destination</key><string>export</string></dict></plist>
PLIST
  xcodebuild archive -project CloudKitProbe.xcodeproj -scheme CloudKitProbe -configuration Release -archivePath $OUT/p.xcarchive -derivedDataPath $OUT/dd -allowProvisioningUpdates 2>&1 | grep -E "^\*\* ARCHIVE|error:" || true
  xcodebuild -exportArchive -archivePath $OUT/p.xcarchive -exportPath $OUT/export -exportOptionsPlist $OUT/Export.plist -allowProvisioningUpdates 2>&1 | grep -E "^\*\* EXPORT|error:" || true
  APP=$OUT/export/CloudKitProbe.app
  if [[ -n "${NOTARIZE:-}" ]]; then
    ditto -c -k --keepParent $APP $OUT/n.zip
    xcrun notarytool submit $OUT/n.zip --keychain-profile "${NOTARY_PROFILE:-melodiniq-notary}" --wait | tee $OUT/notary.log
    grep -q "status: Accepted" $OUT/notary.log && xcrun stapler staple $APP
  fi
fi
echo "--- signature"; codesign -dv --verbose=2 $APP 2>&1 | grep -E "Authority=|TeamIdentifier|flags" || true
echo "--- entitlements"; codesign -d --ent :- $APP 2>/dev/null | plutil -p - || true
echo "--- profile"; [[ -f $APP/Contents/embedded.provisionprofile ]] && echo "embedded.provisionprofile present" || echo "NO embedded profile"
rm -f "$REPORT"; pkill -x CloudKitProbe || true
open -n $APP
for i in {1..30}; do [[ -f "$REPORT" ]] && break; sleep 2; done
echo "--- report"; cat "$REPORT" 2>/dev/null || { echo "no report: app did not run (check: /usr/bin/log show --last 2m --predicate 'process == \"amfid\" OR process == \"taskgated-helper\"' --style compact)"; }
pkill -x CloudKitProbe || true
