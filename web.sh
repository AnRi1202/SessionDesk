#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

cache="${SESSION_DESK_CACHE_DIR:-$PWD/.build-cache}/web"
module_cache="${SESSION_DESK_MODULE_CACHE:-${TMPDIR:-/tmp}/sessiondesk-module-cache}"
mkdir -p "$cache" "$module_cache"
sources=(Sources/{Accounts,Handoff,Database,SearchIndex,Session,SSHDestination,Scanner,GrokSidebar,Launch,Remote,Usage,ExtraUsage,Topics,Monitoring,SessionAlerts,Store,AppLink,HookEvent,Hooks,Subagents,KeepAwake,GitInsight,LoopDetector,ActivityLog,AITodo,Reports}.swift web/Collector.swift)
collector="$cache/collector"

needs_build=0
if [[ ! -x "$collector" || web.sh -nt "$collector" ]]; then
    needs_build=1
else
    for source in "${sources[@]}"; do
        if [[ "$source" -nt "$collector" ]]; then
            needs_build=1
            break
        fi
    done
fi

if [[ "$needs_build" -eq 1 ]]; then
    build="$(mktemp -d "$cache/build.XXXXXX")"
    trap 'rm -rf "$build"' EXIT
    ./scripts/swiftc.sh -target "$(uname -m)-apple-macos26" -swift-version 6 -module-cache-path "$module_cache" \
        -parse-as-library -O -whole-module-optimization -num-threads 6 "${sources[@]}" -o "$build/collector"
    mv "$build/collector" "$collector"
    rm -rf "$build"
    trap - EXIT
fi

if [[ "${1:-}" == "--check" ]]; then
    exit 0
fi

# One server per checkout: stop the one this checkout started before.
pidfile="$cache/server.pid"
if [[ -f "$pidfile" ]]; then
    old="$(cat "$pidfile" 2>/dev/null || true)"
    if [[ "$old" =~ ^[0-9]+$ ]] && ps -p "$old" -o args= 2>/dev/null | grep -q "web/server.py $collector"; then
        echo "Stopping the previous Web server for this checkout (pid $old)" >&2
        kill "$old" 2>/dev/null || true
        for _ in 1 2 3 4 5; do kill -0 "$old" 2>/dev/null || break; sleep 0.5; done
    fi
fi
# A server started before the pid file existed keeps serving old code on the port.
# Replace it when it runs this checkout's collector; leave anything else alone.
port="${SESSION_DESK_WEB_PORT:-8764}"
for old in $(/usr/sbin/lsof -nP -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null || true); do
    if ps -p "$old" -o args= 2>/dev/null | grep -q "web/server.py $collector"; then
        echo "Stopping the previous Web server on port $port (pid $old)" >&2
        kill "$old" 2>/dev/null || true
        for _ in 1 2 3 4 5; do kill -0 "$old" 2>/dev/null || break; sleep 0.5; done
    fi
done
echo $$ > "$pidfile"

# Worktree servers are for quick checks. Stop them after 30 minutes without requests.
if [[ -z "${SESSION_DESK_WEB_IDLE_EXIT:-}" && "$PWD" == */.worktrees/* ]]; then
    export SESSION_DESK_WEB_IDLE_EXIT=1800
fi

exec /usr/bin/python3 -B web/server.py "$collector"
