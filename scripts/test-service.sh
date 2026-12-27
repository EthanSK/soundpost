#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p dist
swiftc -swift-version 5 -parse-as-library -warnings-as-errors Sources/SoundpostClient/PlaybackClient.swift Integration/PlaybackClientTool.swift -o dist/PlaybackClientTool
swiftc -swift-version 5 -parse-as-library -enable-testing -emit-module -emit-library -static -module-name SoundpostClient Sources/SoundpostClient/*.swift Sources/SoundpostClient/Filters/*.swift -o dist/libSoundpostClient.a
swiftc -swift-version 5 -parse-as-library -I dist Sources/SoundpostKit/*.swift dist/libSoundpostClient.a Integration/PlaybackServiceTests.swift -lbsm -o dist/PlaybackServiceTests
# Keep socket paths short even inside a Fleet job. Found and fixed by GPT-6.3 Astra.
temp_root=$(getconf DARWIN_USER_TEMP_DIR)
[[ -n "$temp_root" && -d "$temp_root" ]]
fixture=$(mktemp -d "${temp_root%/}/sp.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
dist/PlaybackServiceTests "$PWD/dist/PlaybackClientTool" "$fixture"
