#!/usr/bin/env bash
# ------------------------------------------------------------------
# lib/install-tools.sh — install command-line tools from tools/tools.lock
#
# Each download must match the SHA-256 recorded in the lock file. A mismatch
# stops the job before the file is unpacked or run.
#
# Usage: install-tools.sh DEST_DIR TOOL [TOOL...]
# ------------------------------------------------------------------
set -euo pipefail

LOCK_FILE="${TOOLS_LOCK:-$(cd "$(dirname "$0")/.." && pwd)/tools/tools.lock}"
dest="${1:?destination folder required}"
shift
(( $# > 0 )) || { echo "[ERROR] no tools named" >&2; exit 1; }

sha256_of() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

mkdir -p "$dest"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for tool in "$@"; do
  line=$(awk -v t="$tool" '$1 == t' "$LOCK_FILE")
  read -r _ version sha256 member url <<< "$line"
  if [[ ! "${sha256:-}" =~ ^[0-9a-f]{64}$ || "${url:-}" != https://* ]]; then
    echo "[ERROR] ${tool}: no valid entry in ${LOCK_FILE}" >&2
    exit 1
  fi

  curl -sSfL --proto '=https' --proto-redir '=https' --retry 3 -o "$tmp/download" "$url"
  actual=$(sha256_of "$tmp/download")
  if [[ "$actual" != "$sha256" ]]; then
    echo "[ERROR] ${tool} ${version}: checksum mismatch, refusing to install" >&2
    echo "        expected ${sha256}" >&2
    echo "        got      ${actual}" >&2
    exit 1
  fi

  if [[ "$member" == "-" ]]; then
    mv "$tmp/download" "$tmp/$tool"
  else
    tar -xzf "$tmp/download" -C "$tmp" "$member"
    [[ "$tmp/$member" == "$tmp/$tool" ]] || mv "$tmp/$member" "$tmp/$tool"
  fi
  chmod 755 "$tmp/$tool"
  mv "$tmp/$tool" "$dest/$tool"
  echo "[OK] ${tool} ${version} verified"
done
