#!/usr/bin/env bash
# 70-repo-sessions.sh — devbox-claude-vscode boot drop-in, executed by
# claude-agent-boot.sh via /etc/claude-agent-boot.d after `main` exists.
#
# Opt-in per-repo Claude session restore: opens ONE tmux window per git
# working tree under /workspace/repos, each running `claude --continue ||
# claude` with cwd = that tree. Covers clones at <owner>/<repo> and worktrees
# at <owner>/<repo>@<branch>; window names follow the kube-open-code-agent
# README's claude_in convention: <repo> / <repo>:<branch>.
#
# Env: CLAUDE_REPO_SESSIONS=true enables (default off — agents that don't set
# it get no extra Claude processes). CLAUDE_REPO_SESSIONS_MAX caps the count
# (default 3; each window is a Claude process inside the pod's 12Gi), keeping
# the most recently used trees (by working-tree mtime). Headless mode
# (CLAUDE_MODE=headless) never restores.
set -uo pipefail

[ "${CLAUDE_REPO_SESSIONS:-false}" = "true" ] || exit 0
case "${CLAUDE_MODE:-interactive}" in headless) exit 0 ;; esac
command -v tmux >/dev/null 2>&1 || exit 0
tmux has-session -t main 2>/dev/null || exit 0

ROOT="/workspace/repos"
[ -d "$ROOT" ] || exit 0

MAX="${CLAUDE_REPO_SESSIONS_MAX:-3}"
case "$MAX" in ''|*[!0-9]*) MAX=3 ;; esac

# Working trees = depth-2 dirs under ROOT (i.e. <owner>/<repo> or
# <owner>/<repo>@<branch>) that contain a .git dir OR file (worktrees).
# Most-recently-used first by tree mtime; capped at MAX.
mapfile -t trees < <(
  find "$ROOT" -mindepth 3 -maxdepth 3 -name .git 2>/dev/null | while IFS= read -r g; do
    tree="${g%/.git}"
    printf '%s\t%s\n' "$(stat -c '%Y' "$tree" 2>/dev/null || echo 0)" "$tree"
  done | sort -rn | cut -f2- | head -n "$MAX"
)

for tree in "${trees[@]}"; do
  base=$(basename "$tree")
  name="${base%%@*}"
  [ "$base" = "$name" ] || name="${name}:${base#*@}"
  # -t "main:" — the trailing colon forces SESSION interpretation; a bare
  # `main` also matches a window *named* main and then collides on its index.
  tmux new-window -d -t "main:" -c "$tree" -n "$name" 'claude --continue || claude' || true
done
