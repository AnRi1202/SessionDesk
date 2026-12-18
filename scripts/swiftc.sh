#!/bin/bash
# Run swiftc through a machine-wide slot lock shared by every worktree.
#
# Whole-module builds of Session Desk use 1-2.5 GB of RAM each. When several agents
# run build.sh / test.sh / web.sh / preview.sh at once, the Mac swaps heavily.
# This wrapper limits how many compiles run at the same time and lowers their priority.
#
#   SESSION_DESK_BUILD_SLOTS   concurrent compiles allowed (default 1)
#   SESSION_DESK_SWIFT_THREADS LLVM threads per compile     (default 4)
#   SESSION_DESK_BUILD_WAIT    seconds to wait for a slot   (default 1800)
set -euo pipefail

slots="${SESSION_DESK_BUILD_SLOTS:-1}"
threads="${SESSION_DESK_SWIFT_THREADS:-4}"
wait_limit="${SESSION_DESK_BUILD_WAIT:-1800}"
lock_dir="${SESSION_DESK_LOCK_DIR:-${TMPDIR:-/tmp}/sessiondesk-build-locks}"
mkdir -p "$lock_dir"

args=()
incremental=0
if [[ "${1:-}" == "--incremental-dir" ]]; then
    incremental=1
    objects="$2"
    shift 2
    mkdir -p "$objects"
    if [[ "${SESSION_DESK_REBUILD:-0}" == 1 ]]; then
        rm -f "$objects/build.priors"
    fi
    /usr/bin/python3 - "$objects" "$@" <<'PYTHON'
import json
import sys
from pathlib import Path

directory = Path(sys.argv[1]).resolve()
mapping = {"": {"swift-dependencies": str(directory / "build.priors")}}
sources = [source for source in sys.argv[2:] if source.endswith(".swift")]
for source in sources:
    stem = Path(source).stem
    mapping[source] = {
        "object": str(directory / f"{stem}.o"),
        "swift-dependencies": str(directory / f"{stem}.swiftdeps"),
    }
(directory / "outputs.json").write_text(json.dumps(mapping))
PYTHON
    args+=(-incremental -enable-batch-mode -driver-batch-size-limit 8 -output-file-map "$objects/outputs.json")
fi

# Replace any -num-threads N passed by the caller with the shared limit.
skip=0
for arg in "$@"; do
    if [[ "$skip" -eq 1 ]]; then skip=0; continue; fi
    if [[ "$arg" == "-num-threads" ]]; then skip=1; continue; fi
    args+=("$arg")
done
if [[ "$incremental" == 0 ]]; then
    args+=(-num-threads "$threads")
fi

# Keep the Swift driver's frontend jobs serial. LLVM uses its own thread limit.
compile=(/usr/bin/nice -n 10 swiftc -j 1 "${args[@]}")

start=$(date +%s)
last_wait=""
while :; do
    # macOS reports normal=1, warning=2 and critical=4. An unavailable
    # sysctl should not prevent builds on systems where it cannot be read.
    pressure="$(/usr/sbin/sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || true)"
    if [[ "$pressure" == 2 || "$pressure" == 4 ]]; then
        waiting="waiting for macOS memory pressure to return to normal"
    else
        for ((slot = 0; slot < slots; slot++)); do
            # lockf exits 75 (EX_TEMPFAIL) only when the lock is held by someone else.
            if /usr/bin/lockf -k -s -t 0 "$lock_dir/slot-$slot.lock" "${compile[@]}"; then
                exit 0
            else
                status=$?
                if [[ "$status" -ne 75 ]]; then exit "$status"; fi
            fi
        done
        waiting="waiting for a free build slot (another Session Desk build is running)"
    fi
    if [[ "$waiting" != "$last_wait" ]]; then
        echo "swiftc: $waiting..." >&2
        last_wait="$waiting"
    fi
    if (( $(date +%s) - start >= wait_limit )); then
        echo "swiftc: gave up after ${wait_limit}s ($waiting)" >&2
        exit 75
    fi
    sleep 2
done
