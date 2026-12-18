#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(git -C "$SCRIPT_DIR/.." rev-parse --show-toplevel)"
WORKTREES="$ROOT/.worktrees"

usage() {
    cat <<'EOF'
Usage:
  ./scripts/worktree.sh create <name> [base]   Create isolated worktree in .worktrees/<name> on branch agent/<name>
  ./scripts/worktree.sh list                   List active git worktrees
  ./scripts/worktree.sh remove <name> [--force] [--delete-branch]
EOF
}

cmd="${1:-}"
case "$cmd" in
    create)
        name="${2:-}"
        base="${3:-HEAD}"
        if [[ -z "$name" || ! "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "error: provide a valid task name (letters, digits, ., _, -)" >&2
            usage >&2
            exit 1
        fi
        branch="agent/$name"
        dir="$WORKTREES/$name"
        mkdir -p "$WORKTREES"
        if [[ -e "$dir" ]]; then
            echo "error: worktree already exists at $dir" >&2
            exit 1
        fi
        if git -C "$ROOT" show-ref --verify --quiet "refs/heads/$branch"; then
            git -C "$ROOT" worktree add "$dir" "$branch"
        else
            git -C "$ROOT" worktree add -b "$branch" "$dir" "$base"
        fi
        cat <<EOF
Ready: $dir (branch: $branch)
Next:
  cd "$dir"
  ./scripts/verify.sh --fast
EOF
        ;;
    list)
        git -C "$ROOT" worktree list
        ;;
    remove)
        name="${2:-}"
        if [[ -z "$name" ]]; then
            usage >&2
            exit 1
        fi
        shift 2
        force=""
        delete_branch=0
        for arg in "$@"; do
            case "$arg" in
                --force) force="--force" ;;
                --delete-branch) delete_branch=1 ;;
                *) echo "unknown option: $arg" >&2; exit 1 ;;
            esac
        done
        dir="$WORKTREES/$name"
        branch="agent/$name"
        git -C "$ROOT" worktree remove $force "$dir"
        if [[ "$delete_branch" -eq 1 ]]; then
            git -C "$ROOT" branch -d "$branch"
        fi
        ;;
    *)
        usage >&2
        exit 1
        ;;
esac
