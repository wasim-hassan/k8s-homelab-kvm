#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/99-migrate-all.sh          #
#   wasim hassan                       #
# ==================================== #
#
# 99-migrate-all.sh — one-command restore of the homelab on a new host.
#
# Takes an extracted migration bundle (built by 90-export-migration.sh) and
# performs the whole migration: host packages and configs, non-interactive VM
# creation, node preparation, k3s server install, datastore/server-identity
# restore, worker join, PV restore and a verification pass.
#
# The bundle also ships a thin wrapper at its root:
#
#   ./restore-all.sh
#
# which calls this script. Run as your normal user (it uses sudo); running as
# root is refused because $HOME would be wrong.
#
# Flags:
#   --bundle DIR       extracted bundle (required unless run via restore-all.sh)
#   --from PHASE       resume at host|vms|nodes|cp|worker|pv|verify|devpod
#   --yes              no confirmation prompts
#   --skip-packages    skip dnf package installation (host phase)
#   --image PATH       use a local Ubuntu 24.04 cloud image instead of downloading
#   --with-devpod      build the Devpod workspace at the end
#   --dry-run          print the plan and exit (no changes)
#
# Exit: 0 = cluster restored and verified, 1 = a phase failed.

set -uo pipefail

APP_NAME="Migrate homelab"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

ORIG_ARGS=("$@")
BUNDLE_DIR=""
ASSUME_YES=0
SKIP_PACKAGES=0
IMAGE_PATH=""
WITH_DEVPOD=0
FROM_PHASE="host"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle) BUNDLE_DIR="${2:-}"; shift ;;
    --from) FROM_PHASE="${2:-}"; shift ;;
    --image) IMAGE_PATH="${2:-}"; shift ;;
    --yes|-y) ASSUME_YES=1 ;;
    --skip-packages) SKIP_PACKAGES=1 ;;
    --with-devpod) WITH_DEVPOD=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,35p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

# When executed from the bundle root wrapper there is no --bundle; detect it.
if [[ -z "$BUNDLE_DIR" && -f "$SCRIPT_DIR/MANIFEST.txt" && -d "$SCRIPT_DIR/repo/k8s-homelab-kvm" ]]; then
  BUNDLE_DIR="$SCRIPT_DIR"
fi
[[ -n "$BUNDLE_DIR" ]] || die "--bundle is required (the extracted migration directory)"
[[ -d "$BUNDLE_DIR" ]] || die "bundle not found: $BUNDLE_DIR"
BUNDLE_DIR="$(cd "$BUNDLE_DIR" && pwd)"
[[ -f "$BUNDLE_DIR/MANIFEST.txt" ]] || die "not a migration bundle (no MANIFEST.txt): $BUNDLE_DIR"

heading "$APP_NAME"

# ═══════════════════════════════════════════════════════════════
# PRECHECKS
# ═══════════════════════════════════════════════════════════════

section "Preconditions"
[[ $EUID -ne 0 ]] || die "run as your normal user, not root (the script uses sudo itself)"
success "running as $USER"

for f in cluster/k3s-state.db.gz cluster/k3s-server-state.tar.gz \
         secrets/age-keys.txt secrets/k8s-homelab-kvm secrets/kubeconfig \
         vms/network-k8s.xml vms/k8s-cp-01.xml vms/k8s-worker-01.xml; do
  [[ -e "$BUNDLE_DIR/$f" ]] || die "bundle is missing $f"
done
success "bundle has the required state and secrets"

fedora_version=$(rpm -E %fedora 2>/dev/null || echo "?")
if [[ "$fedora_version" == "45" ]]; then
  success "Fedora 45"
else
  warn "this is Fedora $fedora_version — the runbook targets Fedora 45 Sway"
fi

avail_gb=$(df -Pk "$HOME" | awk 'NR==2 {printf "%d", $4/1024/1024}')
if [[ "$avail_gb" -lt 10 ]]; then
  warn "only ${avail_gb} GiB free under $HOME — the VMs need room for two 30 GiB sparse disks"
else
  success "${avail_gb} GiB free"
fi

PHASES=(host vms nodes cp worker pv verify)
[[ $WITH_DEVPOD -eq 1 ]] && PHASES+=(devpod)

start_index=0
found=0
for i in "${!PHASES[@]}"; do
  if [[ "${PHASES[$i]}" == "$FROM_PHASE" ]]; then start_index=$i; found=1; fi
done
[[ $found -eq 1 ]] || die "unknown phase: $FROM_PHASE (host|vms|nodes|cp|worker|pv|verify|devpod)"

if [[ $DRY_RUN -eq 1 ]]; then
  section "Plan (dry run)"
  printf 'bundle: %s\n' "$BUNDLE_DIR"
  printf 'repo:   %s\n' "$SCRIPT_DIR/.."
  printf 'phases: %s\n' "${PHASES[*]}"
  printf 'start:  %s\n' "$FROM_PHASE"
  printf 'devpod: %s\n' "$([[ $WITH_DEVPOD -eq 1 ]] && echo build || echo install-only)"
  exit 0
fi

sudo -v || die "sudo is required"
success "sudo credentials cached"

# ═══════════════════════════════════════════════════════════════
# TARGET REPO
# ═══════════════════════════════════════════════════════════════

TARGET_REPO="$HOME/Sync/Repos/k8s-homelab-kvm"
TARGET_PROV="$HOME/Sync/Repos/kvm-vm-provisioner"

if [[ "$(cd "$SCRIPT_DIR/.." && pwd)" != "$TARGET_REPO" ]]; then
  if [[ ! -d "$TARGET_REPO" ]]; then
    mkdir -p "$HOME/Sync/Repos"
    cp -a "$SCRIPT_DIR/.." "$TARGET_REPO" || die "could not copy the repo to $TARGET_REPO"
    success "repo copied to $TARGET_REPO"
  fi
  [[ -d "$TARGET_PROV" ]] || cp -a "$BUNDLE_DIR/repo/kvm-vm-provisioner" "$TARGET_PROV" \
    || die "could not copy the provisioner"
  [[ -f "$TARGET_REPO/scripts/99-migrate-all.sh" ]] \
    || die "$TARGET_REPO exists but has no scripts/99-migrate-all.sh — remove it or update it"
  # Continue from the stable copy so later phases and the user share one path.
  exec "$TARGET_REPO/scripts/99-migrate-all.sh" --bundle "$BUNDLE_DIR" "${ORIG_ARGS[@]}"
fi

[[ -d "$TARGET_PROV" ]] || cp -a "$BUNDLE_DIR/repo/kvm-vm-provisioner" "$TARGET_PROV" \
  || die "could not copy the provisioner"

# PyYAML is needed to read inventory/nodes.yml before the host phase runs.
if ! python3 -c 'import yaml' >/dev/null 2>&1; then
  info "installing python3-pyyaml (needed to read the inventory)"
  sudo dnf install -y python3-pyyaml || die "could not install python3-pyyaml"
fi

cp_node=$(inv_role_one control-plane | cut -d'|' -f1)
worker_node=$(inv_role_one worker | cut -d'|' -f1)
[[ -n "$cp_node" && -n "$worker_node" ]] || die "inventory must define one control-plane and one worker"
cp_ip=$(inv_role_one control-plane | cut -d'|' -f2)
worker_ip=$(inv_role_one worker | cut -d'|' -f2)

# ═══════════════════════════════════════════════════════════════
# PHASES
# ═══════════════════════════════════════════════════════════════

phase_host() {
  section "Phase: host"
  if ! python3 -c 'import yaml' >/dev/null 2>&1; then
    info "installing python3-pyyaml (needed to read the inventory)"
    sudo dnf install -y python3-pyyaml || return 1
  fi

  local args=(host --bundle "$BUNDLE_DIR" --no-next-steps)
  [[ $ASSUME_YES -eq 1 ]] && args+=(--yes)
  [[ $SKIP_PACKAGES -eq 1 ]] && args+=(--skip-packages)
  "$TARGET_REPO/scripts/91-import-migration.sh" "${args[@]}" || return 1
  warn "libvirt/kvm group membership only applies to a new login; this run continues via sudo"

  mkdir -p "$HOME/.cache/k3s-homelab"
  if compgen -G "$BUNDLE_DIR/cache/k3s-*" >/dev/null; then
    cp -n "$BUNDLE_DIR"/cache/k3s-* "$HOME/.cache/k3s-homelab/" || true
    success "k3s binary staged in ~/.cache/k3s-homelab"
  fi

  if [[ -x "$BUNDLE_DIR/tools/devpod" ]]; then
    install -m 755 "$BUNDLE_DIR/tools/devpod" "$HOME/.local/bin/devpod" \
      && success "devpod installed"
  fi
}

node_field() {
  # node_field <node> <memory_mib|vcpu|disk_gb|mac_address|ansible_host>
  python3 - "$INVENTORY" "$1" "$2" <<'PY'
import sys, yaml
inv, name, field = sys.argv[1], sys.argv[2], sys.argv[3]
data = yaml.safe_load(open(inv))
for group in data.get('all', {}).get('children', {}).values():
    hosts = group.get('hosts') or {}
    if name in hosts:
        print((hosts[name] or {}).get(field, ''))
        break
PY
}

old_mac() {
  grep -o "mac address='[^']*'" "$BUNDLE_DIR/vms/$1.xml" 2>/dev/null | head -1 | cut -d"'" -f2
}

download_image() {
  local img="$1"
  local name; name=$(basename "$img")
  local base="https://cloud-images.ubuntu.com/noble/current"
  info "downloading $base/$name (~600 MB)"
  curl -fL --retry 3 -o "$img.part" "$base/$name" || { bad "download failed"; return 1; }
  local expected
  expected=$(curl -fsSL "$base/SHA256SUMS" 2>/dev/null | awk -v n="$name" '$2==n || $2==("*" n) {print $1}' | head -1)
  if [[ -n "$expected" ]]; then
    local actual; actual=$(sha256sum "$img.part" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
      bad "checksum mismatch for $name"
      command rm -f "$img.part"
      return 1
    fi
    success "cloud image checksum verified"
  else
    warn "checksum not found in SHA256SUMS — continuing"
  fi
  mv "$img.part" "$img"
}

wait_ssh() {
  # $1 is the node name, so ~/.ssh/config's IdentityFile applies. The hostname
  # resolves through the /etc/hosts entries restored by the host phase.
  local node="$1"
  for _ in $(seq 1 48); do
    if ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        "ratlab@$node" true 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  return 1
}

create_vm() {
  local node="$1" ip="$2"
  if sudo virsh dominfo "$node" >/dev/null 2>&1; then
    info "$node already defined — skipping creation"
    return 0
  fi

  require_cmd qemu-img
  require_cmd mkisofs
  require_cmd virt-install

  local ram vcpu disk_gb mac image disk seed_dir seed_iso
  ram=$(node_field "$node" memory_mib); ram="${ram:-3072}"
  vcpu=$(node_field "$node" vcpu); vcpu="${vcpu:-2}"
  disk_gb=$(node_field "$node" disk_gb); disk_gb="${disk_gb:-30}"
  mac=$(node_field "$node" mac_address)
  [[ -n "$mac" ]] || mac=$(old_mac "$node")
  [[ -n "$mac" ]] || { bad "$node: no MAC address in inventory or saved XML"; return 1; }

  if [[ -n "$IMAGE_PATH" ]]; then
    image="$IMAGE_PATH"
    [[ -f "$image" ]] || { bad "image not found: $image"; return 1; }
  else
    image="$HOME/Documents/kvm-iso/cloudinit-vms/ubuntu-24.04-server-cloudimg-amd64.img"
    if [[ ! -f "$image" ]]; then
      mkdir -p "$(dirname "$image")"
      download_image "$image" || return 1
    fi
  fi

  disk="$HOME/Documents/kvm-iso/cloudinit-vms/$node.qcow2"
  if [[ ! -f "$disk" ]]; then
    info "creating $node disk (${disk_gb}G)"
    cp "$image" "$disk" || return 1
    qemu-img resize "$disk" "${disk_gb}G" >/dev/null || return 1
  fi

  seed_dir=$(mktemp -d)
  seed_iso="$HOME/Documents/kvm-iso/cloudinit-vms/$node-seed.iso"
  cat > "$seed_dir/meta-data" <<EOF
instance-id: $node-$(date +%s)
local-hostname: $node
EOF
  cat > "$seed_dir/user-data" <<EOF
#cloud-config
hostname: $node
manage_etc_hosts: true
users:
  - name: ratlab
    ssh_authorized_keys:
      - $(cat "$BUNDLE_DIR/secrets/k8s-homelab-kvm.pub")
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: sudo
    shell: /bin/bash
    lock_passwd: true
ssh_pwauth: false
runcmd:
  - timeout 30 apt-get update -qq 2>/dev/null && timeout 30 apt-get install -y -qq qemu-guest-agent 2>/dev/null || true
  - [ systemctl, daemon-reload ]
  - [ systemctl, enable, --now, ssh ]
  - [ systemctl, enable, --now, qemu-guest-agent ]
EOF
  mkisofs -output "$seed_iso" -volid CIDATA -joliet -rock -quiet "$seed_dir/" || {
    bad "could not build cloud-init ISO for $node"; command rm -rf "$seed_dir"; return 1; }
  command rm -rf "$seed_dir"

  info "defining $node (ram=${ram} vcpu=${vcpu} disk=${disk_gb}G mac=$mac)"
  if sudo virt-install \
      --name "$node" \
      --ram "$ram" \
      --vcpus "$vcpu" \
      --disk "path=$disk,format=qcow2" \
      --disk "path=$seed_iso,device=cdrom" \
      --network "network=k8s,mac=$mac" \
      --graphics none \
      --console pty,target_type=serial \
      --import \
      --noautoconsole \
      --osinfo ubuntu24.04; then
    success "$node defined"
  else
    bad "$node virt-install failed"
    return 1
  fi

  info "waiting for $node at $ip"
  if wait_ssh "$node"; then
    success "$node reachable at $ip"
  else
    bad "$node did not answer on $ip within 4 minutes"
    return 1
  fi
}

phase_vms() {
  section "Phase: VMs"
  create_vm "$cp_node" "$cp_ip" || return 1
  create_vm "$worker_node" "$worker_ip" || return 1
}

phase_nodes() {
  section "Phase: nodes"
  "$TARGET_REPO/scripts/10-prepare-nodes.sh" || return 1
}

k3s_bin_for() {
  local ver="$1" bin="$HOME/.cache/k3s-homelab/k3s-$1"
  if [[ -x "$bin" ]]; then
    printf '%s' "$bin"
  else
    k3s_binary_ensure "$ver"
  fi
}

node_ready() {
  # node_ready <node> — true when kubectl reports it Ready. Avoids `| grep -q`
  # under pipefail, which can turn a SIGPIPE into a false failure.
  local out
  out=$(ssh_node "$cp_node" "sudo -n k3s kubectl get node $1 --no-headers 2>/dev/null" 2>/dev/null || true)
  [[ "$out" == *" Ready "* || "$out" == "Ready"* ]]
}

k3s_version() {
  local v
  v=$(grep -m1 '^K3S_VERSION=' "$TARGET_REPO/scripts/20-install-k3s-server.sh" \
      | sed 's/.*:-\(.*\)}.*/\1/')
  printf '%s' "${v:-v1.37.1+k3s1}"
}

k3s_installed() {
  ssh_node "$1" 'command -v k3s >/dev/null 2>&1 && k3s --version 2>/dev/null | awk "{print \$3}"' 2>/dev/null || true
}

wait_api() {
  for _ in $(seq 1 45); do
    if ssh_node "$cp_node" 'sudo -n k3s kubectl get --raw /readyz >/dev/null 2>&1'; then
      return 0
    fi
    sleep 4
  done
  return 1
}

phase_cp() {
  section "Phase: control plane"
  local ver installed
  ver=$(k3s_version)
  installed=$(k3s_installed "$cp_node")

  if [[ "$installed" != "$ver" ]]; then
    info "installing k3s $ver on $cp_node"
    local bin
    bin=$(k3s_bin_for "$ver") || return 1
    k3s_binary_push "$cp_node" "$bin" || return 1
    local args=(server --node-name "$cp_node" --node-ip "$cp_ip" --write-kubeconfig-mode 644 --disable traefik)
    if ssh_root_node "$cp_node" "$ver" "${args[@]}" <<'REMOTE'
set -uo pipefail
version="$1"; shift
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION="$version" \
  INSTALL_K3S_SKIP_DOWNLOAD=true \
  sh -s - "$@"
REMOTE
    then
      success "k3s server installed"
    else
      bad "k3s server install failed"
      return 1
    fi
  else
    success "k3s $ver already installed on $cp_node"
  fi

  if ! ssh_node "$cp_node" 'sudo -n systemctl is-active --quiet k3s'; then
    ssh_sudo "$cp_node" systemctl start k3s || return 1
  fi
  wait_api || { bad "API did not become ready"; return 1; }
  success "API ready"

  # Replaces db + token/tls/cred and starts k3s; removes the stale worker Node.
  local cargs=(cluster --bundle "$BUNDLE_DIR" --no-next-steps)
  [[ $ASSUME_YES -eq 1 ]] && cargs+=(--yes)
  "$TARGET_REPO/scripts/91-import-migration.sh" "${cargs[@]}" || return 1

  ssh_node "$cp_node" 'sudo -n cat /etc/rancher/k3s/k3s.yaml' \
    | sed "s/127\.0\.0\.1/$cp_ip/" > "$HOME/.kube/config"
  chmod 600 "$HOME/.kube/config"
  success "host kubeconfig written to ~/.kube/config"

  wait_api || { bad "API did not come back after the restore"; return 1; }
  success "restored API is ready"
}

phase_worker() {
  section "Phase: worker"
  if node_ready "$worker_node"; then
    success "$worker_node already Ready"
    return 0
  fi

  local ver token bin
  ver=$(k3s_version)
  bin=$(k3s_bin_for "$ver") || return 1
  k3s_binary_push "$worker_node" "$bin" || return 1

  token=$(ssh_node "$cp_node" 'sudo -n cat /var/lib/rancher/k3s/server/node-token' 2>/dev/null | tr -d '\n')
  [[ -n "$token" ]] || { bad "could not read the node token from $cp_node"; return 1; }

  info "joining $worker_node"
  if ssh_root_node "$worker_node" "$ver" "https://$cp_ip:6443" "$token" "$worker_node" "$worker_ip" <<'REMOTE'
set -uo pipefail
version="$1"; url="$2"; token="$3"; name="$4"; ip="$5"
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION="$version" \
  INSTALL_K3S_SKIP_DOWNLOAD=true \
  K3S_URL="$url" \
  K3S_TOKEN="$token" \
  sh -s - agent --node-name "$name" --node-ip "$ip"
REMOTE
  then
    success "k3s agent installed"
  else
    bad "k3s agent install failed"
    return 1
  fi

  for _ in $(seq 1 45); do
    if node_ready "$worker_node"; then
      success "$worker_node is Ready"
      return 0
    fi
    sleep 4
  done
  bad "$worker_node did not become Ready"
  return 1
}

phase_pv() {
  section "Phase: PersistentVolume data"
  local pargs=(pv --bundle "$BUNDLE_DIR")
  [[ $ASSUME_YES -eq 1 ]] && pargs+=(--yes)
  "$TARGET_REPO/scripts/91-import-migration.sh" "${pargs[@]}" || return 1
  for _ in $(seq 1 30); do
    node_ready "$worker_node" && return 0
    sleep 4
  done
  warn "$worker_node is not Ready yet after the PV restore"
}

flux_ready() {
  local out line
  out=$(ssh_node "$cp_node" 'sudo -n k3s kubectl -n flux-system get kustomizations -o jsonpath="{range .items[*]}{.status.conditions[?(@.type==\"Ready\")].status}{\"\\n\"}{end}" 2>/dev/null' 2>/dev/null || true)
  [[ -n "$out" ]] || return 1
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "$line" == "True" ]] || return 1
  done <<< "$out"
  return 0
}

phase_verify() {
  section "Phase: verify"
  local report="$HOME/migration-restore-report.txt"
  {
    echo "migrate-all report — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo
    echo "== nodes =="
    ssh_node "$cp_node" 'sudo -n k3s kubectl get nodes -o wide' 2>&1
    echo
    echo "== network policies =="
    ssh_node "$cp_node" 'sudo -n k3s kubectl get networkpolicy -A --no-headers' 2>&1 | wc -l
    echo
    echo "== quotas / limits =="
    ssh_node "$cp_node" 'sudo -n k3s kubectl get resourcequota,limitrange -A --no-headers' 2>&1
    echo
    echo "== pods not Running/Completed =="
    ssh_node "$cp_node" 'sudo -n k3s kubectl get pods -A --no-headers' 2>&1 \
      | grep -v -E 'Running|Completed' || echo none
    echo
    echo "== routes =="
    local h
    for h in podinfo.local ratlab-demo.local grafana.local; do
      printf '%s %s\n' "$h" "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $h" "http://$cp_ip/" --max-time 8)"
    done
  } > "$report" 2>&1
  success "report written to $report"

  sed -n '1,40p' "$report"

  info "waiting for Flux to reconcile (up to 4 minutes)"
  local ok=0
  for _ in $(seq 1 40); do
    if flux_ready; then ok=1; break; fi
    sleep 6
  done
  if [[ $ok -eq 1 ]]; then
    success "all Flux Kustomizations Ready"
  else
    warn "Flux is not fully Ready yet — check: ssh $cp_node 'sudo k3s kubectl -n flux-system get kustomizations'"
  fi
}

phase_devpod() {
  section "Phase: devpod"
  if [[ -x "$BUNDLE_DIR/tools/devpod" ]]; then
    install -m 755 "$BUNDLE_DIR/tools/devpod" "$HOME/.local/bin/devpod"
    success "devpod installed"
  fi
  ( cd "$TARGET_REPO" && devpod up . --ide none ) || { warn "devpod up failed — run it manually"; return 0; }
  success "workspace up"
}

# ═══════════════════════════════════════════════════════════════
# RUN
# ═══════════════════════════════════════════════════════════════

section "Running from: $FROM_PHASE"
for ((i = start_index; i < ${#PHASES[@]}; i++)); do
  phase="${PHASES[$i]}"
  "phase_$phase" || die "phase '$phase' failed — fix the issue and resume with: $0 --bundle \"$BUNDLE_DIR\" --from $phase"
done

section "Result"
cat <<EOF
Cluster restored from bundle $(basename "$BUNDLE_DIR").
Report:  $HOME/migration-restore-report.txt
Next:
  1. Log out and back in once (libvirt/kvm groups) before using plain virsh/vm.
  2. Push the working tree (main is still at 5aff1e1 on GitHub).
  3. Link the backup timer (systemd/user/k8s-homelab-backup.timer).
  4. Devpod: $( [[ $WITH_DEVPOD -eq 1 ]] && echo "already built" || echo "devpod up . --ide none" )
EOF
complete_msg "$APP_NAME completed"
