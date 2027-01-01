#!/usr/bin/env bash
# Refresh .opencode/session.json.gz with the latest messages of the saved
# k8s-homelab session. Run this right before moving/backing up the tree.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$HERE/.." && pwd)"
SID="$(<"$HERE/session.id")"
OUT="$HERE/session.json.gz"

command -v opencode >/dev/null 2>&1 || {
    echo "opencode is not installed" >&2
    exit 1
}
[[ -n $SID ]] || {
    echo "missing session id: $HERE/session.id" >&2
    exit 1
}

echo "exporting $SID from $REPO_DIR"
# Write the temp file in the destination directory so the final mv is an
# atomic rename on the same filesystem (a cross-device mv is a copy and can
# leave a truncated archive if interrupted).
TMP="$(mktemp "$HERE/.session.json.gz.XXXXXX")"
trap 'rm -f "$TMP"' EXIT
(cd "$REPO_DIR" && opencode session export "$SID") | gzip -9 >"$TMP"
gzip -t "$TMP"
chmod 600 "$TMP"
mv -f "$TMP" "$OUT"
trap - EXIT

echo "updated: $OUT ($(du -h "$OUT" | cut -f1))"
