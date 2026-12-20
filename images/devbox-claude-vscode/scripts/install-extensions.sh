#!/usr/bin/env bash
# install-extensions.sh — BUILD-TIME installer for the pinned Open VSX set.
# Runs as root during the devbox-claude-vscode image build (not at runtime).
#
# Reads extensions.txt (publisher.name@version [target]), downloads each pinned
# VSIX from Open VSX, keeps it in the image at /opt/code-server/vsix, and
# records `id@version <path>` lines in /opt/code-server/baked.txt. Each VSIX is
# validated at build by installing it into a throwaway extensions dir. Nothing
# is pre-installed into a baked folder anymore: the boot drop-in
# (vscode-boot-code-server.sh) seeds the PVC through code-server's own installer
# (once per PVC, by id@version), so extensions land registered in
# extensions.json under a single folder and user uninstalls stick.
#
# Platform handling: for platform-specific extensions (e.g.
# Anthropic.claude-code — Open VSX's *default* build is alpine-arm64) the
# per-target API endpoint is tried first with the build arch's target
# (linux-x64 on amd64); universal extensions 404 there and fall back to the
# default download. Every download is logged with its sha256 for audit.
set -euo pipefail

LIST="${1:-/opt/code-server/extensions.txt}"
VSIX_DIR=/opt/code-server/vsix
MANIFEST=/opt/code-server/baked.txt

arch=$(dpkg --print-architecture)
case "$arch" in
  amd64) target="linux-x64" ;;
  arm64) target="linux-arm64" ;;
  *)     target="" ;;
esac

mkdir -p "$VSIX_DIR"
: > "$MANIFEST"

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

  id=$(printf '%s' "$pin" | tr 'A-Z' 'a-z')            # code-server lists ids lowercase
  keep="$VSIX_DIR/${id}@${ver}.vsix"
  mv "$vsix" "$keep"
  printf '%s@%s %s\n' "$id" "$ver" "$keep" >> "$MANIFEST"
  # build-time validation: it must install cleanly
  code-server --extensions-dir /tmp/ext-validate --install-extension "$keep"
done < "$LIST"

echo "install-extensions: baked set validated:"
code-server --extensions-dir /tmp/ext-validate --list-extensions --show-versions
rm -rf /tmp/ext-validate
