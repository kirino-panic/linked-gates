#!/bin/zsh
# Build, install and launch the throwaway iOS playback spike on the connected iPhone, or pull its logs.
#   scripts/spike-ios.sh          generate, build, install, launch
#   scripts/spike-ios.sh pull     copy the app's Documents/*.jsonl into logs/ios-spike/
set -euo pipefail
root="${0:A:h:h}"
cd "$root"
bundle=$(sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER *= *//p' App/Local.xcconfig)
udid="${SPIKE_DEVICE:-$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /(available|connected)/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]+-[0-9A-F]+$/) {print $i; exit}}')}"
[[ -n "$udid" ]] || { echo "no available iPhone found (unlock it, plug it in, tap Trust)"; exit 1; }

if [[ "${1:-}" == pull ]]; then
  mkdir -p logs/ios-spike
  xcrun devicectl device info files --device "$udid" --domain-type appDataContainer --domain-identifier "$bundle" --subdirectory Documents 2>&1 | grep -o 'spike-[^ ]*\.jsonl' | sort -u | while read -r f; do
    xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer --domain-identifier "$bundle" --source "Documents/$f" --destination "logs/ios-spike/$f"
  done
  ls -l logs/ios-spike
  exit 0
fi

cd Tools/IOSPlaybackSpike
xcodegen generate
xcodebuild -project IOSPlaybackSpike.xcodeproj -scheme IOSPlaybackSpike -configuration Debug -destination "id=$udid" \
  -derivedDataPath "$root/build/ios-spike" -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
app="$root/build/ios-spike/Build/Products/Debug-iphoneos/PlaybackSpike.app"
xcrun devicectl device install app --device "$udid" "$app"
xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle"
