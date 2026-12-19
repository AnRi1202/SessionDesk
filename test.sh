#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

CACHE="${SESSION_DESK_CACHE_DIR:-$PWD/.build-cache}"
MODULE_CACHE="${SESSION_DESK_MODULE_CACHE:-${TMPDIR:-/tmp}/sessiondesk-module-cache}"
mkdir -p "$CACHE" "$MODULE_CACHE"
BIN="$CACHE/sessiondesk-check"

sources=(
    Sources/{ActivityLog,AITodo,Reports,GitInsight,LoopDetector,Accounts,Handoff,Database,SearchIndex,Session,SSHDestination,SessionAlerts,Scanner,GrokSidebar,Monitoring,Launch,Topics,Store,AppLink,Remote,Usage,ExtraUsage,TerminalTitles,HookEvent,Hooks,HookInstaller,Subagents,KeepAwake}.swift
    Sources/SlackBridge.swift
    Tests/Check*.swift
)

# Check inputs while holding the per-checkout lock, so concurrent checks share
# a single compile. Release the lock before running the tests.
if [[ "${1:-}" != "--build-check" ]]; then
    /usr/bin/lockf -k "$CACHE/check-build.lock" /bin/bash "$PWD/test.sh" --build-check
    exec "$BIN" "$@"
fi

needs_build=0
if [[ ! -x "$BIN" || test.sh -nt "$BIN" || scripts/swiftc.sh -nt "$BIN" || "${SESSION_DESK_REBUILD:-0}" == 1 ]]; then
    needs_build=1
else
    for src in "${sources[@]}"; do
        if [[ "$src" -nt "$BIN" ]]; then
            needs_build=1
            break
        fi
    done
fi

if [[ "$needs_build" -eq 1 ]]; then
    objects="$CACHE/check-objects"
    ./scripts/swiftc.sh --incremental-dir "$objects" -Onone -target "$(uname -m)-apple-macos26" -module-cache-path "$MODULE_CACHE"         -swift-version 6 -parse-as-library "${sources[@]}" -o "$objects/Check"
    TMP_BIN="$(mktemp "$CACHE/check.XXXXXX")"
    trap 'rm -f "$TMP_BIN"' EXIT
    cp -p "$objects/Check" "$TMP_BIN"
    touch "$TMP_BIN"
    mv "$TMP_BIN" "$BIN"
fi
