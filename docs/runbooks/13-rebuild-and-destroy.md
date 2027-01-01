# Runbook 13 — Rebuild and destroy the homelab

**Goal:** tear the whole 2-node k3s homelab down and recreate it on a host
with KVM/libvirt, Podman, and the `kvm`/`vm` helpers from `~/0` already set up.

**Preconditions:** the homelab tree (including the gitignored `.local/` secrets
and SOPS age key) is present at `~/Sync/Repos/k8s-homelab-kvm`; the repo is
clean and pushed to `origin/main`; internet access works.

## Rebuild from scratch

```bash
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/00-rebuild-homelab.sh --dry-run   # preview
./scripts/00-rebuild-homelab.sh             # confirm, then rebuild
```

Phases: host prep (`.local` dirs, SSH config, `k8s` network/pool, `/etc/hosts`)
→ create both VMs via `vm run`, wait for first-boot cloud-init/SSH, pin MACs
and netplan, wait for `192.168.123.11/.12` → `10-prepare-nodes.sh` (reboot if
kernel upgraded) → Devpod workspace → k3s server + worker → SOPS/Flux secrets,
Flux bootstrap, Kustomizations Ready → endpoints → `40-verify.sh`.

Expect ~10 minutes on a fresh host. `/etc/hosts` entries and `sudo` are needed
during host prep.

## Destroy

```bash
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/00-destroy-homelab.sh --dry-run   # preview
./scripts/00-destroy-homelab.sh             # confirm, then destroy
```

Removes: Devpod workspace `k8s-homelab-kvm`, both VMs and their disks/seed
ISOs, libvirt network `k8s`, libvirt pool `cloudinit-vms` (only when its path
is `.local/vms`), `.local/kube/config`, and lab `/etc/hosts` entries
(`/etc/hosts.bak` kept). Preserves `.local/sops`, `.local/ssh`, cloud images,
k3s binary cache, backups and archive, so a rebuild can start immediately.

Options: `--yes` (no confirmation), `--keep-network`, `--keep-hosts`.

## Normal daily stop / start

See [runbook 03](03-session-lifecycle.md). To stop without destroying:
`devpod stop k8s-homelab-kvm`, shut down worker then control plane, then
`kvm off`. Start next day with `kvm on` → `vm start k8s-cp-01` →
`vm start k8s-worker-01` → `devpod up . --ide none`.
