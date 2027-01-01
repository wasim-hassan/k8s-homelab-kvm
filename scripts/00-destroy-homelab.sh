#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/00-destroy-homelab.sh      #
# ==================================== #
#
# 00-destroy-homelab.sh — tear down the running k8s homelab on this host:
# the Devpod workspace, both VMs and their disks, the k8s libvirt network,
# the cloudinit-vms pool (only when it points at this repo), the repo-local
# kubeconfig, and the lab /etc/hosts entries.
#
# Preserved on purpose: .local/sops (age key), .local/ssh (keys), .local/vms
# base cloud images, .local/cache (k3s binary), .local/backups, .local/archive.
# That keeps the tree immediately reusable by 00-rebuild-homelab.sh.
#
# Usage:  ./scripts/00-destroy-homelab.sh
#         ./scripts/00-destroy-homelab.sh --yes            # no prompt
#         ./scripts/00-destroy-homelab.sh --dry-run        # print actions only
#         ./scripts/00-destroy-homelab.sh --keep-network   # leave libvirt net k8s
#         ./scripts/00-destroy-homelab.sh --keep-hosts     # leave /etc/hosts
#
# Exit:   0 = destroyed (or nothing to do), 1 = an action failed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

LOCAL_DIR="$REPO_DIR/.local"
VM_NAMES=(k8s-cp-01 k8s-worker-01)
WORKSPACE="k8s-homelab-kvm"
HOSTS_PATTERN='192\.168\.123\.11[[:space:]].*(grafana\.local|flux\.local|podinfo\.local|ratlab-demo\.local)'

ASSUME_YES=0
DRY_RUN=0
KEEP_NETWORK=0
KEEP_HOSTS=0

phase() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
step() { printf '  \033[1;32m→\033[0m %s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '\n\033[1;31m❌ %s\033[0m\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

for arg in "$@"; do
    case "$arg" in
    --yes|-y) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --keep-network) KEEP_NETWORK=1 ;;
    --keep-hosts) KEEP_HOSTS=1 ;;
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

print_plan() {
    phase "Destroy plan"
    printf '  Workspace: %s (devpod delete)\n' "$WORKSPACE"
    for name in "${VM_NAMES[@]}"; do
        printf '  VM:        %s (destroy + undefine, remove .local/vms/%s.qcow2 + seed ISO)\n' "$name" "$name"
    done
    if ((KEEP_NETWORK)); then
        printf '  Network:   k8s (kept)\n'
    else
        printf '  Network:   k8s (net-destroy + net-undefine)\n'
    fi
    printf '  Pool:      cloudinit-vms (remove only if path is %s)\n' "$LOCAL_DIR/vms"
    printf '  Kubeconfig: %s/config (removed; cache cleared)\n' "$LOCAL_DIR/kube"
    if ((KEEP_HOSTS)); then
        printf '  Hosts:     /etc/hosts lab entries (kept)\n'
    else
        printf '  Hosts:     /etc/hosts lab entries (removed, backup kept)\n'
    fi
    printf '  Preserved: .local/sops, .local/ssh, .local/vms cloud images, .local/cache, .local/backups, .local/archive\n'
}

phase_destroy_devpod() {
    phase "Devpod workspace"
    if dry "delete devpod workspace $WORKSPACE"; then return; fi
    if command -v devpod >/dev/null 2>&1 && devpod list 2>/dev/null | grep -q "$WORKSPACE"; then
        step "deleting devpod workspace $WORKSPACE"
        devpod delete "$WORKSPACE" >/dev/null 2>&1 || warn "devpod delete returned an error (continuing)"
        ok "devpod workspace removed"
    else
        ok "no devpod workspace $WORKSPACE (nothing to do)"
    fi
}

phase_destroy_vms() {
    phase "Virtual machines"
    local name
    for name in "${VM_NAMES[@]}"; do
        if dry "destroy/undefine $name and remove its disk + seed ISO"; then continue; fi
        if virsh dominfo "$name" >/dev/null 2>&1; then
            step "destroying VM $name"
            virsh destroy "$name" >/dev/null 2>&1 || true
            if ! virsh undefine "$name" >/dev/null 2>&1; then
                virsh undefine "$name" --nvram >/dev/null 2>&1 || true
            fi
            if virsh dominfo "$name" >/dev/null 2>&1; then
                warn "could not undefine $name (remove it manually with: virsh undefine $name)"
                exit 1
            fi
            ok "VM $name undefined"
        else
            ok "VM $name not present"
        fi
        rm -f "$LOCAL_DIR/vms/${name}.qcow2" "$LOCAL_DIR/vms/${name}-seed.iso"
        ok "removed disks/seed for $name"
    done
    # Clean up any stale lock files for these domains
    rm -f /run/libvirt/qemu/"${VM_NAMES[0]}".lock /run/libvirt/qemu/"${VM_NAMES[1]}".lock 2>/dev/null || true
}

phase_destroy_network() {
    phase "Libvirt network and pool"
    if ((KEEP_NETWORK)); then
        ok "keeping libvirt network k8s (--keep-network)"
    elif dry "destroy and undefine libvirt network k8s"; then
        :
    elif virsh net-info k8s >/dev/null 2>&1; then
        local other_use=0 dom
        for dom in $(virsh list --all --name 2>/dev/null | grep -v '^$' || true); do
            case "$dom" in k8s-cp-01|k8s-worker-01) continue ;; esac
            if virsh domiflist "$dom" 2>/dev/null | awk 'NR>2 {print $3}' | grep -qx 'k8s'; then
                other_use=1
                warn "$dom still attached to network k8s — leaving the network in place"
            fi
        done
        if (( other_use == 0 )); then
            virsh net-destroy k8s >/dev/null 2>&1 || true
            if virsh net-undefine k8s >/dev/null 2>&1; then
                ok "libvirt network k8s removed"
            else
                warn "could not undefine libvirt network k8s"
            fi
        fi
    else
        ok "libvirt network k8s not present"
    fi

    if dry "remove libvirt pool cloudinit-vms if it points to $LOCAL_DIR/vms"; then
        return
    fi
    if virsh pool-info cloudinit-vms >/dev/null 2>&1; then
        local pool_path
        pool_path=$(virsh pool-dumpxml cloudinit-vms 2>/dev/null | sed -n 's:.*<path>\(.*\)</path>.*:\1:p')
        if [[ "$pool_path" == "$LOCAL_DIR/vms" ]]; then
            virsh pool-destroy cloudinit-vms >/dev/null 2>&1 || true
            virsh pool-undefine cloudinit-vms >/dev/null 2>&1 \
                && ok "libvirt pool cloudinit-vms removed" \
                || warn "could not undefine libvirt pool cloudinit-vms"
        else
            warn "pool cloudinit-vms points at '$pool_path' (not $LOCAL_DIR/vms) — leaving it"
        fi
    else
        ok "libvirt pool cloudinit-vms not present"
    fi
}

phase_destroy_kubeconfig() {
    phase "Repo-local kubeconfig"
    if dry "remove $LOCAL_DIR/kube/config and cache"; then return; fi
    rm -f "$LOCAL_DIR/kube/config" "$LOCAL_DIR/kube"/config.bak.*
    rm -rf "$LOCAL_DIR/kube/cache"
    mkdir -p "$LOCAL_DIR/kube"
    chmod 700 "$LOCAL_DIR/kube"
    ok "kubeconfig and cache cleared"
}

phase_destroy_hosts() {
    phase "Host /etc/hosts entries"
    if ((KEEP_HOSTS)); then
        ok "keeping /etc/hosts lab entries (--keep-hosts)"
        return
    fi
    if dry "remove lab entries from /etc/hosts (keep backup)"; then return; fi
    if grep -qE "$HOSTS_PATTERN" /etc/hosts 2>/dev/null; then
        step "removing lab hosts entries (sudo)"
        sudo sed -i.bak -E "/$HOSTS_PATTERN/d" /etc/hosts
        ok "/etc/hosts lab entries removed (backup: /etc/hosts.bak)"
    else
        ok "no lab hosts entries present"
    fi
}

main() {
    print_plan
    if ((DRY_RUN)); then
        phase_destroy_devpod
        phase_destroy_vms
        phase_destroy_network
        phase_destroy_kubeconfig
        phase_destroy_hosts
        echo
        printf 'Dry run complete — no changes made.\n'
        exit 0
    fi
    if ((! ASSUME_YES)); then
        echo
        read -r -p 'Destroy the k8s homelab (VM disks + cluster state will be lost)? [y/N] ' ans
        [[ "$ans" =~ ^[yY]$ ]] || { echo "Cancelled."; exit 0; }
    fi
    phase_destroy_devpod
    phase_destroy_vms
    phase_destroy_network
    phase_destroy_kubeconfig
    phase_destroy_hosts
    echo
    ok "k8s homelab destroyed (secrets, keys, backups, cloud images and k3s cache preserved)"
}

main "$@"
