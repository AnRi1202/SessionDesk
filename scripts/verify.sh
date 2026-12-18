#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

mode="default"
for arg in "$@"; do
    case "$arg" in
        --mac) mode="mac" ;;
        --fast) mode="fast" ;;
        --full) mode="full" ;;
        -h|--help)
            echo "Usage: ./scripts/verify.sh [--mac | --fast | --full]"
            echo "  (default)  unit tests + web collector check + python/js syntax + app build"
            echo "  --mac      Swift unit tests + local scanner performance"
            echo "  --fast     unit tests + web collector check + python/js syntax (skip app bundle build)"
            echo "  --full     default + --timer --live tests + preview & status-item checks"
            exit 0
            ;;
        *)
            echo "unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

run_step() {
    local label="$1"
    shift
    local start
    start="$(date +%s)"
    echo "==> $label"
    "$@"
    local elapsed=$(( $(date +%s) - start ))
    echo "    OK (${elapsed}s)"
}

if [[ "$mode" == "mac" ]]; then
    run_step "Swift unit tests" ./test.sh
    run_step "Local session scanner performance" /bin/bash scripts/check-performance.sh
    echo "All checks passed ($mode)."
    exit 0
fi

run_step "Python syntax check" /usr/bin/python3 -m py_compile web/server.py linux/*.py

if command -v node >/dev/null 2>&1; then
    run_step "Web JS syntax check" node --check web/app.js
    run_step "Web handoff JS syntax check" node --check web/handoff.js
fi

if [[ "$mode" == "full" ]]; then
    run_step "Swift unit + timer + live tests" ./test.sh --timer --live
else
    run_step "Swift unit tests" ./test.sh
fi

run_step "Web collector compile check" ./web.sh --check
run_step "Local session scanner performance" /bin/bash scripts/check-performance.sh

if [[ "$mode" != "fast" ]]; then
    run_step "App build & codesign" ./build.sh
fi

if [[ "$mode" == "full" ]]; then
    run_step "Preview & status item check" ./preview.sh --check-status-item
    run_step "Preview image render" ./preview.sh
fi

echo "All checks passed ($mode)."
