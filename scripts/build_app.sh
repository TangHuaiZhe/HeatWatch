#!/usr/bin/env zsh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
app_dir="$HOME/Applications/HeatWatch.app"
derived_dir="$project_dir/.build/xcode-derived"
built_app="$derived_dir/Build/Products/Release/HeatWatch.app"

cd "$project_dir"
xcodebuild \
  -project HeatWatch.xcodeproj \
  -scheme HeatWatch \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "$derived_dir" \
  build

pkill -x HeatWatch 2>/dev/null || true
rm -rf "$app_dir"
ditto "$built_app" "$app_dir"

echo "$app_dir"
