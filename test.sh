#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
stage="$(mktemp -d "${TMPDIR:-/tmp}/paste-test.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

xcrun swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx14.0" \
    Sources/History.swift Sources/ClipStore.swift Sources/HotKey.swift Sources/Clipboard.swift Sources/PreviewMatches.swift Tests/PastePlusPlusTests.swift \
    -o "$stage/PastePlusPlusTests"

"$stage/PastePlusPlusTests"
