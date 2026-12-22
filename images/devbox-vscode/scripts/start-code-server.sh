#!/usr/bin/env bash
# start-code-server.sh — canonical code-server launcher, single-sourced in this repo.
# COPY'd into both devbox-vscode and devbox-claude-vscode derivatives at
# /usr/local/bin/start-code-server.sh. The usual caller is a kubeopencode Agent's
# podSpec.lifecycle.postStart hook (opencode agents on devbox-vscode).
#
# Behavior:
#   - Binds 0.0.0.0 on port ${CODE_SERVER_PORT:-8080}, opening ${CODE_SERVER_FOLDER:-/workspace}.
#   - Auth: --auth password when a PASSWORD env var is present; else --auth none
#     (in-cluster default — protection is the consumer's NetworkPolicy/RBAC problem).
#   - Idempotent: no-op if code-server is already running (PID file check).
#   - Backgrounds code-server and returns promptly, with code-server's output detached
#     from the caller (see below), so a postStart hook returns.
#
# Lessons carried over from devbox-claude-vscode's boot script (60-code-server.sh) and
# openscad-1's first runs (k3s-config-private 1be6c04, #322):
#   - code-server creates --user-data-dir / --extensions-dir NON-RECURSIVELY. A missing
#     parent means the extensions dir is never made, every extension scan fails with
#     "Unable to resolve nonexistent file", the extension host starts empty, and built-in
#     git never loads. Create both first.
#   - A postStart exec returns only when its output streams close, and a background
#     process that inherits them keeps them open forever: the hook never returns, the
#     container never starts, and the pod can't even terminate. Detach code-server's
#     stdin/stdout/stderr (nohup + redirect to a log).
#   - Workspace trust is off by default: the agent shares this tree with a full shell,
#     and Restricted Mode turns off built-in git. CODE_SERVER_WORKSPACE_TRUST=true
#     re-enables it.
#
# Env: CODE_SERVER_PORT (8080), CODE_SERVER_FOLDER (/workspace), CODE_SERVER_DATA_DIR
# (/tmp/.vscode-server: user data in data/, extensions in extensions/; point it at a
# PVC path to keep settings and extensions across restarts), PASSWORD,
# CODE_SERVER_WORKSPACE_TRUST (false). Log: /tmp/code-server.log.
set -uo pipefail

PORT="${CODE_SERVER_PORT:-8080}"
FOLDER="${CODE_SERVER_FOLDER:-/workspace}"
BASE="${CODE_SERVER_DATA_DIR:-/tmp/.vscode-server}"
DATA_DIR="$BASE/data"
EXT_DIR="$BASE/extensions"
PIDFILE="/tmp/.code-server.pid"
LOG="/tmp/code-server.log"

if [ -f "$PIDFILE" ]; then
  PID=$(cat "$PIDFILE")
  if kill -0 "$PID" 2>/dev/null; then
    echo "start-code-server: code-server already running (pid $PID, port $PORT)"
    exit 0
  fi
fi

mkdir -p "$DATA_DIR" "$EXT_DIR" || { echo "start-code-server: cannot create $BASE" >&2; exit 1; }

ARGS=(--bind-addr "0.0.0.0:$PORT" --user-data-dir "$DATA_DIR" --extensions-dir "$EXT_DIR"
      --disable-telemetry --disable-update-check)

# Auth mode: --auth password when PASSWORD is set, --auth none otherwise.
if [ -n "${PASSWORD:-}" ]; then
  ARGS+=(--auth password); AUTH=password
else
  ARGS+=(--auth none); AUTH=none
fi
if [ "${CODE_SERVER_WORKSPACE_TRUST:-false}" != "true" ]; then
  ARGS+=(--disable-workspace-trust)
fi

echo "start-code-server: launching on 0.0.0.0:$PORT (auth=$AUTH, folder=$FOLDER, log=$LOG)"

nohup code-server "${ARGS[@]}" "$FOLDER" </dev/null >>"$LOG" 2>&1 &

CODE_PID=$!
echo "$CODE_PID" > "$PIDFILE"
echo "start-code-server: started (pid $CODE_PID, port $PORT)"
