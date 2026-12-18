#!/usr/bin/env bash
# claude-repo-sessions.sh — boot.d drop-in (installed at
# /etc/devbox-claude/boot.d/20-claude-repo-sessions.sh by the
# devbox-claude-vscode Containerfile).
#
# Opt-in per-repo Claude session restore: when CLAUDE_REPO_SESSIONS=true, after
# the `main` session's window 0 exists, open one tmux window per git working
# tree under /workspace/repos — clones at <owner>/<repo> and worktrees at
# <owner>/<repo>@<branch>. Each runs `claude --continue || claude` with cwd set
# to that tree, so a repo-centric agent picks up where each repo's Claude
# session left off. Window names follow the kube-open-code-agent README
# "claude_in" convention: <repo> for clones, <repo>:<branch> for worktrees.
#
# Env:
#   CLAUDE_REPO_SESSIONS     "true" enables restore (default: disabled, no-op)
#   CLAUDE_REPO_SESSIONS_MAX max windows to open (default 3 — each window is a
#                            Claude process inside the pod's memory budget);
#                            most-recently-used trees win (tree dir mtime)
#   CLAUDE_MODE              "headless" disables restore (unattended runs get
#                            no interactive per-repo sessions)
set -uo pipefail

[ "${CLAUDE_REPO_SESSIONS:-false}" = "true" ] || exit 0
case "${CLAUDE_MODE:-interactive}" in
  headless) exit 0 ;;
esac

MAX="${CLAUDE_REPO_SESSIONS_MAX:-3}"
REPOS_ROOT="${CLAUDE_REPO_SESSIONS_ROOT:-/workspace/repos}"
[ -d "$REPOS_ROOT" ] || exit 0
tmux has-session -t main 2>/dev/null || exit 0

# Git working trees at depth 2 (<owner>/<repo> or <owner>/<repo>@<branch>),
# most-recently-used first (tree dir mtime — bumped by edits and git ops), capped
# at MAX. A tree is any depth-2 dir containing .git (dir for clones, file for
# worktrees).
TREES=()
while IFS= read -r tree; do
  [ -n "$tree" ] && TREES+=("$tree")
done < <(
  find "$REPOS_ROOT" -mindepth 2 -maxdepth 2 -type d ! -name '.*' \
       -exec test -e '{}/.git' ';' -printf '%T@\t%p\n' 2>/dev/null \
    | sort -t"$(printf '\t')" -k1,1nr \
    | cut -f2- \
    | head -n "$MAX"
)

CREATED=0
for tree in "${TREES[@]}"; do
  rel="${tree#"$REPOS_ROOT"/}"     # owner/repo or owner/repo@branch
  rest="${rel#*/}"                 # repo or repo@branch
  if [[ "$rest" == *"@"* ]]; then
    name="${rest%%@*}:${rest#*@}"  # <repo>:<branch>
  else
    name="$rest"                   # <repo>
  fi
  # Idempotent across restarts: skip if a window for this tree already exists.
  if tmux list-windows -t main -F '#{window_name}' 2>/dev/null | grep -Fxq -- "$name"; then
    continue
  fi
  if tmux new-window -t main: -n "$name" -c "$tree" 'claude --continue || claude'; then
    CREATED=$((CREATED + 1))
  else
    echo "claude-repo-sessions: could not open window '$name' for $tree (non-fatal)"
  fi
done
echo "claude-repo-sessions: opened $CREATED window(s) (cap $MAX, ${#TREES[@]} candidate trees)"
exit 0
