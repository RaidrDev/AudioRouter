#!/bin/bash
# Fails if the code that runs on the audio thread allocates memory. Plays and captures nothing.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
swiftc -O -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macos14.4" \
  -import-objc-header Sources/AudioRouter/AudioRouter-Bridging-Header.h \
  Tests/Realtime/AllocationCheck.swift Sources/AudioRouter/{AudioRenderer,AppEqualizer,EqualizerSettings}.swift \
  -o build/allocation-check
build/allocation-check
