#!/usr/bin/env zsh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
app_dir="$HOME/Applications/HeatWatch.app"
contents_dir="$app_dir/Contents"
macos_dir="$contents_dir/MacOS"

cd "$project_dir"
swift build -c release

rm -rf "$app_dir"
mkdir -p "$macos_dir"
cp ".build/release/HeatWatch" "$macos_dir/HeatWatch"
cp "Info.plist" "$contents_dir/Info.plist"
chmod 755 "$macos_dir/HeatWatch"

echo "$app_dir"
