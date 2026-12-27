#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
build="${SOUNDPOST_BUILD_DIR:-$PWD/.build.noindex}"
output="${SOUNDPOST_OUTPUT_DIR:-$PWD/dist}"
swift build --scratch-path "$build" -c release -j 3
bin=$(swift build --scratch-path "$build" -c release --show-bin-path)
app="$output/Soundpost.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
install -m755 "$bin/Soundpost" "$bin/soundpostctl" "$app/Contents/MacOS/"
install -m644 LICENSE LICENSING.md "$app/Contents/Resources/"
install -m644 scripts/Info.plist "$app/Contents/Info.plist"
icons="$output/Soundpost.iconset"
mkdir -p "$icons"
sips -s format png docs/mark.svg --out "$output/mark.png" >/dev/null
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$output/mark.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size*2))" "$((size*2))" "$output/mark.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/Soundpost.icns"
identity="${SOUNDPOST_SIGNING_IDENTITY:--}"
opts=()
if [[ "$identity" != '-' ]]; then opts=(--timestamp --options runtime); fi
codesign --force --sign "$identity" "${opts[@]}" "$app/Contents/MacOS/soundpostctl"
codesign --force --sign "$identity" "${opts[@]}" "$app"
codesign --verify --strict --deep "$app"
