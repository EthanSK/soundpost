#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p dist
swiftc -swift-version 5 -parse-as-library -warnings-as-errors Sources/SoundpostClient/PlaybackClient.swift Integration/PlaybackClientTool.swift -o dist/PlaybackClientTool
swiftc -swift-version 5 -parse-as-library -enable-testing -emit-module -emit-library -static -module-name SoundpostClient Sources/SoundpostClient/*.swift Sources/SoundpostClient/Filters/*.swift -o dist/libSoundpostClient.a
swiftc -swift-version 5 -parse-as-library -I dist Sources/SoundpostKit/*.swift dist/libSoundpostClient.a Integration/PlaybackServiceTests.swift -lbsm -o dist/PlaybackServiceTests
fixture=$(mktemp -d "$PWD/dist/XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
dist/PlaybackServiceTests "$PWD/dist/PlaybackClientTool" "$fixture"
