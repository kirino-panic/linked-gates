#!/bin/zsh
# Checks that YOUR signing values are in place before a signed build. Linked Gate AIR ships no certificate, team or bundle ID:
# every build is signed with the Apple Developer account of whoever builds it (docs/DEVELOPMENT.md, "Signing with your own account").
#
#   scripts/check-signing.sh
#
# Missing bundle ID or team: an error. A missing certificate is only a warning: with -allowProvisioningUpdates Xcode creates the
# Apple Development certificate itself, and the Developer ID export in scripts/release.sh can use Xcode's cloud-managed signing.
#
# Reads App/Local.xcconfig (untracked) and lists code-signing identities with `security find-identity`, which reads certificate
# metadata only: it never touches private keys and never shows a Keychain prompt.
set -euo pipefail
cd "$(dirname "$0")/.."
LOCAL=App/Local.xcconfig
fail() { echo "signing check: $1" >&2; exit 1; }

[[ -f $LOCAL ]] || fail "no $LOCAL. Copy App/Local.xcconfig.example to $LOCAL and fill in your own bundle ID and team ID."
val() { sed -n "s/^$1 *= *//p" $LOCAL | tr -d ' \r' | head -1 }
BUNDLE=$(val PRODUCT_BUNDLE_IDENTIFIER); TEAM=$(val DEVELOPMENT_TEAM)

[[ -n $BUNDLE ]] || fail "PRODUCT_BUNDLE_IDENTIFIER is empty in $LOCAL."
[[ $BUNDLE != com.example.* ]] || fail "PRODUCT_BUNDLE_IDENTIFIER is still the example ($BUNDLE). Use an App ID you registered, with the MusicKit App Service enabled."
[[ -n $TEAM ]] || fail "DEVELOPMENT_TEAM is empty in $LOCAL."
[[ $TEAM != ABCDE12345 ]] || fail "DEVELOPMENT_TEAM is still the example value. Use your own team ID (developer.apple.com -> Membership details)."
[[ $TEAM =~ '^[A-Z0-9]{10}$' ]] || fail "DEVELOPMENT_TEAM '$TEAM' is not a 10-character team ID."

IDS=$(security find-identity -v -p codesigning 2>/dev/null || true)
for kind in "Apple Development" "Developer ID Application"; do
  [[ $IDS == *"\"$kind:"*"($TEAM)\""* ]] ||
    echo "signing check: note: no local \"$kind\" certificate for team $TEAM (Xcode can create or cloud-manage it; see docs/DEVELOPMENT.md)." >&2
done

echo "signing check: OK (bundle $BUNDLE, team $TEAM)"
