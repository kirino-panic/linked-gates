#!/bin/zsh
# Build, install and launch the iPhone app (target MelodiniqPhone) on the connected iPhone.
#   scripts/ios-app.sh                 build, install, launch
#   scripts/ios-app.sh record          same, launched with `-recordSessions YES` (writes Documents/session-*.jsonl)
#   scripts/ios-app.sh pull            copy the app's Documents/session-*.jsonl into logs/ios-sessions/
# Installing replaces the iOS device spike (same bundle ID), keeping its data container.
set -euo pipefail
root="${0:A:h:h}"
cd "$root"
bundle=$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER *= *//p' App/Local.xcconfig)
udid="${IOS_DEVICE:-$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /(available|connected)/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]+-[0-9A-F]+$/) {print $i; exit}}')}"
[[ -n "$udid" ]] || { echo "no available iPhone found (unlock it, plug it in, tap Trust)"; exit 1; }

if [[ "${1:-}" == pull ]]; then
  mkdir -p logs/ios-sessions
  xcrun devicectl device info files --device "$udid" --domain-type appDataContainer --domain-identifier "$bundle" --subdirectory Documents 2>&1 | grep -o 'session-[^ ]*\.jsonl' | sort -u | while read -r f; do
    xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer --domain-identifier "$bundle" --source "Documents/$f" --destination "logs/ios-sessions/$f"
  done
  ls -l logs/ios-sessions
  exit 0
fi

(cd App && xcodegen generate)
xcodebuild -project App/Melodiniq.xcodeproj -scheme MelodiniqPhone -configuration Debug -destination "id=$udid" \
  -derivedDataPath "$root/build/xcode-ios" -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
app="$root/build/xcode-ios/Build/Products/Debug-iphoneos/Melodiniq.app"
xcrun devicectl device install app --device "$udid" "$app"
if [[ "${1:-}" == record ]]; then
  xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle" -- -recordSessions YES
else
  xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle"
fi
