#!/usr/bin/env bash
# Restore the saved k8s-homelab OpenCode session and continue it from the
# repo root (sessions are directory-scoped to the repo root, not .opencode).
#
#   ./.opencode/restore.sh              # import (once), install config, opencode -c
#   ./.opencode/restore.sh --no-config  # keep this machine's ~/.config/opencode
#   ./.opencode/restore.sh --no-launch  # import/config only, do not start the TUI
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$HERE/.." && pwd)"
SID="$(<"$HERE/session.id")"
ARCHIVE="$HERE/session.json.gz"

LAUNCH=1
INSTALL_CONFIG=1
for arg in "$@"; do
    case $arg in
    --no-launch) LAUNCH=0 ;;
    --no-config) INSTALL_CONFIG=0 ;;
    -h | --help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 1 ;;
    esac
done

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }

command -v opencode >/dev/null 2>&1 || die "opencode is not installed (expected v2.x)"
[[ -f $ARCHIVE ]] || die "missing archive: $ARCHIVE"
[[ -n $SID ]] || die "missing session id: $HERE/session.id"
if ! gzip -t "$ARCHIVE" 2>/dev/null; then
    die "corrupt or truncated gzip archive: $ARCHIVE (re-export on the source machine with refresh.sh)"
fi

VERSION="$(opencode --version 2>/dev/null || true)"
VERSION="${VERSION##* }"
VERSION="${VERSION#v}"
[[ $VERSION == 2.* ]] || warn "saved with OpenCode v2.x, found '${VERSION:-unknown}' — import may still work"

# ---------------------------------------------------------------- session

# Managed service first; fall back to a private server when the background
# service is unavailable (fresh HOME, port conflict, service stopped).
session_listed() {
    (cd "$REPO_DIR" && opencode session list 2>/dev/null | grep -q "$SID") && return 0
    (cd "$REPO_DIR" && opencode --standalone session list 2>/dev/null | grep -q "$SID") && return 0
    return 1
}

if session_listed; then
    say "session $SID already imported"
else
    say "importing session $SID into $REPO_DIR"
    TMP="$(mktemp "${TMPDIR:-/tmp}/opencode-session.XXXXXX.json")"
    trap 'rm -f "$TMP"' EXIT
    if ! gunzip -c "$ARCHIVE" >"$TMP"; then
        die "failed to decompress archive: $ARCHIVE"
    fi
    if out=$(opencode session import "$TMP" --directory "$REPO_DIR" 2>&1); then
        say "$out"
    else
        warn "managed service import failed; retrying with --standalone"
        out=$(opencode --standalone session import "$TMP" --directory "$REPO_DIR" 2>&1) || true
        if grep -qi 'already exists' <<<"$out"; then
            say "session $SID already present in the database"
        elif grep -q 'Imported session' <<<"$out"; then
            say "$out"
        else
            printf '%s\n' "$out" >&2
            die "session import failed"
        fi
    fi
    rm -f "$TMP"
    trap - EXIT
fi

# The session must be visible from the repo root before claiming success.
if session_listed; then
    say "session visible in $REPO_DIR"
else
    die "session is not listed in $REPO_DIR; run '$HERE/restore.sh --no-launch' and check 'opencode session list' there"
fi

# ---------------------------------------------------------------- config

if ((INSTALL_CONFIG)); then
    CONF="$HOME/.config/opencode"
    STAMP="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$CONF"
    for f in opencode.json cli.json AGENTS.md; do
        [[ -f "$HERE/config/$f" ]] || continue
        if [[ -f $CONF/$f ]] && ! cmp -s "$HERE/config/$f" "$CONF/$f"; then
            mkdir -p "$CONF/backup-$STAMP"
            cp -a "$CONF/$f" "$CONF/backup-$STAMP/$f"
            say "backup: $CONF/backup-$STAMP/$f"
        fi
        cp -f "$HERE/config/$f" "$CONF/$f"
    done
    say "OpenCode config installed in $CONF"
    [[ -f $CONF/service.json ]] || warn "no service.json yet: run 'opencode auth login' for the provider"
fi

# ---------------------------------------------------------------- launch

if ((LAUNCH)); then
    cd "$REPO_DIR"
    say "continuing session $SID with 'opencode -c'"
    exec opencode -c
fi

say "done; next time: cd $REPO_DIR && opencode -c"
