#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/00-rebuild-homelab.sh      #
# ==================================== #
#
# 00-rebuild-homelab.sh — rebuild the 2-node k3s homelab from scratch on a
# fresh Fedora host that already has KVM/libvirt, Podman, and the kvm/vm
# helpers from ~/0 installed.
#
# It creates the k8s libvirt network, provisions the two Ubuntu VMs with pinned
# MACs, prepares the nodes, builds the Devpod workspace, installs k3s, restores
# the SOPS/Flux secrets from .local/, bootstraps Flux from GitHub, and verifies
# the cluster.
#
# Self-contained state lives under .local/ in this repo. Copy the whole repo
# tree (including .local/ssh and .local/sops) from the old machine first —
# these files are gitignored and are needed to decrypt Git secrets and pull
# from GitHub.
#
# Usage:  ./scripts/00-rebuild-homelab.sh
#         ./scripts/00-rebuild-homelab.sh --yes        # no confirmation prompt
#         ./scripts/00-rebuild-homelab.sh --dry-run    # print phases only
#
# Exit:   0 = completed, 1 = a phase failed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

LOCAL_DIR="$REPO_DIR/.local"
VM_DIR="$HOME/Documents/kvm-iso/cloudinit-vms"
DEVPROVIDER_VERSION="v0.6.15"
FLUX_VERSION="v2.9.6"

ASSUME_YES=0
DRY_RUN=0

VM_NAMES=(k8s-cp-01 k8s-worker-01)
VM_RAMS=(3072 1536)
VM_MACS=(52:54:00:17:ef:cf 52:54:00:96:63:19)
VM_IPS=(192.168.123.11 192.168.123.12)
HOSTS_LINE="192.168.123.11 grafana.local flux.local podinfo.local ratlab-demo.local"

phase() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
step() { printf '  \033[1;32m→\033[0m %s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '\n\033[1;31m❌ %s\033[0m\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

for arg in "$@"; do
    case "$arg" in
    --yes|-y) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage ;;
    *) fail "unknown option: $arg (try --help)" ;;
    esac
done

dry() {
    if ((DRY_RUN)); then
        printf '  [dry-run] %s\n' "$*"
        return 0
    fi
    return 1
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

phase_preflight() {
    phase "Preflight"
    need_cmd ssh
    need_cmd ssh-keygen
    need_cmd git
    need_cmd curl
    need_cmd virsh
    need_cmd virt-install
    need_cmd qemu-img
    need_cmd mkisofs
    need_cmd guestfish
    need_cmd virt-cat
    need_cmd python3
    need_cmd podman

    [[ -x "$HOME/.dotutils/vm-creator.sh" ]] || fail "vm-creator.sh missing in ~/.dotutils (set up ~/0 first)"
    [[ -x "$HOME/.dotutils/kvm-toggle.sh" ]] || fail "kvm-toggle.sh missing in ~/.dotutils (set up ~/0 first)"
    [[ -f "$HOME/.dotutils/_vm_cloudinit.py" ]] || fail "_vm_cloudinit.py missing in ~/.dotutils"
    [[ -f "$REPO_DIR/libvirt/k8s-net.xml" ]] || fail "missing libvirt/k8s-net.xml"

    for f in "$LOCAL_DIR/sops/age/keys.txt" \
             "$LOCAL_DIR/ssh/flux-system" \
             "$LOCAL_DIR/ssh/flux-system.pub" \
             "$LOCAL_DIR/ssh/flux-git-write" \
             "$LOCAL_DIR/ssh/flux-git-write.pub"; do
        [[ -f "$f" ]] || fail "missing self-contained key file: $f
Copy the homelab repo tree including .local/ from the old machine, or rotate keys and push them before rebuilding."
    done

    if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then
        ok "internet reachable"
    else
        fail "internet is required (cloud image, packages, container images, GitHub)"
    fi

    if git -C "$REPO_DIR" diff --quiet && git -C "$REPO_DIR" diff --cached --quiet; then
        ok "working tree clean"
    else
        warn "git working tree has uncommitted changes — Flux pulls from GitHub, commit & push first"
    fi
    branch=$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    [[ "$branch" == "main" ]] || warn "expected branch main (currently '${branch:-unknown}')"
    ok "preflight complete"
}

ensure_node_ssh_key() {
    local key="$LOCAL_DIR/ssh/k8s-homelab-kvm"
    mkdir -p "$LOCAL_DIR/ssh"
    if [[ ! -f "$key" ]]; then
        ssh-keygen -t ed25519 -a 100 -N "" \
            -C "k8s-homelab-kvm — cluster access (LAB ONLY)" -f "$key" >/dev/null
        ok "generated node SSH key at $key"
    fi
    if [[ ! -f "$key.pub" ]]; then
        ssh-keygen -y -f "$key" > "$key.pub"
    fi
    chmod 600 "$key"
    chmod 644 "$key.pub"
}

write_repo_ssh_config() {
    cat > "$LOCAL_DIR/ssh/config" <<EOF
Host k8s-cp-01
    HostName 192.168.123.11
    User ratlab
    IdentityFile $LOCAL_DIR/ssh/k8s-homelab-kvm
    IdentitiesOnly yes

Host k8s-worker-01
    HostName 192.168.123.12
    User ratlab
    IdentityFile $LOCAL_DIR/ssh/k8s-homelab-kvm
    IdentitiesOnly yes
EOF
    chmod 600 "$LOCAL_DIR/ssh/config"
}

ensure_ssh_include() {
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    touch "$HOME/.ssh/config"
    chmod 600 "$HOME/.ssh/config"
    if ! grep -qF "Include $LOCAL_DIR/ssh/config" "$HOME/.ssh/config" 2>/dev/null; then
        local tmp
        tmp=$(mktemp)
        { printf 'Include %s\n' "$LOCAL_DIR/ssh/config"; cat "$HOME/.ssh/config"; } > "$tmp"
        mv "$tmp" "$HOME/.ssh/config"
        chmod 600 "$HOME/.ssh/config"
    fi
}

ensure_vm_dir() {
    mkdir -p "$LOCAL_DIR/vms" "$(dirname "$VM_DIR")"
    if [[ -L "$VM_DIR" ]]; then
        local target
        target=$(readlink -f "$VM_DIR" 2>/dev/null || true)
        if [[ "$target" != "$LOCAL_DIR/vms" ]]; then
            rm -f "$VM_DIR"
            ln -s "$LOCAL_DIR/vms" "$VM_DIR"
        fi
    elif [[ -d "$VM_DIR" ]]; then
        # Move any existing images into the repo-local store, then link.
        shopt -s dotglob nullglob
        local f
        for f in "$VM_DIR"/*; do
            mv "$f" "$LOCAL_DIR/vms/"
        done
        shopt -u dotglob nullglob
        rmdir "$VM_DIR"
        ln -s "$LOCAL_DIR/vms" "$VM_DIR"
    else
        ln -s "$LOCAL_DIR/vms" "$VM_DIR"
    fi
}

ensure_pool() {
    local tmp
    tmp=$(mktemp)
    if virsh pool-info cloudinit-vms >/dev/null 2>&1; then
        local cur
        cur=$(virsh pool-dumpxml cloudinit-vms | sed -n 's:.*<path>\(.*\)</path>.*:\1:p')
        if [[ "$cur" != "$LOCAL_DIR/vms" ]]; then
            virsh pool-dumpxml cloudinit-vms | sed "s|<path>.*</path>|<path>$LOCAL_DIR/vms</path>|" > "$tmp"
            virsh pool-destroy cloudinit-vms >/dev/null 2>&1 || true
            virsh pool-define "$tmp" >/dev/null
            virsh pool-start cloudinit-vms >/dev/null
        fi
    else
        cat > "$tmp" <<EOF
<pool type='dir'>
  <name>cloudinit-vms</name>
  <target>
    <path>$LOCAL_DIR/vms</path>
  </target>
</pool>
EOF
        virsh pool-define "$tmp" >/dev/null
        virsh pool-start cloudinit-vms >/dev/null
    fi
    virsh pool-autostart cloudinit-vms >/dev/null 2>&1 || true
    rm -f "$tmp"
}

phase_host() {
    phase "Host preparation"
    if dry "create .local dirs, link $VM_DIR -> $LOCAL_DIR/vms, generate SSH config, start libvirt, define k8s network, add /etc/hosts"; then return; fi

    mkdir -p "$LOCAL_DIR"/{ssh,kube,sops/age,cache/k3s-homelab,vms,backups/k8s-homelab,logs}
    chmod 700 "$LOCAL_DIR/kube" "$LOCAL_DIR/ssh" "$LOCAL_DIR/sops" "$LOCAL_DIR/sops/age"
    ensure_node_ssh_key
    write_repo_ssh_config
    ensure_ssh_include
    ensure_vm_dir
    if [[ ! -f "$LOCAL_DIR/ssh/flux_known_hosts" ]]; then
        ssh-keyscan -t ed25519 github.com > "$LOCAL_DIR/ssh/flux_known_hosts" 2>/dev/null || true
    fi
    ok "local state directories and SSH config ready"

    if ! virsh list >/dev/null 2>&1; then
        step "starting libvirt with kvm on"
        "$HOME/.dotutils/kvm-toggle.sh" on
    else
        ok "libvirt already reachable"
    fi

    if ! virsh net-info k8s >/dev/null 2>&1; then
        virsh net-define "$REPO_DIR/libvirt/k8s-net.xml" >/dev/null
        virsh net-start k8s >/dev/null
        virsh net-autostart k8s >/dev/null
        ok "defined and started libvirt network k8s"
    else
        if ! virsh net-info k8s | awk '/^Active:/{print $2}' | grep -qi yes; then
            virsh net-start k8s >/dev/null
        fi
        virsh net-autostart k8s >/dev/null 2>&1 || true
        ok "libvirt network k8s active"
    fi
    ensure_pool
    ok "libvirt pool cloudinit-vms -> $LOCAL_DIR/vms"

    if ! grep -q '^192\.168\.123\.11[[:space:]]' /etc/hosts; then
        step "adding lab hosts entries to /etc/hosts (sudo)"
        printf '%s\n' "$HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null
    fi
    ok "hosts entries present"
}

vm_stop() {
    local name="$1" timeout="${2:-90}" force="${3:-0}"
    if [[ "$(virsh domstate "$name" 2>/dev/null || true)" != "running" ]]; then
        return 0
    fi
    virsh shutdown "$name" >/dev/null 2>&1 || true
    local i
    for i in $(seq 1 "$timeout"); do
        [[ "$(virsh domstate "$name" 2>/dev/null || true)" == "shut off" ]] && return 0
        sleep 1
    done
    if (( force )); then
        warn "$name ignored graceful shutdown after ${timeout}s — forcing power off (fresh/unconfigured VM)"
        virsh destroy "$name" >/dev/null 2>&1 || true
        for i in $(seq 1 30); do
            [[ "$(virsh domstate "$name" 2>/dev/null || true)" == "shut off" ]] && return 0
            sleep 1
        done
    fi
    return 1
}

vm_stop_for_reboot() {
    local name="$1" i
    if vm_stop "$name" 30 0; then
        return 0
    fi
    step "$name ignored ACPI shutdown — trying SSH poweroff"
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$name" 'sudo -n poweroff' >/dev/null 2>&1 || true
    for i in $(seq 1 60); do
        [[ "$(virsh domstate "$name" 2>/dev/null || true)" == "shut off" ]] && return 0
        sleep 1
    done
    return 1
}

patch_guest_netplan_mac() {
    local name="$1" old_mac="$2" new_mac="$3"
    local disk="$LOCAL_DIR/vms/$name.qcow2"
    [[ -f "$disk" ]] || fail "VM disk not found: $disk"
    if [[ -z "$old_mac" || "$old_mac" == "$new_mac" ]]; then
        return 0
    fi
    local raw tmp
    raw=$(mktemp); tmp=$(mktemp)
    if LIBGUESTFS_BACKEND=direct virt-cat -a "$disk" /etc/netplan/50-cloud-init.yaml >"$raw" 2>/dev/null; then
        if grep -q "$old_mac" "$raw"; then
            sed "s/$old_mac/$new_mac/g" "$raw" > "$tmp"
            LIBGUESTFS_BACKEND=direct guestfish --rw -a "$disk" -i upload "$tmp" /etc/netplan/50-cloud-init.yaml
            ok "updated guest netplan MAC $old_mac -> $new_mac"
        else
            warn "guest netplan did not reference old MAC $old_mac — leaving as-is"
        fi
    else
        warn "could not read guest netplan — skipping MAC patch (check VM networking if it fails)"
    fi
    rm -f "$raw" "$tmp"
}

wait_vm_ip() {
    local name="$1" want="$2" ip=""
    local i
    for i in $(seq 1 120); do
        ip=$(virsh domifaddr "$name" --source lease 2>/dev/null | awk '/ipv4/ {print $4}' | head -1 | cut -d/ -f1)
        if [[ "$ip" == "$want" ]]; then
            ok "$name has reserved IP $want"
            return 0
        fi
        sleep 2
    done
    virsh net-dhcp-leases k8s >&2 || true
    fail "$name did not get reserved IP $want (last seen: '${ip:-none}')"
}

BOOT_IP=""

wait_first_boot() {
    local name="$1" i ip="" key="$LOCAL_DIR/ssh/k8s-homelab-kvm"
    for i in $(seq 1 60); do
        ip=$(virsh domifaddr "$name" --source lease 2>/dev/null | awk '/ipv4/ {print $4}' | head -1 | cut -d/ -f1)
        [[ -n "$ip" ]] && break
        sleep 1
    done
    if [[ -z "$ip" ]]; then
        # Fallback: let vm-creator's ARP path catch it
        for i in $(seq 1 30); do
            ip=$(virsh domifaddr "$name" --source arp 2>/dev/null | awk '/ipv4/ {print $4}' | head -1 | cut -d/ -f1)
            [[ -n "$ip" ]] && break
            sleep 1
        done
    fi
    [[ -n "$ip" ]] || { warn "$name never got a DHCP lease on first boot"; return 1; }
    ok "$name booted with temporary IP $ip — waiting for cloud-init and SSH"
    ssh-keygen -R "$ip" >/dev/null 2>&1 || true
    for i in $(seq 1 120); do
        if ssh -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes \
               -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "ratlab@$ip" \
               'timeout 240 cloud-init status --wait >/dev/null 2>&1 || true; cloud-init status 2>/dev/null | grep -qE "status: (done|degraded)" && systemctl is-active --quiet ssh' >/dev/null 2>&1; then
            ok "$name cloud-init finished and sshd is active"
            BOOT_IP="$ip"
            return 0
        fi
        sleep 2
    done
    warn "$name cloud-init/sshd did not become ready on first boot"
    return 1
}

stop_fresh_vm() {
    local name="$1" ip="$2" i key="$LOCAL_DIR/ssh/k8s-homelab-kvm"
    if [[ -n "$ip" ]]; then
        ssh -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes \
            -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "ratlab@$ip" \
            'sudo -n poweroff' >/dev/null 2>&1 || true
    fi
    for i in $(seq 1 60); do
        [[ "$(virsh domstate "$name" 2>/dev/null || true)" == "shut off" ]] && return 0
        sleep 1
    done
    warn "$name did not power off after completed first boot — forcing off"
    virsh destroy "$name" >/dev/null 2>&1 || true
    for i in $(seq 1 30); do
        [[ "$(virsh domstate "$name" 2>/dev/null || true)" == "shut off" ]] && return 0
        sleep 1
    done
    return 1
}

recreate_vm_clean() {
    local name="$1"
    virsh destroy "$name" >/dev/null 2>&1 || true
    virsh undefine "$name" >/dev/null 2>&1 || true
    rm -f "$LOCAL_DIR/vms/${name}.qcow2" "$LOCAL_DIR/vms/${name}-seed.iso"
}

pin_vm_mac() {
    local name="$1" mac="$2"
    local xml old_mac
    xml=$(mktemp)
    virsh dumpxml "$name" > "$xml"
    old_mac=$(grep -oP "mac address='\K[^']+" "$xml" | head -1 || true)
    if [[ "$old_mac" == "$mac" ]]; then
        rm -f "$xml"
        return 0
    fi
    sed -i -E "0,/<mac address='[^']+'\/>/s//<mac address='$mac'\/>/" "$xml"
    virsh define "$xml" >/dev/null
    patch_guest_netplan_mac "$name" "$old_mac" "$mac"
    rm -f "$xml"
    ok "pinned $name MAC to $mac"
}

create_vm() {
    local name="$1" ram="$2" mac="$3" want_ip="$4"
    local log="$LOCAL_DIR/logs/vm-${name}.log"
    if virsh dominfo "$name" >/dev/null 2>&1; then
        ok "VM $name already exists"
        return 0
    fi
    step "creating VM $name (${ram} MiB, 2 vCPU, 30 GB, network k8s)"
    # Stale disks copied from another host cannot be used without a domain;
    # start from a clean copy of the cloud image.
    rm -f "$LOCAL_DIR/vms/${name}.qcow2" "$LOCAL_DIR/vms/${name}-seed.iso"
    local answers=("$name" "24.04" "ratlab" "$name" "2" "$ram" "30" "k8s")
    local key_count
    if [[ -f "$HOME/.ssh/id_ed25519.pub" ]]; then
        key_count=$(find "$HOME/.ssh" -maxdepth 1 -name '*.pub' -type f 2>/dev/null | wc -l)
    else
        answers+=("y")   # vm-creator asks to create the default key
        key_count=$(( $(find "$HOME/.ssh" -maxdepth 1 -name '*.pub' -type f 2>/dev/null | wc -l) + 1 ))
    fi
    local custom_idx=$((key_count + 1))
    answers+=("$custom_idx" "$LOCAL_DIR/ssh/k8s-homelab-kvm.pub" "y")
    if ! printf '%s\n' "${answers[@]}" | timeout 900 "$HOME/.dotutils/vm-creator.sh" run ubuntu >"$log" 2>&1; then
        tail -40 "$log" >&2 || true
        fail "vm-creator failed for $name (log: $log)"
    fi
    if ! virsh dominfo "$name" >/dev/null 2>&1; then
        tail -40 "$log" >&2 || true
        fail "VM $name was not created (log: $log)"
    fi
    ok "created VM $name"
}

wait_ssh() {
    local name="$1" ip="$2"
    ssh-keygen -R "$ip" >/dev/null 2>&1 || true
    ssh-keygen -R "$name" >/dev/null 2>&1 || true
    local i
    for i in $(seq 1 90); do
        if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$name" true >/dev/null 2>&1; then
            ok "SSH reachable: $name ($ip)"
            return 0
        fi
        sleep 2
    done
    return 1
}

phase_vms() {
    phase "VMs (network k8s, pinned MACs)"
    if dry "create $VM_NAMES via vm run ubuntu, wait for first-boot cloud-init, pin MACs/netplan, wait for IPs .11/.12"; then return; fi

    local i name ram mac ip current_mac existed booted
    for i in "${!VM_NAMES[@]}"; do
        name="${VM_NAMES[$i]}"; ram="${VM_RAMS[$i]}"
        mac="${VM_MACS[$i]}"; ip="${VM_IPS[$i]}"
        existed=0
        virsh dominfo "$name" >/dev/null 2>&1 && existed=1

        if (( existed == 0 )); then
            booted=0
            local attempt
            for attempt in 1 2; do
                create_vm "$name" "$ram" "$mac" "$ip"
                if wait_first_boot "$name"; then
                    booted=1
                    break
                fi
                warn "first boot for $name failed — cleaning up and recreating (attempt $attempt/2)"
                recreate_vm_clean "$name"
            done
            (( booted == 1 )) || fail "could not complete first boot for $name"
            stop_fresh_vm "$name" "$BOOT_IP" || fail "could not stop freshly booted $name"
            pin_vm_mac "$name" "$mac"
            virsh start "$name" >/dev/null
            ok "started $name with pinned MAC"
        else
            ok "VM $name already exists"
            current_mac=$(virsh dumpxml "$name" 2>/dev/null | grep -oP "mac address='\K[^']+" | head -1 || true)
            if [[ "$current_mac" != "$mac" ]]; then
                if [[ "$(virsh domstate "$name" 2>/dev/null || true)" == "running" ]]; then
                    vm_stop "$name" 10 1 || fail "could not stop $name for MAC pinning"
                fi
                pin_vm_mac "$name" "$mac"
            else
                ok "$name MAC already pinned ($mac)"
            fi
            if [[ "$(virsh domstate "$name" 2>/dev/null || true)" != "running" ]]; then
                virsh start "$name" >/dev/null
                ok "started $name"
            else
                ok "$name already running"
            fi
        fi
    done

    for i in "${!VM_NAMES[@]}"; do
        wait_vm_ip "${VM_NAMES[$i]}" "${VM_IPS[$i]}"
    done
    for i in "${!VM_NAMES[@]}"; do
        if ! wait_ssh "${VM_NAMES[$i]}" "${VM_IPS[$i]}"; then
            fail "SSH to ${VM_NAMES[$i]} did not become ready — if this is a failed leftover VM, run: vm destroy ${VM_NAMES[$i]} and rerun this script"
        fi
    done
}

reboot_nodes() {
    step "rebooting both nodes to activate the prepared kernel"
    local name
    for name in k8s-worker-01 k8s-cp-01; do
        vm_stop_for_reboot "$name" || fail "could not stop $name for reboot"
    done
    virsh start k8s-cp-01 >/dev/null
    sleep 5
    virsh start k8s-worker-01 >/dev/null
    local i
    for i in "${!VM_NAMES[@]}"; do
        wait_vm_ip "${VM_NAMES[$i]}" "${VM_IPS[$i]}"
    done
    for i in "${!VM_NAMES[@]}"; do
        wait_ssh "${VM_NAMES[$i]}" "${VM_IPS[$i]}"
    done
}

phase_nodes() {
    phase "Prepare nodes (modules, sysctl, sqlite3)"
    if dry "run scripts/10-prepare-nodes.sh and reboot nodes if kernel upgraded"; then return; fi
    local log="$LOCAL_DIR/logs/10-prepare-nodes.log"
    set +e
    "$REPO_DIR/scripts/10-prepare-nodes.sh" 2>&1 | tee "$log"
    local rc=${PIPESTATUS[0]}
    set -e
    (( rc == 0 )) || fail "10-prepare-nodes.sh failed (see $log)"
    if grep -q "REBOOT REQUIRED" "$log"; then
        reboot_nodes
    fi
    ok "nodes prepared"
}

phase_devpod() {
    phase "Devpod workspace"
    if dry "install devpod if needed, configure podman provider, build workspace"; then return; fi

    export PATH="$HOME/.local/bin:$PATH"
    if ! command -v devpod >/dev/null 2>&1; then
        step "installing devpod $DEVPROVIDER_VERSION"
        mkdir -p "$HOME/.local/bin"
        curl -fsSL --retry 5 --retry-delay 3 -o "$HOME/.local/bin/devpod" \
            "https://github.com/loft-sh/devpod/releases/download/${DEVPROVIDER_VERSION}/devpod-linux-amd64"
        chmod +x "$HOME/.local/bin/devpod"
    fi
    ok "devpod $(devpod version 2>/dev/null | tr -d '\n')"

    if ! devpod provider list 2>/dev/null | grep -q docker; then
        devpod provider add docker --use
    fi
    devpod provider set-options docker -o DOCKER_PATH=/usr/bin/podman >/dev/null 2>&1 || true
    mkdir -p "$HOME/.config/nvim" "$LOCAL_DIR/kube" "$LOCAL_DIR/sops" "$LOCAL_DIR/cache/k3s-homelab"
    cd "$REPO_DIR"
    devpod up . --ide none
    ok "devpod workspace built"
    devpod ssh k8s-homelab-kvm --command 'kubectl version --client' >/dev/null 2>&1 \
        || fail "devpod workspace kubectl check failed"
    ok "workspace kubectl reachable"
}

phase_k3s() {
    phase "k3s cluster"
    if dry "install k3s server, join worker, write repo-local kubeconfig"; then return; fi
    step "installing k3s server on k8s-cp-01"
    devpod ssh k8s-homelab-kvm --command 'cd /workspaces/k8s-homelab-kvm && ./scripts/20-install-k3s-server.sh' \
        || fail "20-install-k3s-server.sh failed"
    step "joining k8s-worker-01"
    devpod ssh k8s-homelab-kvm --command 'cd /workspaces/k8s-homelab-kvm && ./scripts/30-join-worker.sh' \
        || fail "30-join-worker.sh failed"
    ok "k3s cluster up"
}

phase_flux() {
    phase "Flux bootstrap"
    if dry "create sops-age/flux-system secrets, install Flux, sync clusters/k8s-homelab, wait Ready"; then return; fi

    step "installing Flux controllers $FLUX_VERSION"
    devpod ssh k8s-homelab-kvm --command "set -e
cd /workspaces/k8s-homelab-kvm
if ! kubectl -n flux-system get deployment source-controller >/dev/null 2>&1; then
  flux install --version=${FLUX_VERSION}
fi
kubectl -n flux-system get secret sops-age >/dev/null 2>&1 || \
  kubectl -n flux-system create secret generic sops-age --from-file=age.agekey=/home/dev/.config/sops/age/keys.txt
kubectl -n flux-system get secret flux-system >/dev/null 2>&1 || \
  kubectl -n flux-system create secret generic flux-system \
    --from-file=identity=.local/ssh/flux-system \
    --from-file=identity.pub=.local/ssh/flux-system.pub \
    --from-file=known_hosts=.local/ssh/flux_known_hosts
kubectl -n flux-system get gitrepository flux-system >/dev/null 2>&1 || \
  flux create source git flux-system --namespace=flux-system \
    --url=ssh://git@github.com/wasim-hassan/k8s-homelab-kvm \
    --branch=main --secret-ref=flux-system --interval=1m
kubectl -n flux-system get kustomization flux-system >/dev/null 2>&1 || \
  flux create kustomization flux-system --namespace=flux-system \
    --source=GitRepository/flux-system --path=./clusters/k8s-homelab \
    --prune=true --interval=1m
" || fail "Flux bootstrap failed (check deploy keys/secrets)"
    ok "Flux source and root Kustomization created"

    step "waiting for Flux Kustomizations to become Ready (up to 10m)"
    devpod ssh k8s-homelab-kvm --command 'set -e
cd /workspaces/k8s-homelab-kvm
for i in $(seq 1 60); do
  if kubectl -n flux-system get kustomization/flux-system kustomization/infrastructure kustomization/flux-instance kustomization/apps kustomization/image-automation >/dev/null 2>&1; then
    break
  fi
  sleep 5
done
for k in flux-system infrastructure flux-instance apps image-automation; do
  echo "waiting for kustomization/$k"
  kubectl wait -n flux-system --for=condition=Ready "kustomization/$k" --timeout=600s
done
' || fail "Flux Kustomizations did not become Ready"
    ok "all Flux Kustomizations Ready"

    step "waiting for application endpoints"
    local i pair h want code all_ok
    for i in $(seq 1 120); do
        all_ok=1
        for pair in "podinfo.local:200" "ratlab-demo.local:200" "flux.local:200" "grafana.local:302"; do
            h="${pair%:*}"; want="${pair#*:}"
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 -H "Host: $h" http://192.168.123.11/ || true)
            if [[ "$code" != "$want" ]]; then all_ok=0; break; fi
        done
        (( all_ok == 1 )) && break
        sleep 5
    done
    (( all_ok == 1 )) || fail "application endpoints did not become ready"
    ok "endpoints ready: podinfo.local, ratlab-demo.local, flux.local, grafana.local"
}

phase_verify() {
    phase "Verify cluster"
    if dry "run scripts/40-verify.sh and print endpoints"; then return; fi
    devpod ssh k8s-homelab-kvm --command 'cd /workspaces/k8s-homelab-kvm && ./scripts/40-verify.sh' \
        || fail "40-verify.sh reported failures"
    local pair h want code
    for pair in "podinfo.local:200" "ratlab-demo.local:200" "flux.local:200" "grafana.local:302"; do
        h="${pair%:*}"; want="${pair#*:}"
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $h" http://192.168.123.11/ || true)
        printf '  %-20s HTTP %s (expected %s)\n' "$h" "$code" "$want"
    done
    ok "homelab rebuild complete"
}

main() {
    phase_preflight
    if ((DRY_RUN)); then
        phase_host
        phase_vms
        phase_nodes
        phase_devpod
        phase_k3s
        phase_flux
        phase_verify
        echo
        printf 'Dry run complete — no changes made.\n'
        exit 0
    fi
    if ((! ASSUME_YES)); then
        echo
        printf 'This will provision/rebuild k8s-cp-01 and k8s-worker-01 and the cluster.\n'
        read -r -p 'Proceed? [y/N] ' ans
        [[ "$ans" =~ ^[yY]$ ]] || { echo "Cancelled."; exit 0; }
    fi
    phase_host
    phase_vms
    phase_nodes
    phase_devpod
    phase_k3s
    phase_flux
    phase_verify
}

main "$@"
