#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
if [[ $# -gt 1 ]]; then
    printf 'Usage: %s [new-output-directory]\n' "$0" >&2
    exit 2
fi
output="${1:-$root/dist/fetchr-local}"
if [[ -e "$output" || -L "$output" ]]; then
    printf 'Output already exists: %s\n' "$output" >&2
    exit 1
fi
workspace="$(mktemp -d -t fetchr-build)"
trap 'rm -rf "$workspace"' EXIT
/usr/bin/xcodebuild -project "$root/fetchr.xcodeproj" -scheme fetchr \
    -destination 'generic/platform=macOS' -configuration Release \
    -derivedDataPath "$workspace/Build" ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO build
app="$workspace/Build/Build/Products/Release/fetchr.app"
executable="$app/Contents/MacOS/fetchr"
manifest="$app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$manifest")" = com.mikaelkalesaran.fetchr
test "$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$manifest")" = 14.0
test -f "$app/Contents/Resources/Notices.txt"
test -f "$app/Contents/Resources/AppIcon.icns"
architectures="$(/usr/bin/lipo -archs "$executable")"
for architecture in arm64 x86_64; do
    case " $architectures " in
        *" $architecture "*) ;;
        *) printf 'Missing architecture: %s\n' "$architecture" >&2; exit 1 ;;
    esac
    /usr/bin/xcrun vtool -arch "$architecture" -show-build "$executable"
done
/usr/bin/otool -L "$executable"
/usr/bin/codesign --force --sign - --options runtime --timestamp=none "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
/usr/bin/codesign -d --verbose=4 "$app"
mkdir -p "$(dirname "$output")"
mkdir "$output"
/usr/bin/ditto "$app" "$output/fetchr.app"
/usr/bin/codesign --verify --deep --strict "$output/fetchr.app"
printf 'Built %s/fetchr.app\n' "$output"
