#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

CACHE="${SESSION_DESK_CACHE_DIR:-$PWD/.build-cache}"
MODULE_CACHE="${SESSION_DESK_MODULE_CACHE:-${TMPDIR:-/tmp}/sessiondesk-module-cache}"
mkdir -p "$CACHE" "$MODULE_CACHE"
BIN="$CACHE/sessiondesk-render"

needs_build=0
if [[ ! -x "$BIN" || preview.sh -nt "$BIN" || Tests/Preview.swift -nt "$BIN" ]]; then
    needs_build=1
else
    for src in Sources/*.swift; do
        if [[ "$src" -nt "$BIN" ]]; then
            needs_build=1
            break
        fi
    done
fi

if [[ "$needs_build" -eq 1 ]]; then
    TMP_BIN="$(mktemp "$CACHE/render.XXXXXX")"
    trap 'rm -f "$TMP_BIN"' EXIT
    ./scripts/swiftc.sh -D PREVIEW -Onone -whole-module-optimization -num-threads 6 -target "$(uname -m)-apple-macos26" -module-cache-path "$MODULE_CACHE" \
        -swift-version 6 -parse-as-library Sources/*.swift Tests/Preview.swift -o "$TMP_BIN"
    mv "$TMP_BIN" "$BIN"
    trap - EXIT
fi

"$BIN" "$PWD/Preview.png" "$@"
