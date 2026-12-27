#!/bin/bash
set -euo pipefail
if [[ $# != 2 ]]; then
    printf 'Usage: %s /path/to/fetchr.app /path/to/new-image.dmg\n' "$0" >&2
    exit 2
fi
app="$1"
image="$2"
case "$image" in /*.dmg) ;; *) printf 'Use an absolute .dmg output path.\n' >&2; exit 2 ;; esac
test "$(basename "$app")" = fetchr.app
test ! -L "$app"
test ! -e "$image"
test ! -L "$image"
test ! -e "$image.sha256"
test ! -L "$image.sha256"
/usr/bin/codesign --verify --deep --strict "$app"
app="$(cd "$(dirname "$app")" && pwd -P)/fetchr.app"
plist="$app/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" = com.mikaelkalesaran.fetchr
workspace="$(mktemp -d -t fetchr-package)"
trap 'rm -rf "$workspace"' EXIT
stage="$workspace/stage"
mkdir "$stage"
# Audit the app payload before copying the sole build product into the image.
/usr/bin/find "$app/Contents" -print0 > "$workspace/payload"
while IFS= read -r -d '' item; do
    case "${item#"$app/"}" in
        Contents|Contents/Info.plist|Contents/PkgInfo|Contents/MacOS|Contents/MacOS/fetchr|\
        Contents/Resources|Contents/Resources/AppIcon.icns|Contents/Resources/Assets.car|\
        Contents/Resources/Notices.txt|Contents/_CodeSignature|Contents/_CodeSignature/CodeResources) ;;
        *) printf 'Unexpected app payload: %s\n' "${item#"$app/"}" >&2; exit 1 ;;
    esac
    test ! -L "$item"
done < "$workspace/payload"
/usr/bin/ditto "$app" "$stage/fetchr.app"
ln -s /Applications "$stage/Applications"
/usr/bin/hdiutil create -quiet -srcfolder "$stage" -volname "fetchr $version" -fs APFS -format UDZO "$workspace/local.dmg"
/usr/bin/hdiutil verify -quiet "$workspace/local.dmg"
mkdir -p "$(dirname "$image")"
# Use a noclobber write in the destination filesystem.
(set -C; cat "$workspace/local.dmg" > "$image")
(
    cd "$(dirname "$image")"
    set -C
    /usr/bin/shasum -a 256 "$(basename "$image")" > "$(basename "$image").sha256"
)
printf 'Packaged %s\n' "$image"
