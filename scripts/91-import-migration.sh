#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/91-import-migration.sh     #
#   wasim hassan                       #
# ==================================== #
#
# 91-import-migration.sh — restore the homelab from a migration bundle.
#
# Run on the NEW Fedora host, from the extracted homelab repo, with the bundle
# directory available. Three explicit phases, because VM creation is
# interactive:
#
#   host     install packages, restore keys/configs, define the k8s network
#   macs     pin the re-created VMs to the original MACs (static DHCP)
#   cluster  restore the k3s datastore + server identity into a fresh CP
#   pv       restore the Prometheus PV archive on the worker
#
# Between `host` and `cluster` you create the two VMs with the provisioner
# (`vm run`), run scripts/10-prepare-nodes.sh, and install k3s normally; the
# cluster phase stops k3s before replacing the datastore. Full procedure:
# docs/runbooks/12-migrate-host.md
#
# Usage:  ./scripts/91-import-migration.sh host    --bundle ~/k8s-homelab-migration-YYYYMMDD
#         ./scripts/91-import-migration.sh macs    --bundle ... --yes
#         ./scripts/91-import-migration.sh cluster --bundle ... --yes
#         ./scripts/91-import-migration.sh pv      --bundle ... --yes
#
# Exit:   0 = phase completed, 1 = something failed.

set -uo pipefail

APP_NAME="Import migration bundle"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

SUBCMD="${1:-}"
shift || true

BUNDLE_DIR=""
ASSUME_YES=0
SKIP_PACKAGES=0
NO_NEXT_STEPS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle) BUNDLE_DIR="${2:-}"; shift ;;
    --yes|-y) ASSUME_YES=1 ;;
    --skip-packages) SKIP_PACKAGES=1 ;;
    --no-next-steps) NO_NEXT_STEPS=1 ;;
    -h|--help)
      sed -n '2,35p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

[[ -n "$BUNDLE_DIR" ]] || die "--bundle is required (the extracted migration directory)"
[[ -d "$BUNDLE_DIR" ]] || die "bundle not found: $BUNDLE_DIR"
BUNDLE_DIR="$(cd "$BUNDLE_DIR" && pwd)"
[[ -f "$BUNDLE_DIR/MANIFEST.txt" ]] || die "not a migration bundle (no MANIFEST.txt): $BUNDLE_DIR"

cp_node=$(inv_role_one control-plane | cut -d'|' -f1)
worker_node=$(inv_role_one worker | cut -d'|' -f1)
[[ -n "$cp_node" && -n "$worker_node" ]] || die "inventory must define one control-plane and one worker"

require_cmd ssh
require_cmd scp
require_cmd python3

heading "$APP_NAME — ${SUBCMD:-help}"

confirm_or_die() {
  [[ $ASSUME_YES -eq 1 ]] && return 0
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || die "cancelled"
}

# ═══════════════════════════════════════════════════════════════
# HOST
# ═══════════════════════════════════════════════════════════════

import_host() {
  section "Packages"
  if [[ $SKIP_PACKAGES -eq 1 ]]; then
    info "skipping package installation (--skip-packages)"
  else
    local core="libvirt-daemon-kvm libvirt-client virt-install qemu-kvm genisoimage podman python3-pyyaml tlp zstd rsync git openssh-clients"
    # shellcheck disable=SC2086
    if sudo dnf install -y $core; then
      success "core packages installed"
    else
      bad "core package installation failed"
    fi
    local optional="starship eza tree neovim"
    # shellcheck disable=SC2086
    sudo dnf install -y $optional >/dev/null 2>&1 \
      && success "optional packages installed" \
      || warn "some optional packages were unavailable (starship/eza/tree/neovim)"
  fi

  section "Groups and services"
  sudo usermod -aG libvirt,kvm "$USER" && success "added $USER to libvirt,kvm (log out/in to apply)"
  for unit in virtqemud.socket virtnetworkd.socket virtstoraged.socket virtlogd.socket; do
    if sudo systemctl enable --now "$unit" >/dev/null 2>&1; then
      success "$unit enabled"
    else
      warn "$unit not available or failed to start"
    fi
  done
  sudo systemctl enable --now tlp >/dev/null 2>&1 && success "TLP enabled" || warn "TLP not enabled"

  section "Secrets"
  install -d -m 700 "$REPO_DIR/.local/ssh" "$REPO_DIR/.local/sops/age" "$REPO_DIR/.local/kube"
  # The devcontainer bind-mounts these paths; they must exist even if empty.
  mkdir -p "$HOME/.config/nvim" "$REPO_DIR/.local/cache/k3s-homelab"
  install -m 600 "$BUNDLE_DIR/secrets/age-keys.txt" "$REPO_DIR/.local/sops/age/keys.txt" \
    && success "SOPS age key"
  install -m 600 "$BUNDLE_DIR/secrets/k8s-homelab-kvm" "$REPO_DIR/.local/ssh/k8s-homelab-kvm" \
    && success "node SSH key"
  install -m 644 "$BUNDLE_DIR/secrets/k8s-homelab-kvm.pub" "$REPO_DIR/.local/ssh/k8s-homelab-kvm.pub" \
    && success "node SSH public key"
  install -m 600 "$BUNDLE_DIR/secrets/kubeconfig" "$REPO_DIR/.local/kube/config" \
    && success "kubeconfig (valid only if the server TLS was restored)"

  section "SSH config and /etc/hosts"
  cat > "$REPO_DIR/.local/ssh/config" <<'EOF'
Host k8s-cp-01
    HostName 192.168.123.11
    User ratlab
    IdentityFile ~/Sync/Repos/k8s-homelab-kvm/.local/ssh/k8s-homelab-kvm
    IdentitiesOnly yes

Host k8s-worker-01
    HostName 192.168.123.12
    User ratlab
    IdentityFile ~/Sync/Repos/k8s-homelab-kvm/.local/ssh/k8s-homelab-kvm
    IdentitiesOnly yes
EOF
  chmod 600 "$REPO_DIR/.local/ssh/config"
  if ! grep -q "Sync/Repos/k8s-homelab-kvm/.local/ssh/config" "$HOME/.ssh/config" 2>/dev/null; then
    { printf 'Include %%s\n' "$REPO_DIR/.local/ssh/config"; cat "$HOME/.ssh/config" 2>/dev/null; } > "$HOME/.ssh/config.tmp" \
      && mv "$HOME/.ssh/config.tmp" "$HOME/.ssh/config"
    success "SSH config included from repo .local/ssh/config"
  else
    info "SSH config include already present"
  fi

  if [[ -f "$BUNDLE_DIR/host/hosts.snippet" ]]; then
    while read -r line; do
      [[ -z "$line" ]] && continue
      if ! grep -qxF "$line" /etc/hosts; then
        echo "$line" | sudo tee -a /etc/hosts >/dev/null && info "hosts: $line"
      fi
    done < "$BUNDLE_DIR/host/hosts.snippet"
    success "/etc/hosts entries present"
  fi

  section "Desktop config (optional)"
  for pair in "starship.toml:$HOME/.config/starship.toml" "eza-theme.yml:$HOME/.config/eza/theme.yml" "devpod-config.yaml:$HOME/.devpod/config.yaml"; do
    src="${pair%%:*}"; dst="${pair#*:}"
    [[ -f "$BUNDLE_DIR/host/$src" ]] || continue
    mkdir -p "$(dirname "$dst")"
    [[ -f "$dst" ]] && cp "$dst" "$dst.bak"
    cp "$BUNDLE_DIR/host/$src" "$dst" && success "$src"
  done

  section "Libvirt network and pool"
  command -v virsh >/dev/null 2>&1 || die "virsh is missing — package installation failed"
  if sudo virsh net-info k8s >/dev/null 2>&1; then
    info "network k8s already defined"
  else
    sudo virsh net-define "$BUNDLE_DIR/vms/network-k8s.xml" >/dev/null && success "network k8s defined"
  fi
  sudo virsh net-start k8s >/dev/null 2>&1 || true
  sudo virsh net-autostart k8s >/dev/null 2>&1 && success "network k8s active + autostart"

  mkdir -p "$REPO_DIR/.local/vms"
  # qemu must be able to traverse $HOME to reach images stored there.
  if command -v setfacl >/dev/null 2>&1; then
    setfacl -m u:qemu:x "$HOME" 2>/dev/null && success "qemu execute ACL on $HOME"
  fi
  if sudo virsh pool-info cloudinit-vms >/dev/null 2>&1; then
    info "pool cloudinit-vms already defined"
  else
    sudo virsh pool-define "$BUNDLE_DIR/vms/pool-cloudinit-vms.xml" >/dev/null && success "pool cloudinit-vms defined"
  fi
  sudo virsh pool-start cloudinit-vms >/dev/null 2>&1 || true
  sudo virsh pool-autostart cloudinit-vms >/dev/null 2>&1 && success "pool cloudinit-vms active + autostart"

  if [[ $NO_NEXT_STEPS -eq 0 ]]; then
    section "Next steps"
    cat <<EOF
1. Log out and back in (group changes), then verify: virsh list --all
2. Create the control plane with 'vm run':
     distro Ubuntu 24.04 · name $cp_node · user ratlab · hostname $cp_node
     vCPU 2 · RAM 3072 · disk 30 · network k8s
     SSH key ~/.ssh/k8s-homelab-kvm.pub
3. Create the worker the same way: $worker_node · RAM 1536 · disk 30 · network k8s
4. Pin the original MACs:  ./scripts/91-import-migration.sh macs --bundle $BUNDLE_DIR --yes
5. Prepare the nodes:      ./scripts/10-prepare-nodes.sh
6. Install k3s on $cp_node with ./scripts/20-install-k3s-server.sh
   (the cluster restore stops k3s before replacing the datastore)
7. Restore the cluster:    ./scripts/91-import-migration.sh cluster --bundle $BUNDLE_DIR --yes
8. Join the worker (scripts/30-join-worker.sh), then restore PV data:
                           ./scripts/91-import-migration.sh pv --bundle $BUNDLE_DIR --yes
EOF
  fi
}

# ═══════════════════════════════════════════════════════════════
# MACS
# ═══════════════════════════════════════════════════════════════

import_macs() {
  require_cmd virsh
  confirm_or_die "Shut down both VMs and pin their NIC MACs to the saved values?"
  for node in "$cp_node" "$worker_node"; do
    local old_xml="$BUNDLE_DIR/vms/$node.xml"
    [[ -f "$old_xml" ]] || { bad "missing $old_xml"; continue; }
    local old_mac new_mac tmp
    old_mac=$(grep -o "mac address='[^']*'" "$old_xml" | head -1 | cut -d"'" -f2)
    [[ -n "$old_mac" ]] || { bad "$node: no MAC in saved XML"; continue; }

    sudo virsh shutdown "$node" >/dev/null 2>&1 || true
    for _ in $(seq 1 24); do
      [[ "$(sudo virsh domstate "$node" 2>/dev/null | head -1)" == "shut off" ]] && break
      sleep 5
    done

    tmp=$(mktemp)
    # shellcheck disable=SC2024  # the redirect is intentionally the user's temp file
    sudo virsh dumpxml --inactive "$node" > "$tmp" 2>/dev/null || { bad "$node: dumpxml failed"; continue; }
    new_mac=$(grep -o "mac address='[^']*'" "$tmp" | head -1 | cut -d"'" -f2)
    sed -i "s/mac address='$new_mac'/mac address='$old_mac'/" "$tmp"
    if sudo virsh define "$tmp" >/dev/null 2>&1; then
      success "$node pinned to $old_mac"
    else
      bad "$node define failed"
    fi
    command rm -f "$tmp"
    sudo virsh start "$node" >/dev/null 2>&1 || true
  done
  info "wait for the static DHCP leases (.11 / .12) before installing k3s"
}

# ═══════════════════════════════════════════════════════════════
# CLUSTER
# ═══════════════════════════════════════════════════════════════

import_cluster() {
  local db="$BUNDLE_DIR/cluster/k3s-state.db.gz"
  local state="$BUNDLE_DIR/cluster/k3s-server-state.tar.gz"
  [[ -f "$db" && -f "$state" ]] || die "cluster/ is missing k3s-state.db.gz or k3s-server-state.tar.gz"

  if ssh_node "$cp_node" 'systemctl is-active k3s' 2>/dev/null | grep -q '^active'; then
    warn "k3s is running on $cp_node — the restore will stop it"
  fi
  confirm_or_die "Replace the datastore and server identity on $cp_node with the bundle?"

  section "Transfer"
  scp -q -o BatchMode=yes "$db" "$cp_node:/tmp/k3s-state.db.gz" && success "datastore transferred"
  scp -q -o BatchMode=yes "$state" "$cp_node:/tmp/k3s-server-state.tar.gz" && success "server identity transferred"

  section "Restore"
  if ssh_root_node "$cp_node" <<'REMOTE'
set -euo pipefail
ts=$(date -u +%Y%m%dT%H%M%SZ)
keep="/root/k3s-pre-restore-$ts"
mkdir -p "$keep"
systemctl stop k3s 2>/dev/null || true

base=/var/lib/rancher/k3s/server
# Preserve whatever the fresh install created.
for p in db token node-token tls cred; do
  [[ -e "$base/$p" ]] && cp -a "$base/$p" "$keep/" || true
done

# Datastore: the token alongside it is what makes it decryptable.
mkdir -p "$base/db"
rm -f "$base/db/state.db" "$base/db/state.db-wal" "$base/db/state.db-shm"
gunzip -c /tmp/k3s-state.db.gz > "$base/db/state.db"
chmod 600 "$base/db/state.db"

# Server identity: token, node-token, cluster CA/certs.
tar -C "$base" -xzf /tmp/k3s-server-state.tar.gz

# Force regeneration of the admin kubeconfig from the restored TLS.
rm -f /etc/rancher/k3s/k3s.yaml

systemctl start k3s
echo "restored; previous server state kept in $keep"
REMOTE
  then
    success "server state restored on $cp_node"
  else
    bad "remote restore failed — inspect journalctl -u k3s on $cp_node"
    return 1
  fi

  section "Waiting for the API"
  local ready=0
  for _ in $(seq 1 40); do
    if ssh_node "$cp_node" 'sudo -n k3s kubectl get --raw /readyz >/dev/null 2>&1'; then
      ready=1; break
    fi
    sleep 6
  done
  [[ $ready -eq 1 ]] || { bad "API did not become ready"; return 1; }
  success "API is ready"

  # The restored datastore still contains the old worker Node object.
  ssh_node "$cp_node" 'sudo -n k3s kubectl delete node '"$worker_node"' --ignore-not-found=true' >/dev/null 2>&1 \
    && success "stale $worker_node Node object removed" \
    || warn "could not remove the stale worker Node object (remove it manually)"

  if [[ $NO_NEXT_STEPS -eq 0 ]]; then
    section "Next steps"
    cat <<EOF
1. Join the worker: ./scripts/30-join-worker.sh
2. Verify:          ssh $cp_node 'sudo k3s kubectl get nodes'
3. Restore PV data: ./scripts/91-import-migration.sh pv --bundle $BUNDLE_DIR --yes
4. Refresh host kubeconfig if needed:
   ssh $cp_node 'sudo cat /etc/rancher/k3s/k3s.yaml' > ~/.kube/config
   (replace 127.0.0.1 with 192.168.123.11)
EOF
  fi
}

# ═══════════════════════════════════════════════════════════════
# PV
# ═══════════════════════════════════════════════════════════════

import_pv() {
  local archive="$BUNDLE_DIR/cluster/pvc-storage-$worker_node.tar.gz"
  [[ -f "$archive" ]] || die "missing $archive"
  confirm_or_die "Stop k3s on $worker_node and extract the PV archive into /var/lib/rancher/k3s/storage?"
  scp -q -o BatchMode=yes "$archive" "$worker_node:/tmp/pvc-storage.tar.gz" && success "archive transferred"
  if ssh_root_node "$worker_node" <<'REMOTE'
set -euo pipefail
# A worker runs k3s-agent, not k3s; detect which unit exists.
if systemctl cat k3s-agent.service >/dev/null 2>&1; then
  svc=k3s-agent
else
  svc=k3s
fi
systemctl stop "$svc" 2>/dev/null || true
mkdir -p /var/lib/rancher/k3s/storage
tar -C /var/lib/rancher/k3s/storage -xzf /tmp/pvc-storage.tar.gz
systemctl start "$svc"
REMOTE
  then
    success "PV data restored on $worker_node"
  else
    bad "PV restore failed on $worker_node"
    return 1
  fi
}

# ═══════════════════════════════════════════════════════════════
# DISPATCH
# ═══════════════════════════════════════════════════════════════

case "$SUBCMD" in
  host)    import_host ;;
  macs)    import_macs ;;
  cluster) import_cluster ;;
  pv)      import_pv ;;
  ""|-h|--help)
    sed -n '2,35p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) die "unknown subcommand: $SUBCMD (host|macs|cluster|pv)" ;;
esac

section "Result"
summary
_exit_status=$?
complete_msg "$APP_NAME completed"
exit "$_exit_status"
