# Runbook 11 — Backups, restore, and upgrades

**Goal:** Give the cluster a tested recovery path and a repeatable upgrade path:
back up the state git cannot reproduce, restore it after a lost or corrupted
control plane, and move k3s/Flux/Helm components forward (and back) without
guesswork.

**Topology:** 2-node k3s (`k8s-cp-01` 192.168.123.11 control plane,
`k8s-worker-01` 192.168.123.12 worker) on libvirt/KVM. k3s uses the default
**SQLite** datastore on `k8s-cp-01`; the only PersistentVolume is Prometheus's
2 GiB `local-path` volume on `k8s-worker-01`.

**Preconditions:** Both VMs running; SSH to both nodes; the host has the repo
checked out and `python3`; `~/.config/sops/age/keys.txt` exists on the host
(needed to decrypt secrets on a rebuilt cluster). See
[ADR-0011](../adr/0011-backup-restore.md).

## 01. Take a backup

Run on the **host**, not in the workspace, so the backup lands outside the
cluster it protects:

```bash
cd ~/Sync/Repos/k8s-homelab-kvm
./scripts/50-backup.sh                 # datastore + PV data + manifest
./scripts/50-backup.sh --with-age-key  # also copy the SOPS age key (sensitive)
./scripts/50-backup.sh --keep 14       # change retention (default 7)
```

Output layout:

```text
~/backups/k8s-homelab/<UTC timestamp>/
├── k3s-state.db.gz              # online SQLite backup, integrity-checked
├── k3s-server-state.tar.gz      # token + node-token + tls + cred (required)
├── pvc-storage-k8s-worker-01.tar.gz
├── MANIFEST.txt                 # git SHA, node versions, sha256 of each file
└── age-keys.txt                 # only with --with-age-key
```

Verify by hand if needed:

```bash
gzip -t ~/backups/k8s-homelab/<ts>/*.gz && echo archives-ok
cat ~/backups/k8s-homelab/<ts>/MANIFEST.txt
```

The datastore snapshot is taken with `sqlite3 .backup` **while k3s runs**; this
is the supported online method. `k3s etcd-snapshot` does **not** apply here and
fails with `etcd datastore disabled` — see the [ADR](../adr/0011-backup-restore.md).

The server identity archive is not optional: k3s uses
`/var/lib/rancher/k3s/server/token` as the passphrase that encrypts bootstrap
data inside `state.db`. A datastore restored beside a different token cannot be
decrypted. `tls/` preserves the cluster CA, so the existing kubeconfig keeps
working.

**Get a copy off the host.** The backup directory protects against VM/cluster
loss, not host loss. Copy it to an external disk or another machine:

```bash
rsync -a --delete ~/backups/k8s-homelab/ /run/media/$USER/<disk>/k8s-homelab/
```

### Schedule it (optional, daily)

The repo ships systemd user units:

```bash
systemctl --user link ~/Sync/Repos/k8s-homelab-kvm/systemd/user/k8s-homelab-backup.{service,timer}
systemctl --user enable --now k8s-homelab-backup.timer
systemctl --user list-timers k8s-homelab-backup.timer
loginctl enable-linger "$USER"   # run even when not logged in
```

`Persistent=true` makes a missed run execute after boot. Logs:
`journalctl --user -u k8s-homelab-backup.service`.

## 02. Restore — fast path (keep cluster identity)

Use when the control plane's datastore is lost or corrupted but you still have
the node(s) and a recent `k3s-state.db.gz`.

1. **Reinstall k3s at the pinned version** on `k8s-cp-01` using
   [runbook 01](01-install-k3s.md) (or re-run `scripts/20-install-k3s-server.sh`).
   Do **not** join the worker yet.
2. **Stop k3s** so the datastore is not in use:

   ```bash
   ssh k8s-cp-01 'sudo systemctl stop k3s'
   ```

3. **Push the snapshot and server identity, then replace the datastore:**

   ```bash
   TS=<timestamp>
   scp ~/backups/k8s-homelab/$TS/k3s-state.db.gz \
       ~/backups/k8s-homelab/$TS/k3s-server-state.tar.gz k8s-cp-01:/tmp/
   ssh k8s-cp-01 'sudo bash -s' <<'EOF'
   set -euo pipefail
   base=/var/lib/rancher/k3s/server
   keep=/root/k3s-pre-restore-$(date -u +%Y%m%dT%H%M%SZ)
   mkdir -p "$keep"
   for p in db token node-token tls cred; do
     [ -e "$base/$p" ] && cp -a "$base/$p" "$keep/" || true
   done
   rm -f "$base/db/state.db" "$base/db/state.db-wal" "$base/db/state.db-shm"
   gunzip -c /tmp/k3s-state.db.gz > "$base/db/state.db"
   chmod 600 "$base/db/state.db"
   # Token + TLS + cred make the datastore decryptable and keep the CA.
   tar -C "$base" -xzf /tmp/k3s-server-state.tar.gz
   # Regenerate the admin kubeconfig from the restored TLS.
   rm -f /etc/rancher/k3s/k3s.yaml
   EOF
   ```

4. **Start k3s and watch it come up:**

   ```bash
   ssh k8s-cp-01 'sudo systemctl start k3s'
   ssh k8s-cp-01 'sudo journalctl -u k3s -f'   # Ctrl-C when "Node controller sync successful"
   ```

5. **Rejoin the worker** if it was rebuilt (see [runbook 01](01-install-k3s.md));
   an existing worker reconnects on its own.
6. **Verify:**

   ```bash
   kubectl get nodes
   kubectl get pods -A --no-headers | grep -v -E 'Running|Completed' || true
   flux get kustomizations
   kubectl -n monitoring get pvc
   ```

7. **Restore PV data only if the volume is empty.** Prometheus rebuilds its TSDB
   from scratch; restore the archive only when the historical metrics matter:

   ```bash
   # A worker runs k3s-agent, not k3s.
   ssh k8s-worker-01 'sudo systemctl stop k3s-agent'
   scp ~/backups/k8s-homelab/$TS/pvc-storage-k8s-worker-01.tar.gz k8s-worker-01:/tmp/
   ssh k8s-worker-01 'sudo bash -s' <<'EOF'
   set -euo pipefail
   tar -C /var/lib/rancher/k3s/storage -xzf /tmp/pvc-storage-k8s-worker-01.tar.gz
   EOF
   ssh k8s-worker-01 'sudo systemctl start k3s-agent'
   ```

## 03. Restore — clean rebuild (snapshot unusable)

Git is the source of truth; a fresh cluster converges to the same desired state.

1. Rebuild both VMs and install k3s per [runbook 01](01-install-k3s.md).
2. Recreate the `sops-age` Secret in `flux-system` from the host key (this is
   the step the backup cannot do for you):

   ```bash
   kubectl -n flux-system create secret generic sops-age \
     --from-file=age.agekey="$HOME/.config/sops/age/keys.txt"
   ```

3. Re-apply the Flux entrypoint exactly as Flux was bootstrapped originally —
   the `FluxInstance` path in [runbook 07](07-flux-webui.md), or
   `clusters/k8s-homelab/` if bootstrapping with the CLI.
4. Watch it converge:

   ```bash
   flux get kustomizations -A --watch
   kubectl get pods -A --watch
   ```

5. Re-add the host `/etc/hosts` entries (`podinfo.local`, `ratlab-demo.local`,
   `grafana.local`, `flux.local` → `192.168.123.11`).
6. Expected loss: in-cluster object history (Leases, old ReplicaSets, CR status)
   and Prometheus history. Desired state, images and secrets are fully recovered
   from git + the age key.

## 04. Upgrade k3s

**Before anything:** take a backup (§01) and read the k3s release notes. Pin the
target version; both nodes must run the same version.

1. **Pick the version** and update the pin in the scripts:
   `K3S_VERSION` in [`scripts/20-install-k3s-server.sh`](../../scripts/20-install-k3s-server.sh)
   and [`scripts/30-join-worker.sh`](../../scripts/30-join-worker.sh).
2. **Control plane first:**

   ```bash
   ssh k8s-cp-01 'curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=<vX.Y.Z+k3sN> sh -'
   ssh k8s-cp-01 'sudo systemctl status k3s --no-pager'
   kubectl get nodes
   ```

3. **Then the worker** (cordon/drain first, uncordon after):

   ```bash
   kubectl cordon k8s-worker-01
   kubectl drain k8s-worker-01 --ignore-daemonsets --delete-emptydir-data
   ssh k8s-worker-01 'curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=<vX.Y.Z+k3sN> K3S_URL=https://192.168.123.11:6443 K3S_TOKEN=<token> sh -'
   kubectl uncordon k8s-worker-01
   ```

   The token is on `k8s-cp-01` at `/var/lib/rancher/k3s/server/node-token`.
4. **Verify:** `kubectl get nodes -o wide` (same version, both `Ready`),
   `flux get kustomizations`, all pods `Running`, the three routes answer, and
   Prometheus has no failing targets.
5. **Rollback:** Kubernetes does not support downgrading the control plane.
   Reinstalling the older k3s binary may work for a patch bump, but the reliable
   rollback is the datastore snapshot taken in step 0, restored per §02.

## 05. Upgrade Flux and Helm-managed components

- **Flux:** the `FluxInstance` pins `spec.distribution.version: "2.9.x"`. To
  take a new minor, change the pin, commit, and let the operator reconcile:

  ```bash
  kubectl -n flux-system get fluxinstance flux -o jsonpath='{.status}'
  flux get kustomizations -A
  ```

  The operator owns the Flux Deployments; do not `kubectl edit` them.
- **Charts (Envoy Gateway, kube-prometheus-stack, Trivy Operator):** bump the
  `HelmRelease.spec.chart.spec.version` in git. Flux's helm-controller performs
  the upgrade and reports `Ready=True`/`Released=True`:

  ```bash
  flux get helmreleases -A
  ```

  If a release wedges, `flux suspend helmrelease <name> -n <ns>`, fix the
  version/values in git, then `flux resume`.
- Take a backup before a chart bump that changes storage or CRDs.

## 06. Post-change checklist

- `kubectl get nodes` → both `Ready`, same k3s version.
- `kubectl get pods -A --no-headers | grep -v -E 'Running|Completed'` → empty.
- `flux get kustomizations` and `flux get helmreleases -A` → all `Ready=True`.
- Routes: `podinfo.local` `200`, `ratlab-demo.local` `200`, `grafana.local`
  `302`, `flux.local` reachable.
- Prometheus targets: no `down`.
- Update [`system-inventory.md`](../system-inventory.md) with the new versions
  and this runbook's date.

## Notes / exceptions

- The backup is host-local by default; copy it off-host for real DR.
- Prometheus PVC archives are best-effort (live TSDB). Metrics are disposable.
- The SOPS age key is the one artifact git cannot recover: store a copy offline
  and never commit it. Losing it makes every `*.sops.yaml` unrecoverable.
- `~/.cache/k3s-homelab/k3s-<version>` on the host keeps reinstall offline-fast
  (see `scripts/lib.sh`).
