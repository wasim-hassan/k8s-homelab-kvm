#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/50-backup.sh               #
#   wasim hassan                       #
# ==================================== #
#
# 50-backup.sh — snapshot the cluster state that git cannot reproduce.
#
# Git already holds the desired state: manifests, HelmReleases, encrypted
# secrets. This script captures the *runtime* state needed to rebuild the
# cluster after a lost VM:
#
#   1. the k3s datastore (SQLite `state.db`, copied online with sqlite3's
#      backup API and integrity-checked before it leaves the node)
#   2. the k3s server identity (token, node-token, tls, cred). The server token
#      is required: it decrypts bootstrap data inside state.db. Without it a
#      restored datastore is unusable.
#   3. local-path PersistentVolume data (Prometheus's 2 GiB PVC lives on the
#      worker at /var/lib/rancher/k3s/storage)
#   4. optionally, the SOPS age private key — without it the encrypted
#      secrets in git cannot be decrypted on a rebuilt cluster
#
# Run it on the HOST (not in the workspace): backups then live on the host,
# outside the cluster they protect. Only ssh, tar and python3 are needed.
#
# Usage:  ./scripts/50-backup.sh
#         ./scripts/50-backup.sh --with-age-key     # include the age key
#         ./scripts/50-backup.sh --keep 14          # retention (default 7)
#
# Restore: docs/runbooks/11-backup-restore-upgrade.md
# Decision record: docs/adr/0011-backup-restore.md
#
# Exit:   0 = backup written and verified, 1 = at least one failure.

set -uo pipefail

APP_NAME="Backup cluster state"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

BACKUP_ROOT="${BACKUP_ROOT:-$REPO_DIR/.local/backups/k8s-homelab}"
KEEP=7
WITH_AGE_KEY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-age-key) WITH_AGE_KEY=1 ;;
    --keep) KEEP="${2:-7}"; shift ;;
    -h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

require_cmd ssh
require_cmd tar
require_cmd gzip
require_cmd python3
require_cmd sha256sum

TS=$(date -u +%Y%m%dT%H%M%SZ)
DEST="$BACKUP_ROOT/$TS"

heading "$APP_NAME"

# ═══════════════════════════════════════════════════════════════
# STEP 1: PRECHECKS
# ═══════════════════════════════════════════════════════════════

section "Preconditions"
mkdir -p "$DEST" || die "cannot create backup directory: $DEST"
success "backup directory: $DEST"

cp_node=$(inv_role_one control-plane | cut -d'|' -f1)
[[ -n "$cp_node" ]] || die "no control-plane node in inventory"

precheck_fail=0
for node in $(inv_all | cut -d'|' -f1); do
  if ssh_node "$node" true 2>/dev/null; then
    success "$node reachable"
  else
    bad "$node unreachable over SSH — cannot take a complete backup"
    precheck_fail=1
  fi
done

if ssh_node "$cp_node" 'command -v sqlite3' >/dev/null 2>&1; then
  success "$cp_node has sqlite3 ($(ssh_node "$cp_node" 'sqlite3 --version | cut -d" " -f1'))"
else
  bad "$cp_node is missing sqlite3 — run scripts/10-prepare-nodes.sh first"
  precheck_fail=1
fi

if [[ $precheck_fail -ne 0 ]]; then
  section "Result"
  summary
  complete_msg "$APP_NAME aborted"
  exit 1
fi

# ═══════════════════════════════════════════════════════════════
# STEP 2: K3S DATASTORE (SQLITE)
# ═══════════════════════════════════════════════════════════════
#
# This cluster uses k3s's default SQLite datastore, not embedded etcd, so
# `k3s etcd-snapshot` does not apply ("etcd datastore disabled"). SQLite's
# online backup API (`sqlite3 .backup`) produces a consistent copy while k3s
# keeps running, and the copy is integrity-checked on the node.

section "k3s datastore (SQLite)"
remote_db="/tmp/k3s-state-$TS.db"
if ssh_root_node "$cp_node" "$remote_db" <<'REMOTE'
set -euo pipefail
out="$1"
db=/var/lib/rancher/k3s/server/db/state.db
command -v sqlite3 >/dev/null 2>&1 || { echo "sqlite3 not installed"; exit 3; }
[[ -f "$db" ]] || { echo "datastore not found: $db"; exit 4; }
# Fold the WAL into the main file, then take the online backup.
sqlite3 "$db" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
sqlite3 "$db" ".backup '$out'"
[[ "$(sqlite3 "$out" 'PRAGMA integrity_check;')" == "ok" ]] || { echo "integrity_check failed"; exit 5; }
gzip -f "$out"
REMOTE
then
  if ssh_sudo "$cp_node" cat "$remote_db.gz" > "$DEST/k3s-state.db.gz" \
     && gzip -t "$DEST/k3s-state.db.gz" 2>/dev/null; then
    success "datastore snapshot ($(du -h "$DEST/k3s-state.db.gz" | cut -f1), integrity ok)"
  else
    bad "datastore snapshot transfer failed"
  fi
  ssh_sudo "$cp_node" rm -f "$remote_db.gz" 2>/dev/null || true
else
  bad "datastore snapshot failed on $cp_node"
  ssh_sudo "$cp_node" rm -f "$remote_db.gz" 2>/dev/null || true
fi

# ═══════════════════════════════════════════════════════════════
# STEP 2b: K3S SERVER IDENTITY (required for SQLite restore)
# ═══════════════════════════════════════════════════════════════
#
# k3s uses the server token as the passphrase that encrypts bootstrap data
# inside the datastore. A state.db restored without the matching
# /var/lib/rancher/k3s/server/token is unusable. tls/cred are carried too so
# the cluster CA — and therefore the existing kubeconfig — survives a rebuild
# on a new machine. See docs/adr/0011-backup-restore.md.

section "k3s server identity"
remote_state="/tmp/k3s-server-state-$TS.tar.gz"
if ssh_root_node "$cp_node" "$remote_state" <<'REMOTE'
set -euo pipefail
out="$1"
base=/var/lib/rancher/k3s/server
[[ -f "$base/token" ]] || { echo "server token not found under $base"; exit 3; }
# token: decrypts bootstrap data; node-token: joins agents; tls/cred: cluster
# CA, serving and client certs. The datastore itself is backed up separately.
tar -C "$base" -czf "$out" token node-token tls cred
gzip -t "$out"
REMOTE
then
  if ssh_sudo "$cp_node" cat "$remote_state" > "$DEST/k3s-server-state.tar.gz" \
     && gzip -t "$DEST/k3s-server-state.tar.gz" 2>/dev/null; then
    success "server identity ($(du -h "$DEST/k3s-server-state.tar.gz" | cut -f1), token + tls + cred)"
  else
    bad "server identity transfer failed"
  fi
  ssh_sudo "$cp_node" rm -f "$remote_state" 2>/dev/null || true
else
  bad "server identity archive failed on $cp_node"
  ssh_sudo "$cp_node" rm -f "$remote_state" 2>/dev/null || true
fi

# ═══════════════════════════════════════════════════════════════
# STEP 3: LOCAL-PATH PERSISTENT VOLUMES
# ═══════════════════════════════════════════════════════════════

section "PersistentVolume data (local-path)"
pv_found=0
while IFS='|' read -r node _ip _user _role _mem _key; do
  [[ -z "$node" ]] && continue
  if ssh_sudo "$node" test -d /var/lib/rancher/k3s/storage 2>/dev/null; then
    pv_found=1
    rc=0
    ssh_sudo "$node" tar --warning=no-file-changed \
      -C /var/lib/rancher/k3s/storage -czf - . \
      > "$DEST/pvc-storage-$node.tar.gz" 2>/dev/null || rc=$?
    # tar exit 1 means "some files changed while being read". Prometheus's
    # TSDB is live, so that is expected and the archive is still usable.
    if [[ $rc -le 1 ]] && gzip -t "$DEST/pvc-storage-$node.tar.gz" 2>/dev/null; then
      if [[ $rc -eq 1 ]]; then
        warn "$node storage archived while files were changing (live Prometheus TSDB)"
      fi
      success "$node storage archived ($(du -h "$DEST/pvc-storage-$node.tar.gz" | cut -f1))"
    else
      bad "$node storage archive failed (tar exit $rc)"
      command rm -f "$DEST/pvc-storage-$node.tar.gz"
    fi
  else
    info "$node has no local-path storage (nothing to archive)"
  fi
done < <(inv_all)

if [[ $pv_found -eq 0 ]]; then
  warn "no local-path storage found on any node — PVC data was not captured"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 4: SOPS AGE KEY (OPTIONAL, SENSITIVE)
# ═══════════════════════════════════════════════════════════════

section "SOPS age key"
if [[ $WITH_AGE_KEY -eq 1 ]]; then
  if [[ -f "$REPO_DIR/.local/sops/age/keys.txt" ]]; then
    install -m 600 "$REPO_DIR/.local/sops/age/keys.txt" "$DEST/age-keys.txt"
    warn "age private key copied into the backup — store this backup encrypted"
    success "age key included (age-keys.txt, mode 600)"
  else
    bad "age key not found at .local/sops/age/keys.txt"
  fi
else
  info "age key NOT included (pass --with-age-key to include it)"
  warn "without the age key, the SOPS secrets in git cannot be decrypted after a rebuild"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 5: MANIFEST
# ═══════════════════════════════════════════════════════════════

section "Manifest"
{
  echo "backup:    $TS"
  echo "host:      $(hostname)"
  echo "git:       $(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  echo "age-key:   $([[ $WITH_AGE_KEY -eq 1 ]] && echo included || echo omitted)"
  echo "nodes:"
  while IFS='|' read -r node ip _user role _mem _key; do
    [[ -z "$node" ]] && continue
    ver=$(ssh_node "$node" 'k3s --version 2>/dev/null | head -1' || true)
    echo "  - $node $ip $role ${ver:-k3s-version-unknown}"
  done < <(inv_all)
  echo "files:"
  ( cd "$DEST" && sha256sum -- * 2>/dev/null | grep -v ' MANIFEST.txt$' || true )
} > "$DEST/MANIFEST.txt"
success "MANIFEST.txt written"

# ═══════════════════════════════════════════════════════════════
# STEP 6: RETENTION
# ═══════════════════════════════════════════════════════════════

section "Retention (keep $KEEP)"
mapfile -t old < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | head -n "-$KEEP")
if [[ ${#old[@]} -eq 0 ]]; then
  info "nothing to prune"
else
  for d in "${old[@]}"; do
    command rm -rf -- "$BACKUP_ROOT/$d"
    info "pruned $d"
  done
fi

# ═══════════════════════════════════════════════════════════════
# RESULT
# ═══════════════════════════════════════════════════════════════

section "Result"
ls -lh "$DEST"
summary
_exit_status=$?
complete_msg "$APP_NAME completed"
exit "$_exit_status"
