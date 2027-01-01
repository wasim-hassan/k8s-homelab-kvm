#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/90-export-migration.sh     #
#   wasim hassan                       #
# ==================================== #
#
# 90-export-migration.sh — pack the homelab into one portable bundle.
#
# The bundle is a *rebuild* kit, not a disk clone: it carries the git working
# tree, a fresh cluster backup, the k3s server identity (token/tls/cred), the
# host configuration and the keys needed to bring the cluster back on a new
# Fedora host. VM disks are not included; the VMs are re-provisioned with the
# kvm-vm-provisioner and the datastore is restored into the fresh control
# plane. See docs/runbooks/12-migrate-host.md.
#
# Run on the current host. By default the script starts the VMs, takes a fresh
# backup with 50-backup.sh, then shuts down only the VMs it started.
#
# Usage:  ./scripts/90-export-migration.sh
#         ./scripts/90-export-migration.sh --no-encrypt
#         ./scripts/90-export-migration.sh --no-backup      # use latest backup
#         ./scripts/90-export-migration.sh --passphrase-file /run/media/.../pass
#         ./scripts/90-export-migration.sh --encrypt-only ~/bundle.tar.zst
#
# Exit:   0 = bundle written and verified, 1 = at least one failure.

set -uo pipefail

APP_NAME="Export migration bundle"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

OUTPUT_DIR="$HOME"
BUNDLE_NAME="k8s-homelab-migration-$(date -u +%Y%m%d)"
DO_BACKUP=1
DO_ENCRYPT=1
KEEP_PLAIN=0
PASSPHRASE_FILE=""
ENCRYPT_ONLY=""
STAGING=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) OUTPUT_DIR="${2:-}"; shift ;;
    --name) BUNDLE_NAME="${2:-}"; shift ;;
    --no-backup) DO_BACKUP=0 ;;
    --no-encrypt) DO_ENCRYPT=0 ;;
    --keep-plain) KEEP_PLAIN=1 ;;
    --passphrase-file) PASSPHRASE_FILE="${2:-}"; shift ;;
    --encrypt-only) ENCRYPT_ONLY="${2:-}"; shift ;;
    -h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

require_cmd virsh
require_cmd tar
require_cmd zstd
require_cmd sha256sum
require_cmd python3
require_cmd ssh

heading "$APP_NAME"

# ═══════════════════════════════════════════════════════════════
# HELPERS
# ═══════════════════════════════════════════════════════════════

vm_state() { virsh domstate "$1" 2>/dev/null | head -1; }

wait_cluster_ready() {
  local out ready
  for _ in $(seq 1 40); do
    out=$(ssh_node "$cp_node" 'sudo -n k3s kubectl get nodes --no-headers 2>/dev/null' 2>/dev/null || true)
    ready=$(printf '%s\n' "$out" | grep -c ' Ready ' || true)
    if [[ "$ready" -ge 2 ]]; then
      return 0
    fi
    sleep 6
  done
  return 1
}

encrypt_archive() {
  local src="$1" dst="$1.gpg" tmp_pass="" prompted=0

  if [[ -n "$PASSPHRASE_FILE" ]]; then
    [[ -r "$PASSPHRASE_FILE" ]] || { bad "passphrase file not readable: $PASSPHRASE_FILE"; return 1; }
  else
    local p1 p2
    read -rsp "Passphrase for $BUNDLE_NAME.tar.zst.gpg: " p1; echo
    read -rsp "Repeat passphrase: " p2; echo
    [[ -n "$p1" && "$p1" == "$p2" ]] || { bad "passphrases do not match"; return 1; }
    tmp_pass=$(mktemp)
    chmod 600 "$tmp_pass"
    printf '%s' "$p1" > "$tmp_pass"
    PASSPHRASE_FILE="$tmp_pass"
    prompted=1
  fi

  if ! gpg --batch --yes --symmetric --cipher-algo AES256 --s2k-digest-algo SHA512 \
        --pinentry-mode loopback --passphrase-file "$PASSPHRASE_FILE" \
        -o "$dst" "$src"; then
    bad "gpg encryption failed"
    [[ $prompted -eq 1 ]] && command rm -f "$tmp_pass"
    return 1
  fi

  if gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$PASSPHRASE_FILE" \
        -d "$dst" 2>/dev/null | tar --zstd -tf - >/dev/null 2>&1; then
    success "encrypted bundle verified ($(du -h "$dst" | cut -f1))"
  else
    bad "encrypted bundle failed verification"
    [[ $prompted -eq 1 ]] && command rm -f "$tmp_pass"
    return 1
  fi

  [[ $prompted -eq 1 ]] && command rm -f "$tmp_pass"
  return 0
}

# --encrypt-only: encrypt an existing archive and exit.
if [[ -n "$ENCRYPT_ONLY" ]]; then
  [[ -f "$ENCRYPT_ONLY" ]] || die "archive not found: $ENCRYPT_ONLY"
  section "Encrypting existing archive"
  if encrypt_archive "$ENCRYPT_ONLY"; then
    if [[ $KEEP_PLAIN -eq 0 ]]; then
      if command -v shred >/dev/null 2>&1; then
        shred -u -- "$ENCRYPT_ONLY" && info "shredded plaintext archive"
      else
        command rm -f -- "$ENCRYPT_ONLY" && info "removed plaintext archive"
      fi
    fi
    complete_msg "$APP_NAME completed"
    exit 0
  fi
  complete_msg "$APP_NAME failed"
  exit 1
fi

# ═══════════════════════════════════════════════════════════════
# STEP 1: FRESH BACKUP (optional)
# ═══════════════════════════════════════════════════════════════

cp_node=$(inv_role_one control-plane | cut -d'|' -f1)
worker_node=$(inv_role_one worker | cut -d'|' -f1)
[[ -n "$cp_node" && -n "$worker_node" ]] || die "inventory must define one control-plane and one worker"

started_cp=0
started_worker=0

if [[ $DO_BACKUP -eq 1 ]]; then
  section "Fresh cluster backup"
  for node in "$cp_node" "$worker_node"; do
    state=$(vm_state "$node")
    if [[ "$state" == "running" ]]; then
      info "$node already running — leaving it as-is"
    else
      info "starting $node"
      virsh start "$node" >/dev/null 2>&1 || die "could not start $node"
      [[ "$node" == "$cp_node" ]] && started_cp=1 || started_worker=1
    fi
  done

  if wait_cluster_ready; then
    success "cluster is ready (both nodes Ready)"
  else
    bad "cluster did not become ready in time — cannot take a backup"
    complete_msg "$APP_NAME aborted"
    exit 1
  fi

  "$SCRIPT_DIR/50-backup.sh" || { bad "50-backup.sh failed"; complete_msg "$APP_NAME aborted"; exit 1; }

  # Stop only the VMs this script started, so a running lab is left untouched.
  if [[ $started_worker -eq 1 ]]; then
    info "shutting down $worker_node (started by this script)"
    ssh_node "$worker_node" 'sudo -n poweroff' >/dev/null 2>&1 || true
  fi
  if [[ $started_cp -eq 1 ]]; then
    info "shutting down $cp_node (started by this script)"
    ssh_node "$cp_node" 'sudo -n poweroff' >/dev/null 2>&1 || true
  fi
  for node in "$worker_node" "$cp_node"; do
    if [[ "$node" == "$cp_node" && $started_cp -eq 0 ]] || [[ "$node" == "$worker_node" && $started_worker -eq 0 ]]; then
      continue
    fi
    for _ in $(seq 1 24); do
      [[ "$(vm_state "$node")" == "shut off" ]] && break
      sleep 5
    done
    if [[ "$(vm_state "$node")" == "shut off" ]]; then
      success "$node is shut off"
    else
      warn "$node is still $(vm_state "$node") — the bundle only needs the backup, continuing"
    fi
  done
else
  section "Using the latest existing backup"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 2: LOCATE INPUTS
# ═══════════════════════════════════════════════════════════════

section "Preconditions"

REPO_DIR_SRC="$REPO_DIR"
PROVISIONER_DIR="$HOME/Sync/Repos/kvm-vm-provisioner"
LATEST_BACKUP=$(find "$REPO_DIR/.local/backups/k8s-homelab" -mindepth 1 -maxdepth 1 -type d 2>/dev/null \
  | sort \
  | while read -r d; do [[ -f "$d/k3s-state.db.gz" && -f "$d/k3s-server-state.tar.gz" ]] && echo "$d"; done \
  | tail -1)

[[ -d "$REPO_DIR_SRC/.git" ]] || die "repo not found at $REPO_DIR_SRC"
[[ -d "$PROVISIONER_DIR" ]] || die "provisioner not found at $PROVISIONER_DIR"
[[ -n "$LATEST_BACKUP" ]] || die "no complete backup under ~/backups/k8s-homelab (need k3s-server-state.tar.gz)"
success "repo: $REPO_DIR_SRC"
success "provisioner: $PROVISIONER_DIR"
success "cluster backup: $(basename "$LATEST_BACKUP")"

dirty=$(git -C "$REPO_DIR_SRC" status --porcelain 2>/dev/null | wc -l)
if [[ "$dirty" -gt 0 ]]; then
  warn "repo has $dirty uncommitted/untracked files — they are included in the bundle"
fi

STAGING="$HOME/.cache/k8s-homelab-export/$BUNDLE_NAME"
command rm -rf -- "$STAGING"
mkdir -p "$STAGING"/{repo,cluster,host,secrets,vms,tools,cache} || die "cannot create staging dir"
success "staging: $STAGING"

# ═══════════════════════════════════════════════════════════════
# STEP 3: REPOSITORIES (working tree + history)
# ═══════════════════════════════════════════════════════════════

section "Repositories"
cp -a "$REPO_DIR_SRC" "$STAGING/repo/k8s-homelab-kvm" || die "could not copy the homelab repo"
cp -a "$PROVISIONER_DIR" "$STAGING/repo/kvm-vm-provisioner" || die "could not copy the provisioner"
success "k8s-homelab-kvm ($(du -sh "$STAGING/repo/k8s-homelab-kvm" | cut -f1), includes .git)"
success "kvm-vm-provisioner ($(du -sh "$STAGING/repo/kvm-vm-provisioner" | cut -f1))"

# ═══════════════════════════════════════════════════════════════
# STEP 4: CLUSTER BACKUP
# ═══════════════════════════════════════════════════════════════

section "Cluster backup"
cp -a "$LATEST_BACKUP"/. "$STAGING/cluster/" || die "could not copy the backup"
success "copied $(basename "$LATEST_BACKUP") ($(du -sh "$STAGING/cluster" | cut -f1))"

# ═══════════════════════════════════════════════════════════════
# STEP 5: VM + NETWORK DEFINITIONS
# ═══════════════════════════════════════════════════════════════

section "Libvirt definitions"
for node in "$cp_node" "$worker_node"; do
  if virsh dumpxml --inactive "$node" > "$STAGING/vms/$node.xml" 2>/dev/null; then
    success "$node XML"
  else
    bad "could not dump $node XML"
  fi
done
virsh net-dumpxml --inactive k8s > "$STAGING/vms/network-k8s.xml" 2>/dev/null \
  && success "k8s network XML" || bad "could not dump the k8s network"
# A minimal pool definition: pool-dumpxml includes live capacity/allocation and
# SELinux labels, which are host-specific noise on the target.
cat > "$STAGING/vms/pool-cloudinit-vms.xml" <<EOF
<pool type='dir'>
  <name>cloudinit-vms</name>
  <target>
    <path>$REPO_DIR/.local/vms</path>
  </target>
</pool>
EOF
success "cloudinit-vms pool XML"

# ═══════════════════════════════════════════════════════════════
# STEP 6: HOST CONFIGURATION
# ═══════════════════════════════════════════════════════════════

section "Host configuration"
grep -E '192\.168\.123\.|\.local' /etc/hosts > "$STAGING/host/hosts.snippet" 2>/dev/null \
  && success "hosts.snippet" || warn "no lab entries found in /etc/hosts"

cp "$HOME/.ssh/config" "$STAGING/host/ssh_config" 2>/dev/null && success "ssh_config" || warn "ssh config not copied"
cp "$HOME/.config/starship.toml" "$STAGING/host/starship.toml" 2>/dev/null && success "starship.toml" || warn "starship.toml not copied"
cp "$HOME/.config/eza/theme.yml" "$STAGING/host/eza-theme.yml" 2>/dev/null && success "eza theme" || warn "eza theme not copied"
cp "$HOME/.devpod/config.yaml" "$STAGING/host/devpod-config.yaml" 2>/dev/null && success "devpod config" || warn "devpod config not copied"
if [[ -d /etc/tlp.d ]]; then
  mkdir -p "$STAGING/host/tlp.d"
  cp /etc/tlp.d/*.conf "$STAGING/host/tlp.d/" 2>/dev/null && success "TLP config"
fi

cat > "$STAGING/host/bashrc.snippet" <<'EOF'
# k8s-homelab-kvm — VM lifecycle helpers (see kvm-vm-provisioner/README.md)
kvm() { "$HOME/Sync/Repos/kvm-vm-provisioner/scripts/kvm-toggle.sh" "$@"; }
vm()  { "$HOME/Sync/Repos/kvm-vm-provisioner/scripts/vm-creator.sh" "$@"; }
EOF
success "bashrc.snippet"

{
  echo "# Reference list for Fedora 45 Sway (bare metal)."
  echo "# Install the core set with the command in runbook 12, §2."
  echo "# The comment lines below are not package names."
  echo "libvirt-daemon-kvm libvirt-client virt-install qemu-kvm genisoimage"
  echo "podman python3-pyyaml tlp zstd rsync git openssh-clients"
  echo "starship eza tree neovim"
} > "$STAGING/host/packages.txt"
{
  echo "# Reference: installed versions on the source host ($(hostname))"
  rpm -qa 2>/dev/null | grep -E '^(libvirt|qemu-kvm|virt-install|genisoimage|podman|python3-pyyaml|tlp|zstd|rsync|git|openssh|starship|eza|neovim|age|gpg)' | sort
} >> "$STAGING/host/packages.txt"
success "packages.txt"

# ═══════════════════════════════════════════════════════════════
# STEP 7: SECRETS (mode 700)
# ═══════════════════════════════════════════════════════════════

section "Secrets"
chmod 700 "$STAGING/secrets"
copy_secret() {
  local src="$1" dst="$2"
  if [[ -f "$src" ]]; then
    install -m 600 "$src" "$STAGING/secrets/$dst" && success "$dst"
  else
    warn "missing: $src"
  fi
}
copy_secret "$REPO_DIR/.local/sops/age/keys.txt" "age-keys.txt"
copy_secret "$REPO_DIR/.local/ssh/k8s-homelab-kvm" "k8s-homelab-kvm"
copy_secret "$REPO_DIR/.local/ssh/k8s-homelab-kvm.pub" "k8s-homelab-kvm.pub"
copy_secret "$REPO_DIR/.local/kube/config" "kubeconfig"

# ═══════════════════════════════════════════════════════════════
# STEP 8: TOOLS + CACHE
# ═══════════════════════════════════════════════════════════════

section "Tools and cache"
if [[ -x "$HOME/.local/bin/devpod" ]]; then
  install -m 755 "$HOME/.local/bin/devpod" "$STAGING/tools/devpod" && success "devpod binary"
else
  warn "devpod binary not found at ~/.local/bin/devpod (download v0.6.15 on the target)"
fi
k3s_bin=$(find "$HOME/.cache/k3s-homelab" -maxdepth 1 -type f -name 'k3s-*' 2>/dev/null | head -1)
if [[ -n "$k3s_bin" ]]; then
  install -m 755 "$k3s_bin" "$STAGING/cache/$(basename "$k3s_bin")" && success "k3s binary cache"
else
  warn "k3s binary cache not found (scripts will download it on the target)"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 9: README + MANIFEST
# ═══════════════════════════════════════════════════════════════

section "README and manifest"
if [[ -f "$REPO_DIR_SRC/docs/runbooks/12-migrate-host.md" ]]; then
  cp "$REPO_DIR_SRC/docs/runbooks/12-migrate-host.md" "$STAGING/README.md"
  success "README.md (runbook 12)"
else
  warn "runbook 12 not found — bundle has no README"
fi

cat > "$STAGING/restore-all.sh" <<'EOF'
#!/usr/bin/env bash
# One-command restore: see README.md (runbook 12).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$here/repo/k8s-homelab-kvm/scripts/99-migrate-all.sh" --bundle "$here" "$@"
EOF
chmod 755 "$STAGING/restore-all.sh"
success "restore-all.sh wrapper"

{
  echo "bundle:    $BUNDLE_NAME"
  echo "created:   $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "source:    $(hostname)"
  echo "git:       $(git -C "$REPO_DIR_SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  echo "git-dirty: $dirty file(s)"
  echo "backup:    $(basename "$LATEST_BACKUP")"
  echo "nodes:"
  if [[ -f "$STAGING/cluster/MANIFEST.txt" ]]; then
    sed -n '/^nodes:/,/^files:/p' "$STAGING/cluster/MANIFEST.txt" | sed '1d;$d'
  else
    echo "  - (see cluster/MANIFEST.txt)"
  fi
  echo "contents:"
  echo "  restore-all.sh  one-command restore wrapper"
  echo "  repo/      git working trees (incl. .git and uncommitted files)"
  echo "  cluster/   k3s state.db, server token/tls/cred, PV archive"
  echo "  secrets/   age key, node SSH key, kubeconfig"
  echo "  vms/       domain and network XML (MACs, RAM, disks)"
  echo "  host/      /etc/hosts, ssh config, TLP, shell helpers, package list"
  echo "  tools/     devpod binary"
  echo "  cache/     k3s binary"
  echo "sha256:"
  ( cd "$STAGING" && find . -type f ! -name MANIFEST.txt -print0 | sort -z | xargs -0 sha256sum )
} > "$STAGING/MANIFEST.txt"
success "MANIFEST.txt"

# ═══════════════════════════════════════════════════════════════
# STEP 10: ARCHIVE
# ═══════════════════════════════════════════════════════════════

section "Archive"
mkdir -p "$OUTPUT_DIR" || die "cannot create $OUTPUT_DIR"
ARCHIVE="$OUTPUT_DIR/$BUNDLE_NAME.tar.zst"
info "creating $ARCHIVE (this can take a few minutes)"
if ZSTD_CLEVEL=9 tar -C "$STAGING" --zstd -cf "$ARCHIVE" .; then
  chmod 600 "$ARCHIVE"
  success "archive created ($(du -h "$ARCHIVE" | cut -f1))"
else
  die "tar/zstd failed"
fi

if ! tar -tf "$ARCHIVE" >/dev/null 2>&1; then
  die "archive failed to list"
fi
success "archive lists cleanly ($(tar -tf "$ARCHIVE" | wc -l) entries)"

# ═══════════════════════════════════════════════════════════════
# STEP 11: ENCRYPT
# ═══════════════════════════════════════════════════════════════

section "Encryption"
if [[ $DO_ENCRYPT -eq 1 ]]; then
  if encrypt_archive "$ARCHIVE"; then
    if [[ $KEEP_PLAIN -eq 0 ]]; then
      if command -v shred >/dev/null 2>&1; then
        shred -u -- "$ARCHIVE" && info "shredded plaintext archive"
      else
        command rm -f -- "$ARCHIVE" && info "removed plaintext archive"
      fi
    else
      warn "plaintext archive kept: $ARCHIVE"
    fi
    FINAL="$ARCHIVE.gpg"
  else
    bad "encryption failed — plaintext archive kept at $ARCHIVE"
    FINAL="$ARCHIVE"
  fi
else
  warn "encryption skipped (--no-encrypt). Encrypt before moving it off this host:"
  warn "  gpg --symmetric --cipher-algo AES256 -o \"$ARCHIVE.gpg\" \"$ARCHIVE\""
  FINAL="$ARCHIVE"
fi

command rm -rf -- "$STAGING"

section "Result"
ls -lh "$FINAL"
summary
_exit_status=$?
complete_msg "$APP_NAME completed"
exit "$_exit_status"
