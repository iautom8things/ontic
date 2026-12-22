#!/bin/bash
set -euo pipefail
: "${SIGN_IDENTITY:?Developer ID Application identity required}"
: "${NOTARY_PROFILE:?notarytool keychain profile required}"
root=$(cd "$(dirname "$0")/.." && pwd)
version=$(sed -nE 's/^ +version: "([^"]+)",$/\1/p' "$root/mix.exs")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?$ ]]
out="$root/tmp/Ontic-$version-$(uname -m).app.zip"
mkdir -p "$root/tmp"
dir=$(mktemp -d "$root/tmp/notary.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
"$root/bin/ontic-app-install" --dest "$dir" --no-register
app="$dir/Ontic.app"
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "$dir/submission.zip"
xcrun notarytool submit "$dir/submission.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"
ditto -c -k --keepParent "$app" "$dir/stapled.zip"
mv "$dir/stapled.zip" "$out"
echo "$out"
