#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
CHECK_DIR="$(mktemp -d -t sicgo-video-check)"
trap 'rm -rf "$CHECK_DIR"' EXIT
sources=()
for source in Sources/SicGo/*.swift; do
    [[ "$source" == */App.swift ]] || sources+=("$source")
done
xcrun swiftc -parse-as-library "${sources[@]}" Tests/VideoChecks.swift -o "$CHECK_DIR/checks"
"$CHECK_DIR/checks"
