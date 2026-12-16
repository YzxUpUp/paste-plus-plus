#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
project="$PWD"
stage="$(mktemp -d "$project/.paste-build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Paste++.app"

default_local_identity="Paste++ Local"
sign_identity="${PASTEPLUSPLUS_SIGN_IDENTITY:-}"
if [[ -z "$sign_identity" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$default_local_identity\""; then
        sign_identity="$default_local_identity"
    else
        sign_identity="-"
    fi
fi

iconset="$stage/AppIcon.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z "$size" "$size" Assets/AppIcon.png \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$double" "$double" Assets/AppIcon.png \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

cp Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist" >/dev/null
xcrun swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx14.0" \
    Sources/*.swift -o "$app/Contents/MacOS/PastePlusPlus"
codesign --force --sign "$sign_identity" "$app"
codesign --verify --strict "$app"
printf 'Signed with: %s\n' "$sign_identity" >&2

executable="$project/Paste++.app/Contents/MacOS/PastePlusPlus"
running_pids() {
    ps -eo pid=,command= | awk -v target="$executable" '
        {
            pid = $1
            sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
            if ($0 == target) print pid
        }
    '
}

was_running=0
if [[ "${PASTEPLUSPLUS_NO_RESTART:-0}" != "1" ]] && [[ -n "$(running_pids)" ]]; then
    was_running=1
    osascript -e 'tell application id "local.pasteplusplus.app" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do
        if [[ -z "$(running_pids)" ]]; then
            break
        fi
        sleep 0.5
    done
    remaining="$(running_pids)"
    if [[ -n "$remaining" ]]; then
        kill $remaining >/dev/null 2>&1 || true
        sleep 0.5
    fi
fi

if [[ -e "$project/Paste++.app" ]]; then
    mv "$project/Paste++.app" "$stage/previous.app"
fi
if ! mv "$app" "$project/Paste++.app"; then
    if [[ -e "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$project/Paste++.app"
    fi
    exit 1
fi

if [[ "$was_running" == "1" ]]; then
    open -g "$project/Paste++.app"
    printf 'Restarted: %s\n' "$project/Paste++.app" >&2
fi
printf '%s\n' "$project/Paste++.app"
