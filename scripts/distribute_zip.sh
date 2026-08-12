#!/usr/bin/env zsh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
app_dir="$HOME/Applications/HeatWatch.app"
dist_dir="$project_dir/dist"
version="${HEATWATCH_VERSION:-1.0.0}"
identity="${DEVELOPER_ID_APPLICATION:-}"
profile="${NOTARY_PROFILE:-heatwatch-notary}"

if [[ -z "$identity" ]]; then
  identity="$(security find-identity -v -p codesigning | awk -F '"' '/Developer ID Application/ { print $2; exit }')"
fi

if [[ -z "$identity" ]]; then
  cat >&2 <<'EOF'
No Developer ID Application certificate was found.

Install one from Apple Developer > Certificates, then either rerun this script
or set:

  export DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)"

EOF
  exit 2
fi

if ! security find-generic-password -s "$profile" >/dev/null 2>&1; then
  cat >&2 <<EOF
No notarytool keychain profile named "$profile" was found.

Create it once with:

  xcrun notarytool store-credentials "$profile" \\
    --apple-id "YOUR_APPLE_ID" \\
    --team-id "YOUR_TEAM_ID" \\
    --password "APP_SPECIFIC_PASSWORD"

Or set NOTARY_PROFILE to an existing profile name.

EOF
  exit 3
fi

mkdir -p "$dist_dir"
rm -f "$dist_dir"/HeatWatch*.zip "$dist_dir"/HeatWatch*.sha256

pkill -x HeatWatch 2>/dev/null || true

"$project_dir/scripts/build_app.sh" >/dev/null

xattr -cr "$app_dir"

codesign --force --options runtime --timestamp \
  --sign "$identity" \
  "$app_dir"

codesign --verify --deep --strict --verbose=4 "$app_dir"

unsigned_zip="$dist_dir/HeatWatch-${version}-signed.zip"
notarized_zip="$dist_dir/HeatWatch-${version}-notarized.zip"

ditto -c -k --keepParent --sequesterRsrc "$app_dir" "$unsigned_zip"

xcrun notarytool submit "$unsigned_zip" \
  --keychain-profile "$profile" \
  --wait

xcrun stapler staple "$app_dir"
xcrun stapler validate "$app_dir"
spctl --assess --type execute --verbose=4 "$app_dir"

ditto -c -k --keepParent --sequesterRsrc "$app_dir" "$notarized_zip"
shasum -a 256 "$notarized_zip" > "$notarized_zip.sha256"

echo "$notarized_zip"
cat "$notarized_zip.sha256"
