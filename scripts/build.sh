#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
swift build -c release -j 3
bin=$(swift build -c release --show-bin-path)
app="$PWD/dist/Soundpost.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
install -m755 "$bin/Soundpost" "$bin/soundpostctl" "$app/Contents/MacOS/"
install -m644 LICENSE LICENSING.md "$app/Contents/Resources/"
install -m644 scripts/Info.plist "$app/Contents/Info.plist"
identity="${SOUNDPOST_SIGNING_IDENTITY:--}"
opts=()
if [[ "$identity" != '-' ]]; then opts=(--timestamp --options runtime); fi
codesign --force --sign "$identity" "${opts[@]}" "$app/Contents/MacOS/soundpostctl"
codesign --force --sign "$identity" "${opts[@]}" "$app"
codesign --verify --strict --deep "$app"
