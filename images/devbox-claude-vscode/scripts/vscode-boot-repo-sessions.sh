#!/usr/bin/env bash
# 70-repo-sessions.sh — devbox-claude-vscode boot drop-in, executed by
# claude-agent-boot.sh via /etc/claude-agent-boot.d after `main` exists.
#
# Opt-in per-repo Claude session restore: opens ONE tmux window per git
# working tree under /workspace/repos, with cwd = that tree. Each runs
# `claude --resume <id>`, or `claude --session-id <id>` if nothing has been said
# under that ID yet, where <id> is a FIXED per-tree session ID (uuid5 of the
# tree path) — never "the most recent conversation in this directory", which may
# belong to another process (e.g. the VS Code extension) and would then be
# adopted by two writers at once.
# Covers clones at <owner>/<repo> and worktrees at <owner>/<repo>@<branch>;
# window names follow the kube-open-code-agent README's claude_in convention:
# <repo> / <repo>:<branch>. Idempotent: a tree that already has a window (by
# name or directory) is skipped, so re-running the hook adds nothing.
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

# Runs in each window, and picks how to start from what is saved under the ID. A file without a
# conversation in it (a session closed before its first message can leave one) makes both
# `--resume` and `--session-id` fail, so it is renamed first. If claude fails, the window stays open
# as a shell, with the reason on screen. claude_in in the kube-open-code-agent README has the same
# lines: change both.
# shellcheck disable=SC2016  # expanded in the window, not here
LAUNCH='
    id=$1; claude=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
    pin=$(cat "$claude/tree-sessions/$id" 2>/dev/null); id=${pin:-$id}   # set by claude_pin
    f=$(ls "$claude"/projects/*/"$id".jsonl 2>/dev/null | head -n 1)
    if [ -n "$f" ] && grep -qE "\"type\": ?\"(user|assistant)\"" "$f"; then how=--resume
    else how=--session-id; [ -z "$f" ] || mv "$f" "$f.empty-$(date +%s)"; fi
    claude "$how" "$id"; rc=$?
    [ "$rc" -eq 0 ] && exit
    echo; echo "claude $how $id failed (exit $rc). This window is now a shell; exit closes it."
    exec bash'

for tree in "${trees[@]}"; do
  base=$(basename "$tree")
  name="${base%%@*}"
  [ "$base" = "$name" ] || name="${name}:${base#*@}"
  # already open (e.g. hooks re-run)? match by name or pane directory, as claude_in does
  if tmux list-windows -t main -F '#{window_name}|#{pane_current_path}' \
       | awk -F'|' -v w="$name" -v d="$tree" '$1==w || $2==d {f=1} END {exit !f}'; then
    continue
  fi
  # Fixed per-tree session ID: MUST stay identical to the kube-open-code-agent README's
  # claude_in derivation, so a restored window resumes the conversation claude_in started,
  # never "the most recent conversation in this directory" (which may be the VS Code
  # extension's).
  id=$(python3 -c 'import sys,uuid; print(uuid.uuid5(uuid.NAMESPACE_URL, "claude-tmux:" + sys.argv[1]))' "$tree")
  # -t "main:" — the trailing colon forces SESSION interpretation; a bare
  # `main` also matches a window *named* main and then collides on its index.
  tmux new-window -d -t "main:" -c "$tree" -n "$name" sh -c "$LAUNCH" sh "$id" || true
done
