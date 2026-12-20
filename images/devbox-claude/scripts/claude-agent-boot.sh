#!/usr/bin/env bash
# Planted at /tools/opencode by the dispatcher. The kubeopencode controller
# invokes it with its hardcoded server command:
#
#     claude-agent-boot.sh serve --port <N> --hostname <H>
#
# It boots Claude Code behind a health shim so the controller's startup/readiness
# (HTTP GET /session/status) and liveness (TCP) probes pass. It NEVER starts or
# references opencode.
set -uo pipefail

PORT=""
HOST="0.0.0.0"

# Parse --port / --hostname from argv; ignore the `serve` verb and anything else.
while [ "$#" -gt 0 ]; do
  case "$1" in
    --port)        PORT="$2"; shift 2 ;;
    --port=*)      PORT="${1#*=}"; shift ;;
    --hostname)    HOST="$2"; shift 2 ;;
    --hostname=*)  HOST="${1#*=}"; shift ;;
    *)             shift ;;
  esac
done
: "${PORT:?claude-agent-boot: --port is required}"

# Persistent HOME for Claude Code state. Claude keeps login/session state under
# ~/.claude AND onboarding/trust/account state in the ~/.claude.json dotfile.
# That dotfile lives directly under $HOME and is NOT covered by CLAUDE_CONFIG_DIR,
# so the whole HOME must be on a persistent volume for state to survive a restart.
#
# We set HOME *here* (server container only) rather than via the Agent's pod-wide
# env: a pod-wide HOME also hits the git-init sidecars, which don't have the
# persistence volume mounted, and breaks their git auth ("failed to setup
# authentication"). git-init never runs this script, so it keeps HOME=/tmp.
#
# Contract: a consuming Agent CR mounts its persistence PVC at /home/claude (see
# kube-open-code-agent guidance/agent-templating-claude-code.md). Without a PVC
# there this is just an ephemeral dir — no persistence, but no breakage.
export HOME=/home/claude
mkdir -p "$HOME" 2>/dev/null || true

# Surface the bootstrap CLAUDE.md into the workspace if the controller mounted it.
if [ -f /bootstrap/CLAUDE.md ]; then
  cp /bootstrap/CLAUDE.md /workspace/CLAUDE.md
fi

# Health shim: python3-stdlib HTTP server answering 200 to any path, bound to
# <host>:<port>. Satisfies the controller's HTTP /session/status probe and TCP
# liveness — both are not overridable.
python3 - "$HOST" "$PORT" <<'PYEOF' &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

host, port = sys.argv[1], int(sys.argv[2])

class Handler(BaseHTTPRequestHandler):
    def _ok(self):
        body = b"ok"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._ok()

    def do_HEAD(self):
        self.send_response(200)
        self.end_headers()

    def log_message(self, *args):
        pass

ThreadingHTTPServer((host, port), Handler).serve_forever()
PYEOF
SHIM_PID=$!

# Start Claude Code in a tmux session named `main`, cwd /workspace. HOME is
# writable (/tmp per the devbox contract); a mounted
# /etc/claude-code/managed-settings.json is read natively by Claude Code.
#
# Run mode is selected by the CLAUDE_MODE env var, set by the consuming Agent CR
# (e.g. sourced from a ConfigMap via podSpec.extraEnv). Default "interactive":
#   - interactive: resume the most recent /workspace session (`claude --continue`)
#     when one exists on disk; `--continue` exits non-zero if no prior session
#     is found in this cwd, so we fall back to a fresh `claude` (first boot /
#     fresh PVC). A human attaches via `tmux attach -t main` and approves prompts
#     / the first-run trust dialog. Resume-on-restart: the HOME PVC persists
#     ~/.claude across pod restarts, so the same conversation picks up where it
#     left off rather than starting blank.
#   - headless: launch `claude --dangerously-skip-permissions` — for unattended
#     runs (skips permission prompts AND the trust dialog; permitted because the
#     image runs non-root). Always a fresh session; never resumes. No human ever
#     attaches. Headless ignores CLAUDE_MAIN_SESSION: there `main` IS the work
#     session.
#
# CLAUDE_MAIN_SESSION (default true) selects what runs inside `main` in
# interactive mode. `false` keeps the `main` session (it is the attach point,
# and per-repo window restore adds its windows there) but runs a plain shell
# in it instead of Claude — for repo-centric agents whose Claude sessions live
# in per-repo windows, saving an idle Claude process (several hundred MB) in
# the pod. Default `true` is the unchanged base behaviour for every persona
# agent.
if [ "${CLAUDE_MODE:-interactive}" = "headless" ]; then
  tmux new-session -d -s main -c /workspace 'claude --dangerously-skip-permissions' || true
elif [ "${CLAUDE_MAIN_SESSION:-true}" = "false" ]; then
  # Repo-centric agents: the Claude sessions live in per-repo windows; keep `main` as a
  # plain shell at /workspace (cloning, housekeeping) without an idle Claude process.
  tmux new-session -d -s main -n main -c /workspace || true
else
  tmux new-session -d -s main -c /workspace 'claude --continue || claude' || true
fi

# Drop-in boot hooks (derivatives bake executables into /etc/claude-agent-boot.d).
# Run in the BACKGROUND, in order, after `main` exists: a slow or hung hook must never
# delay the rest of this script, the health shim or the main session (the pod's health
# contract). NO-OP in the base image, which ships no such directory.
if [ -d /etc/claude-agent-boot.d ]; then
  (
    for hook in /etc/claude-agent-boot.d/*; do
      [ -f "$hook" ] && [ -x "$hook" ] || continue
      "$hook" || echo "claude-agent-boot: hook ${hook} failed (non-fatal)"
    done
  ) >>/tmp/claude-agent-boot-hooks.log 2>&1 &
fi

# Keep PID 1 alive on the shim; if it dies, the pod should restart.
wait "$SHIM_PID"
