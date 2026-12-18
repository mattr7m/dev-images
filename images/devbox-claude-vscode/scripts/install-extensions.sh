#!/usr/bin/env bash
# install-extensions.sh — BUILD-TIME installer for the pinned Open VSX extension
# set (devbox-claude-vscode). Reads extensions.txt, downloads each pinned VSIX
# from Open VSX and installs it into the baked extensions dir.
#
# Platform-specific extensions (whose default Open VSX download carries a
# @<target> filename — e.g. Anthropic.claude-code defaults to alpine-arm64,
# wrong for this Debian image) are resolved to the build platform's target.
#
# Runs as root during the image build; the boot path (claude-vscode-boot.sh)
# seeds the baked dir onto the PVC extensions dir at start.
set -euo pipefail

LIST="${1:-/opt/code-server/extensions.txt}"
DEST="${2:-/opt/code-server/extensions}"
mkdir -p "$DEST"

ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
  amd64) TARGET="linux-x64" ;;
  arm64) TARGET="linux-arm64" ;;
  *)     TARGET="universal" ;;
esac
echo "install-extensions: target=$TARGET (arch=$ARCH)"

clean_line() { local l="${1%%#*}"; printf '%s' "${l//[[:space:]]/}"; }

fetch() { # fetch URL DEST — retry loop per the devbox network discipline
  local url="$1" dest="$2" i tries="${RETRY_COUNT:-3}" delay="${RETRY_DELAY:-5}"
  for i in $(seq 1 "$tries"); do
    curl -fsSL "$url" -o "$dest" && return 0
    echo "install-extensions: fetch retry $i/$tries for $url (waiting ${delay}s)"
    sleep "$delay"
  done
  return 1
}

while IFS= read -r raw || [ -n "$raw" ]; do
  line="$(clean_line "$raw")"
  [ -n "$line" ] || continue
  case "$line" in *@*) ;; *) echo "install-extensions: bad line '$line' (want publisher.name@version)"; exit 1 ;; esac
  id="${line%@*}"; ver="${line#*@}"
  pub="${id%%.*}"; name="${id#*.}"

  meta="$(curl -fsSL "https://open-vsx.org/api/$pub/$name/$ver")"
  dl="$(printf '%s' "$meta" | jq -r '.files.download')"
  [ "$dl" != "null" ] && [ -n "$dl" ] || { echo "install-extensions: no download URL for $line"; exit 1; }
  # Platform-specific builds carry @<target> in the default download filename.
  case "$dl" in
    *@*.vsix)
      dl="https://open-vsx.org/api/$pub/$name/$TARGET/$ver/file/$pub.$name-$ver@$TARGET.vsix"
      echo "install-extensions: $id is platform-specific — using $TARGET build"
      ;;
  esac

  tmp="/tmp/vsix/$id@$ver.vsix"
  mkdir -p /tmp/vsix
  fetch "$dl" "$tmp"
  code-server --install-extension "$tmp" --extensions-dir "$DEST"
  rm -f "$tmp"
done < "$LIST"

# Fail the build unless the FULL pinned set is present at the pinned versions.
code-server --list-extensions --show-versions --extensions-dir "$DEST" > /tmp/installed-extensions.txt
while IFS= read -r raw || [ -n "$raw" ]; do
  line="$(clean_line "$raw")"
  [ -n "$line" ] || continue
  want="$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]')"
  grep -qix -- "$want" /tmp/installed-extensions.txt \
    || { echo "install-extensions: $line not installed (expected '$want' in --list-extensions)"; exit 1; }
done < "$LIST"
echo "install-extensions: pinned set installed in $DEST:"
cat /tmp/installed-extensions.txt
