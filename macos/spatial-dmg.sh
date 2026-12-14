#!/bin/bash
set -euo pipefail

binary=${1:?Expected the Apple Silicon executable}
version=${2:?Expected the four-component fork version}
output=${3:?Expected an output directory}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[1-9][0-9]*$ ]]
[[ $(lipo -archs "$binary") == arm64 ]]
mkdir -p "$output"
output=$(cd "$output" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

here=$(cd "$(dirname "$0")" && pwd)
"$here/bundle.sh" "$binary" "${version%.*}" "$scratch"
app="$scratch/ytm-rs.app"
ln -s /Applications "$scratch/Applications"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --strict "$app"

dmg="$output/ytm-rs-setup-$version-macos-aarch64.dmg"
hdiutil create -quiet -srcfolder "$scratch" -volname 'YT Music Spatial' -format UDZO "$dmg"
hdiutil verify -quiet "$dmg"
