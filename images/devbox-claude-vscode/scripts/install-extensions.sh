#!/usr/bin/env bash
# install-extensions.sh — BUILD-TIME installer for the pinned Open VSX set.
# Runs as root during the devbox-claude-vscode image build (not at runtime).
#
# Reads extensions.txt (publisher.name@version [target]) and installs each
# pinned VSIX from Open VSX into /opt/code-server/extensions. The boot drop-in
# (vscode-boot-code-server.sh) syncs this baked set onto the PVC extensions dir
# at start, so agents need no marketplace network at boot.
#
# Platform handling: for platform-specific extensions (e.g.
# Anthropic.claude-code — Open VSX's *default* build is alpine-arm64) the
# per-target API endpoint is tried first with the build arch's target
# (linux-x64 on amd64); universal extensions 404 there and fall back to the
# default download. Every download is logged with its sha256 for audit.
set -euo pipefail

LIST="${1:-/opt/code-server/extensions.txt}"
DEST="${2:-/opt/code-server/extensions}"

arch=$(dpkg --print-architecture)
case "$arch" in
  amd64) target="linux-x64" ;;
  arm64) target="linux-arm64" ;;
  *)     target="" ;;
esac

mkdir -p "$DEST"

while read -r ext want_target _; do
  case "$ext" in ''|'#'*) continue ;; esac
  want_target="${want_target:-$target}"
  pin="${ext%@*}"; ver="${ext#*@}"
  ns="${pin%%.*}"; name="${pin#*.}"

  url=""
  if [ -n "$want_target" ]; then
    url=$(curl -fsSL "https://open-vsx.org/api/${ns}/${name}/${want_target}/${ver}" \
            2>/dev/null | jq -r '.files.download // empty' || true)
  fi
  if [ -z "$url" ]; then
    url=$(curl -fsSL "https://open-vsx.org/api/${ns}/${name}/${ver}" | jq -r '.files.download')
  fi

  vsix="/tmp/$(basename "$url")"
  echo "install-extensions: ${ext} <- ${url}"
  for i in $(seq 1 "${RETRY_COUNT:-3}"); do
    curl -fsSL "$url" -o "$vsix" && break || { echo "download retry $i"; sleep "${RETRY_DELAY:-5}"; rm -f "$vsix"; }
  done
  [ -s "$vsix" ] || { echo "install-extensions: FAILED to download ${ext}"; exit 1; }
  sha256sum "$vsix"
  code-server --extensions-dir "$DEST" --install-extension "$vsix"
  rm -f "$vsix"
done < "$LIST"

echo "install-extensions: baked set:"
code-server --extensions-dir "$DEST" --list-extensions --show-versions
