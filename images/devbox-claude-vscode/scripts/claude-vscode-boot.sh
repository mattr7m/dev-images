#!/usr/bin/env bash
# claude-vscode-boot.sh — boot.d drop-in that starts code-server from the image's
# boot path (installed at /etc/devbox-claude/boot.d/10-code-server.sh by the
# devbox-claude-vscode Containerfile). Agent CRs need no postStart hook.
#
# Env (see images/devbox-claude-vscode/README.md):
#   PASSWORD                       code-server password; unset => code-server
#                                  generates a random one (fails closed).
#                                  Auth is ALWAYS --auth password, never none.
#   CODE_SERVER_PORT               bind port (default 8080)
#   CODE_SERVER_FOLDER             folder to open (default /workspace; the
#                                  browser's ?folder= still overrides it)
#   CODE_SERVER_WORKSPACE_TRUST    "true" re-enables workspace trust (default off:
#                                  the agent shares this tree with a full shell,
#                                  and Restricted Mode would disable built-in git)
#   CODE_SERVER_HOME               state root (default /home/claude/.local/share/code-server,
#                                  i.e. on the claude-home PVC)
#
# Failure policy: everything is logged to /tmp/code-server.log and this script
# always exits 0 — a broken code-server must never fail the pod (the health shim
# and the Claude main session are independent).
set -uo pipefail

PORT="${CODE_SERVER_PORT:-8080}"
FOLDER="${CODE_SERVER_FOLDER:-/workspace}"
PIDFILE="/tmp/.code-server.pid"
CS_HOME="${CODE_SERVER_HOME:-/home/claude/.local/share/code-server}"
USER_DATA_DIR="$CS_HOME/data"
EXTENSIONS_DIR="$CS_HOME/extensions"
LOG="/tmp/code-server.log"

if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "claude-vscode-boot: code-server already running (pid $(cat "$PIDFILE"), port $PORT)"
  exit 0
fi

# Create user-data and extensions dirs BEFORE start: code-server creates them
# NON-recursively, so a missing parent means the dirs never get made and every
# extension scan fails ("Unable to resolve nonexistent file '<extensions-dir>'")
# — the extension host then starts with zero extensions (no built-in git,
# browser-capable built-ins 404). This was the root cause of "No source control
# providers registered" in the 0.2.1 trial.
mkdir -p "$USER_DATA_DIR" "$EXTENSIONS_DIR" || {
  echo "claude-vscode-boot: cannot create state dirs under $CS_HOME (PVC mounted?); giving up (non-fatal)"
  exit 0
}

# Keep ALL code-server state on the claude-home PVC. The devbox base exports
# XDG_* under /tmp; at runtime (HOME=/home/claude) point them at the PVC so the
# config (incl. any generated password), heartbeat and caches survive restarts
# and never land in ephemeral /tmp.
export XDG_DATA_HOME="$(dirname "$CS_HOME")"
export XDG_CONFIG_HOME="${HOME:-/home/claude}/.config"
export XDG_CACHE_HOME="${HOME:-/home/claude}/.cache"
mkdir -p "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" 2>/dev/null || true

# Seed the build-time pinned extension set (baked at /opt/code-server/extensions
# from extensions.txt) into the PVC extensions dir — copy-if-absent, so runtime
# installs and user upgrades win, and extensions the user uninstalled (recorded
# in the data dir's .obsolete file) stay gone. No network needed at start.
BAKED_EXTENSIONS_DIR="${CODE_SERVER_BAKED_EXTENSIONS:-/opt/code-server/extensions}"
if [ -d "$BAKED_EXTENSIONS_DIR" ]; then
  for ext in "$BAKED_EXTENSIONS_DIR"/*/; do
    [ -d "$ext" ] || continue
    name="$(basename "$ext")"
    [ -d "$EXTENSIONS_DIR/$name" ] && continue
    if [ -f "$USER_DATA_DIR/.obsolete" ] && grep -qi -- "$name" "$USER_DATA_DIR/.obsolete"; then
      continue
    fi
    cp -a "$ext" "$EXTENSIONS_DIR/" 2>/dev/null || true
  done
fi

# Fleet settings from a mount: an Agent CR may mount /etc/code-server/machine-settings.json
# (from a ConfigMap). Re-applied on EVERY start (Machine settings are fleet-owned);
# user settings on the PVC are never touched.
MACHINE_SETTINGS="${CODE_SERVER_MACHINE_SETTINGS:-/etc/code-server/machine-settings.json}"
if [ -f "$MACHINE_SETTINGS" ]; then
  mkdir -p "$USER_DATA_DIR/Machine" \
    && cp "$MACHINE_SETTINGS" "$USER_DATA_DIR/Machine/settings.json" \
    && echo "claude-vscode-boot: applied machine settings from $MACHINE_SETTINGS"
fi

# Auth: password-only, always. With PASSWORD set code-server uses it; without it
# code-server generates a random password (fails closed). --auth none is never
# used in this image.
ARGS=(--auth password)
if [ "${CODE_SERVER_WORKSPACE_TRUST:-false}" != "true" ]; then
  ARGS+=(--disable-workspace-trust)
fi

echo "claude-vscode-boot: starting code-server on 0.0.0.0:$PORT (folder=$FOLDER, data=$USER_DATA_DIR)"
code-server \
  "${ARGS[@]}" \
  --bind-addr "0.0.0.0:$PORT" \
  --user-data-dir "$USER_DATA_DIR" \
  --extensions-dir "$EXTENSIONS_DIR" \
  --disable-telemetry \
  --disable-update-check \
  "$FOLDER" >>"$LOG" 2>&1 &
CS_PID=$!
echo "$CS_PID" > "$PIDFILE"

# Non-fatal early-exit check: log and keep the pod healthy.
sleep 2
if ! kill -0 "$CS_PID" 2>/dev/null; then
  echo "claude-vscode-boot: code-server exited early; last log lines:"
  tail -n 20 "$LOG" 2>/dev/null || true
fi
exit 0
