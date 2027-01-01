# Runbook 12 — Migrate the homelab to a new host

**Goal:** Move the 2-node k3s homelab from the current Fedora 44 workstation to
a bare-metal Fedora 45 Sway install without losing the cluster: carry the git
working tree, a fresh cluster backup, the k3s server identity, the host
configuration and the keys, then rebuild the VMs and restore the datastore.

**Topology:** source host `crux` (Fedora 44, KVM/libvirt) → target host (Fedora
45 Sway, KVM/libvirt). Guests keep the same names, IPs and MACs:
`k8s-cp-01` `192.168.123.11`, `k8s-worker-01` `192.168.123.12`, network `k8s`
(`virbr1`, `192.168.123.0/24`). The bundle carries **configuration and cluster
state, not VM disks**; the VMs are re-provisioned on the target.

> This file is also shipped as the bundle's `README.md`. When read from the
> extracted bundle, repo-relative paths (`docs/...`, `scripts/...`) refer to
> `repo/k8s-homelab-kvm/`.

**Preconditions:** both VMs are healthy and the repo is at a known commit; the
target host has internet access for packages, the Ubuntu cloud image and
container images; ~1 GB free on the target for the bundle plus ~2 GB working
space. The bundle contains private keys — keep it encrypted.

## One command

The bundle ships `restore-all.sh`, which performs the whole migration:

```bash
mkdir -p ~/migration
gpg -d ~/k8s-homelab-migration-YYYYMMDD.tar.zst.gpg | tar --zstd -x -C ~/migration
cd ~/migration
./restore-all.sh
```

It runs the phases in order — host, VMs, nodes, control plane, worker, PV,
verify — and is resumable:

```bash
./restore-all.sh --yes                 # no confirmation prompts
./restore-all.sh --with-devpod         # also build the Devpod workspace
./restore-all.sh --from worker         # resume after a failure
./restore-all.sh --image /path/to/ubuntu-24.04-server-cloudimg-amd64.img
./restore-all.sh --dry-run             # print the plan, change nothing
```

It creates the two VMs itself (no `vm run` prompts), pinning the original MACs,
downloads the Ubuntu 24.04 cloud image unless `--image` is given, installs k3s
from the bundled binary, restores the datastore and server identity, joins the
worker and restores the PV archive. Expect ~20–30 minutes and a sudo prompt.
The manual walkthrough below explains each step and is the fallback.

## 00. What the bundle contains

| Path | Contents |
|---|---|
| `restore-all.sh` | One-command restore (`99-migrate-all.sh` wrapper) |
| `repo/k8s-homelab-kvm` | Full working tree **including `.git`** and uncommitted files |
| `repo/kvm-vm-provisioner` | The external provisioner, unchanged |
| `cluster/k3s-state.db.gz` | Online SQLite datastore snapshot |
| `cluster/k3s-server-state.tar.gz` | `token`, `node-token`, `tls/`, `cred/` — **required** to decrypt and identify the restored datastore |
| `cluster/pvc-storage-k8s-worker-01.tar.gz` | Prometheus PV data |
| `secrets/` | SOPS age key, node SSH key, kubeconfig (mode 700) |
| `vms/` | Domain XML (MACs/RAM/CPU) and the `k8s` network XML |
| `host/` | `/etc/hosts` snippet, SSH config, TLP, starship/eza, package list, `bashrc.snippet` |
| `tools/devpod`, `cache/k3s-*` | Devpod binary and the pinned k3s binary |

## 01. Export on the old host

```bash
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/90-export-migration.sh
```

The script starts any stopped VM, waits for both nodes, runs
`scripts/50-backup.sh`, and shuts down **only the VMs it started**. It then
writes `~/k8s-homelab-migration-YYYYMMDD.tar.zst` and encrypts it to
`.tar.zst.gpg` with a passphrase you choose. Useful flags:

```bash
./scripts/90-export-migration.sh --no-encrypt        # leave a plain .tar.zst
./scripts/90-export-migration.sh --no-backup         # use the latest backup
./scripts/90-export-migration.sh --passphrase-file P # non-interactive GPG
./scripts/90-export-migration.sh --encrypt-only ~/k8s-homelab-migration-YYYYMMDD.tar.zst
```

Verify before moving it:

```bash
gpg -d ~/k8s-homelab-migration-YYYYMMDD.tar.zst.gpg | tar --zstd -tf - | head
```

Copy the `.gpg` file to external media. **Do not** copy the passphrase with it.

## 02. Prepare Fedora 45 Sway

```bash
sudo dnf install -y libvirt-daemon-kvm libvirt-client virt-install qemu-kvm \
  genisoimage podman python3-pyyaml tlp zstd rsync git openssh-clients
sudo dnf install -y starship eza tree neovim      # optional, cosmetic
sudo usermod -aG libvirt,kvm "$USER"
for u in virtqemud.socket virtnetworkd.socket virtstoraged.socket virtlogd.socket; do
  sudo systemctl enable --now "$u"
done
sudo systemctl enable --now tlp
newgrp libvirt   # or log out and back in
virsh version
```

## 03. Extract and restore host files

```bash
mkdir -p ~/migration
gpg -d k8s-homelab-migration-YYYYMMDD.tar.zst.gpg | tar --zstd -x -C ~/migration
mkdir -p ~/Sync/Repos
cp -a ~/migration/repo/k8s-homelab-kvm ~/Sync/Repos/
cp -a ~/migration/repo/kvm-vm-provisioner ~/Sync/Repos/
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/91-import-migration.sh host --bundle ~/migration
```

This installs nothing that is already present, adds the SSH key and kubeconfig,
restores the age key, appends the `/etc/hosts` entries, defines/starts the
`k8s` network and the `cloudinit-vms` pool, and re-applies the `qemu` ACL on
`$HOME`. Log out and back in for the group change, then check:

```bash
virsh net-list --all
virsh pool-list --all
```

## 04. Recreate the VMs

Use the provisioner interactively. Answer exactly:

| Prompt | `k8s-cp-01` | `k8s-worker-01` |
|---|---|---|
| Distro / version | Ubuntu 24.04 | Ubuntu 24.04 |
| Name | `k8s-cp-01` | `k8s-worker-01` |
| Username | `ratlab` | `ratlab` |
| Hostname | `k8s-cp-01` | `k8s-worker-01` |
| vCPUs | 2 | 2 |
| RAM (MiB) | 3072 | 1536 |
| Disk (GB) | 30 | 30 |
| Network | `k8s` | `k8s` |
| SSH key | `~/.ssh/k8s-homelab-kvm.pub` | same |

Then pin the original MACs so the static DHCP reservations hand out `.11` and
`.12` (the saved domain XMLs in `vms/` hold the values):

```bash
./scripts/91-import-migration.sh macs --bundle ~/migration --yes
```

Wait for the leases and clear stale host keys:

```bash
getent hosts k8s-cp-01 k8s-worker-01
ssh-keygen -R 192.168.123.11; ssh-keygen -R 192.168.123.12
ssh ratlab@192.168.123.11 'hostname'
```

## 05. Install k3s and restore the cluster

Copy the bundled k3s binary into the host cache so the installer does not need
to download it:

```bash
mkdir -p ~/.cache/k3s-homelab
cp ~/migration/cache/k3s-* ~/.cache/k3s-homelab/
```

Prepare the nodes. This updates packages, loads the kernel modules, applies the
sysctls and installs `sqlite3` (the datastore is SQLite, not etcd):

```bash
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/10-prepare-nodes.sh
```

Start the operator workspace once; it carries `kubectl` (the host deliberately
stays free of cluster tooling):

```bash
install -m 755 ~/migration/tools/devpod ~/.local/bin/devpod
devpod up . --ide none
```

Install k3s from inside the workspace, then restore the datastore on the host:

```bash
devpod ssh k8s-homelab-kvm --command 'cd /workspaces/k8s-homelab-kvm && ./scripts/20-install-k3s-server.sh'

cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/91-import-migration.sh cluster --bundle ~/migration --yes
```

`cluster` stops k3s, keeps the fresh server state under
`/root/k3s-pre-restore-*`, replaces `state.db`, restores `token`/`tls`/`cred`,
regenerates the admin kubeconfig and starts k3s. It also removes the stale
worker Node object from the restored datastore.

Refresh the host kubeconfig from the restored server (the installer's copy was
generated before the restore):

```bash
ssh k8s-cp-01 'sudo cat /etc/rancher/k3s/k3s.yaml' \
  | sed 's/127\.0\.0\.1/192.168.123.11/' > ~/.kube/config
chmod 600 ~/.kube/config
```

Join the worker and verify:

```bash
devpod ssh k8s-homelab-kvm --command 'cd /workspaces/k8s-homelab-kvm && ./scripts/30-join-worker.sh'
devpod ssh k8s-homelab-kvm --command 'kubectl get nodes -o wide'
```

## 06. Restore the PersistentVolume data

Prometheus's PVC lives on the worker at `/var/lib/rancher/k3s/storage`. Restore
it before the workload is expected to keep history:

```bash
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/91-import-migration.sh pv --bundle ~/migration --yes
```

The script stops k3s on the worker, extracts the archive and starts it again.
Prometheus will roll out on its own; if it was already running, the pod
restarts once.

## 07. Verify

```bash
devpod ssh k8s-homelab-kvm --command 'cd /workspaces/k8s-homelab-kvm && ./scripts/40-verify.sh'
```

Then check the things a successful restore must show:

- `kubectl get nodes` → both `Ready`, `v1.37.1+k3s1`.
- `flux get kustomizations` → all `Ready=True` (Flux re-fetches from GitHub).
- `kubectl get pods -A` → no `CrashLoopBackOff`; Prometheus `Running`.
- Routes from the host: `podinfo.local` `200`, `ratlab-demo.local` `200`,
  `grafana.local` `302`, `flux.local` reachable (`/etc/hosts` restored).
- Prometheus targets: no `down`.
- `kubectl get networkpolicy -A` and `kubectl get resourcequota -A` still show
  the Phase 9 objects (they are in the restored datastore).

## 08. Post-migration

- **Commit and push** the working tree (`main` is still at `5aff1e1` on
  GitHub). Until then Flux reconciles the old commit and the NetworkPolicy,
  quota and backup files are only local / manually applied.
- Re-link the backup timer:
  `systemctl --user link ~/Sync/Repos/k8s-homelab-kvm/systemd/user/k8s-homelab-backup.{service,timer}`
  then `systemctl --user enable --now k8s-homelab-backup.timer`.
- Add the `kvm`/`vm` wrappers to `~/.bashrc` from `host/bashrc.snippet` if you
  want them in new shells.
- Keep the old host untouched until the new cluster has passed one backup and
  one Flux reconcile.

## Notes / gotchas

- **The k3s server token is mandatory.** `state.db` bootstrap data is encrypted
  with it; a datastore restored next to a different token is unusable. The
  backup now captures `token`, `node-token`, `tls` and `cred`.
- **This is a rebuild, not a clone.** VM disks are not in the bundle. Expect
  ~30–45 min for packages, the cloud image, k3s and image pulls.
- **MACs matter.** The static DHCP reservations are keyed by MAC; pin them
  before installing k3s, or the API server certificate SAN (`.11`) no longer
  matches the node's address.
- **Old kubeconfig** is valid only because `server/tls` is restored. If the API
  rejects it, re-fetch `k3s.yaml` as shown in §05.
- **Uncommitted state:** the restored datastore already contains the manually
  applied policies, but GitOps does not own them until you push.
- The bundle's secrets are as sensitive as the cluster itself; lose the GPG
  passphrase and the bundle cannot be opened.
