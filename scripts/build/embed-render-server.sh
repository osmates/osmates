#!/bin/sh
# RenderServer.app: virglrenderer's render server with the libraries it opens, and the slots that start it, each in a
# container of its own, signed for App Sandbox (ADR-0254, ADR-0255). Xcode's identity signs it; a build that signs
# nothing, and the tests, do it ad hoc.
# Usage: scripts/build/embed-render-server.sh <Frameworks> <RenderServer.app> [bundle identifier]
set -eu

if [ $# -lt 2 ] || [ $# -gt 3 ]; then
    echo "usage: $0 <Frameworks> <RenderServer.app> [bundle identifier]" >&2
    exit 64
fi
frameworks=$1
app=$2
configuration=$(cd "$(dirname "$0")/../.." && pwd)/Configs/RenderServer
identifier=${3:-$(plutil -extract CFBundleIdentifier raw -o - "$configuration/Info.plist")}
minimum=$(plutil -extract LSMinimumSystemVersion raw -o - "$configuration/Info.plist")
# RenderServer.slotCount in OSMatesPlatform.
slots=16
identity=-
[ "${CODE_SIGNING_ALLOWED:-NO}" = NO ] || identity=${EXPANDED_CODE_SIGN_IDENTITY:--}

# Library validation, the hardened runtime's, needs a team, which an ad hoc signature has none of. The release's export
# signs again, with a timestamp.
sign() {
    if [ "$identity" = - ]; then
        codesign --force --sign - --timestamp=none "$@"
    else
        codesign --force --sign "$identity" --timestamp=none --options runtime "$@"
    fi
}

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
plutil -replace CFBundleIdentifier -string "$identifier" -o "$app/Contents/Info.plist" "$configuration/Info.plist"
cp "$frameworks/RenderServer/kosmickrisp_icd.json" "$app/Contents/Resources/"
cp "$frameworks/RenderServer/virgl_render_server" "$app/Contents/MacOS/"
# DXMT is there once `make dxmt` ran; without it the render server runs no Direct3D.
for library in "$frameworks"/libvulkan.xcframework/macos-arm64/libvulkan.1.dylib \
    "$frameworks"/libvulkan_kosmickrisp.xcframework/macos-arm64/libvulkan_kosmickrisp.dylib \
    "$frameworks"/libdxmt-native.xcframework/macos-arm64/libdxmt-native.dylib; do
    if [ ! -e "$library" ] && [ "${library##*/}" = libdxmt-native.dylib ]; then continue; fi
    cp "$library" "$app/Contents/Frameworks/"
    sign "$app/Contents/Frameworks/${library##*/}"
done

xcrun clang -arch arm64 -mmacosx-version-min="$minimum" -Os -Wall -Werror -c "$configuration/Slot.c" -o "$work/slot.o"
slot=1
while [ "$slot" -le "$slots" ]; do
    plutil -create xml1 "$work/slot-$slot.plist"
    plutil -insert CFBundleIdentifier -string "$identifier.$slot" "$work/slot-$slot.plist"
    xcrun clang -arch arm64 -mmacosx-version-min="$minimum" "$work/slot.o" -o "$app/Contents/MacOS/slot-$slot" \
        -Wl,-sectcreate,__TEXT,__info_plist,"$work/slot-$slot.plist"
    sign --identifier "$identifier.$slot" --entitlements "$configuration/Slot.entitlements" \
        "$app/Contents/MacOS/slot-$slot"
    slot=$((slot + 1))
done
sign --entitlements "$configuration/Server.entitlements" "$app"
