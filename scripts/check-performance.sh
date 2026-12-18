#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C

case "${1:-}" in
    "") record=0 ;;
    --record-baseline) record=1 ;;
    *) echo "Usage: bash scripts/check-performance.sh [--record-baseline]" >&2; exit 2 ;;
esac

# Keep the reference across worktrees on the same Mac.
directory="${SESSION_DESK_PERFORMANCE_DIR:-$HOME/Library/Caches/SessionDesk/performance-v1}"
mkdir -p "$directory"
sample="$(mktemp "$directory/sample.XXXXXX")"
trap 'rm -f "$sample"' EXIT
baseline="$directory/baseline.tsv"

measure() {
    {
        printf '# revision=%s date=%s\n' "$(git rev-parse --short HEAD)" "$(date -u +%FT%TZ)" &&
            ./test.sh --performance
    } > "$sample" || return
    cp "$sample" "$directory/latest.tsv" || return
    cat "$sample"
}

compare() {
    /usr/bin/awk '
        /^#/ { next }
        NR == FNR { baseline[$1] = $2; next }
        $1 in baseline {
            floor = ($1 == "cold_scan_ms" ? 50 : 20)
            cutoff = baseline[$1] + (baseline[$1] * 0.30 > floor ? baseline[$1] * 0.30 : floor)
            printf "%s: %.1f ms (baseline %.1f ms, limit %.1f ms)\n", $1, $2, baseline[$1], cutoff
            if ($2 > cutoff) slower = 1
            checked++
        }
        END { if (slower || checked != 2) exit 1 }
    ' "$baseline" "$sample"
}

measure
if [[ "$record" == 1 ]]; then
    mv "$sample" "$baseline"
    echo "Saved performance baseline: $baseline"
elif [[ -f "$baseline" ]]; then
    if ! compare; then
        echo "Repeating the measurement after a possible regression."
        measure
        compare
    fi
else
    echo "No baseline yet. Use bash scripts/check-performance.sh --record-baseline."
fi
