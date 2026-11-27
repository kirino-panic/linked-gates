#!/bin/zsh
# Developer ID release: archive -> export (Developer ID signed) -> verify -> notarize -> staple -> DMG.
# Signs with YOUR Apple Developer account: needs your own App/Local.xcconfig (bundle ID + team; docs/DEVELOPMENT.md) and
# scripts/build-adapter.sh to have been run once. Nothing here names a team or certificate.
#
# One-time notarization setup (stores credentials in your Keychain; nothing is written to the repo):
#   xcrun notarytool store-credentials lgair-notary
# It asks for your Apple ID, team ID and an app-specific password (create one at account.apple.com -> Sign-In and Security).
# Override the profile name with NOTARY_PROFILE=...; skip notarization with SKIP_NOTARIZE=1.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/check-signing.sh
PROFILE="${NOTARY_PROFILE:-lgair-notary}"
OUT=build/release
rm -rf $OUT build/LinkedGateAIR.xcarchive; mkdir -p $OUT

# Developer ID export options, generated from your (untracked) App/Local.xcconfig so no personal values live in the repo.
TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' App/Local.xcconfig 2>/dev/null | tr -d ' \r' | head -1)
[[ -n "$TEAM" ]] || { echo "Set DEVELOPMENT_TEAM in App/Local.xcconfig (see App/Local.xcconfig.example)."; exit 1; }
cat > build/ExportOptions-DeveloperID.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>destination</key><string>export</string>
</dict></plist>
PLIST

echo "==> archive"
(cd App && xcodegen generate >/dev/null && xcodebuild archive -project LinkedGateAIR.xcodeproj -scheme LinkedGateAIR -configuration Release \
  -archivePath ../build/LinkedGateAIR.xcarchive -derivedDataPath ../build/xcode-release -allowProvisioningUpdates 2>&1 | grep -E "^\*\* ARCHIVE|error: ")

echo "==> export (Developer ID)"
xcodebuild -exportArchive -archivePath build/LinkedGateAIR.xcarchive -exportPath $OUT -exportOptionsPlist build/ExportOptions-DeveloperID.plist \
  -allowProvisioningUpdates 2>&1 | grep -E "^\*\* EXPORT|error: "
APP="$OUT/Linked Gate AIR.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")

echo "==> verify signature"
codesign --verify --deep --strict --verbose=1 "$APP"
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E "Authority=Developer ID Application|TeamIdentifier|flags"
for f in "$APP/Contents/Resources/adapter/build/MediaRemoteAdapter.framework" "$APP/Contents/Resources/adapter/build/MediaRemoteAdapterTestClient"; do
  info=$(codesign -dv --verbose=2 "$f" 2>&1)    # captured first: `| grep -q` would SIGPIPE codesign and trip pipefail
  [[ "$info" == *"Authority=Developer ID Application"* ]] || { echo "nested code not signed with Developer ID: $f"; exit 1; }
done

if [[ -n "${SKIP_NOTARIZE:-}" ]]; then echo "==> notarization skipped (SKIP_NOTARIZE)"; exit 0; fi
if ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  echo "No notarization profile '$PROFILE'. Run:  xcrun notarytool store-credentials $PROFILE"; exit 2
fi

echo "==> notarize (waits for Apple; usually a few minutes)"
ditto -c -k --keepParent "$APP" $OUT/LinkedGateAIR-notarize.zip
xcrun notarytool submit $OUT/LinkedGateAIR-notarize.zip --keychain-profile "$PROFILE" --wait | tee $OUT/notarytool.log
grep -q "status: Accepted" $OUT/notarytool.log || { echo "notarization was not accepted; see: xcrun notarytool log <id> --keychain-profile $PROFILE"; exit 1; }
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

echo "==> Gatekeeper assessment"
spctl -a -t exec -vv "$APP"

echo "==> disk image"
DMG=$OUT/Linked-Gate-AIR-$VERSION.dmg
STAGE=$OUT/dmg-stage; mkdir -p $STAGE; cp -R "$APP" $STAGE/; ln -s /Applications $STAGE/Applications
hdiutil create -volname "Linked Gate AIR" -srcfolder $STAGE -ov -format UDZO $DMG >/dev/null
codesign --force --sign "Developer ID Application" $DMG 2>/dev/null || echo "(DMG left unsigned: signing it needs a local Developer ID identity)"
xcrun notarytool submit $DMG --keychain-profile "$PROFILE" --wait | tee -a $OUT/notarytool.log | tail -3
xcrun stapler staple $DMG || true
echo "done: $DMG"
