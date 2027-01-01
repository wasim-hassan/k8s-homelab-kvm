# ADR-0011 — Backup and restore strategy

- **Status:** Accepted (2026-11-08)
- **Deciders:** AI + user
- **Context:** The cluster had no recovery story: git holds the desired state,
  but the runtime state (k3s datastore, PersistentVolume contents) and the SOPS
  age key existed in exactly one place each.

## Context

Three different kinds of state have to survive the loss of a VM or the host:

| State | Where it lives | Reproducible from git? |
|---|---|---|
| Manifests, HelmReleases, Kustomizations | git | yes |
| Secrets (ciphertext) | git (SOPS) | yes, **but only with the age private key** |
| k3s datastore (API objects, Lease, CR status) | SQLite `state.db` on `k8s-cp-01` | mostly, by re-reconciling |
| k3s server identity (token, TLS, cred) | `/var/lib/rancher/k3s/server/` on `k8s-cp-01` | **no** |
| PersistentVolume data | `/var/lib/rancher/k3s/storage` on `k8s-worker-01` | no |

Two facts shaped the design, both verified on 2026-11-08:

1. **The datastore is SQLite, not etcd.** k3s defaults to SQLite; this cluster
   never enabled `--cluster-init`. `k3s etcd-snapshot save` therefore fails with
   `etcd datastore disabled`, and the etcd snapshot flags (`--etcd-snapshot-*`)
   do nothing here. Backups must use SQLite semantics.
2. **SQLite can be copied safely while k3s runs.** `sqlite3 .backup` uses
   SQLite's online backup API and produces a consistent snapshot without
   stopping the control plane. The copy is integrity-checked with
   `PRAGMA integrity_check` before it leaves the node: it returned `ok` on a
   47 MB datastore with 3099 `kine` rows, compressing to 6.3 MB.

## Decision

`scripts/50-backup.sh` (run on the host) writes a timestamped directory under
`~/backups/k8s-homelab/` containing:

1. **`k3s-state.db.gz`** — online SQLite backup of
   `/var/lib/rancher/k3s/server/db/state.db`, WAL checkpointed, integrity
   checked, gzipped.
2. **`k3s-server-state.tar.gz`** — `token`, `node-token`, `tls/` and `cred/`
   from `/var/lib/rancher/k3s/server/`. The **server token is required**: k3s
   uses it as the passphrase for bootstrap data inside the datastore, so a
   `state.db` restored beside a different token cannot be decrypted. `tls/`
   preserves the cluster CA, which is what keeps the existing kubeconfig valid
   across a rebuild on new hardware. Verified 2026-12-10: the archive is 17 KB
   and contains `token` plus the CA and client certs.
3. **`pvc-storage-<node>.tar.gz`** — `/var/lib/rancher/k3s/storage` from each
   node that has it (today: `k8s-worker-01`, holding Prometheus's 2 GiB PVC).
   tar exit status 1 ("file changed as we read it") is accepted because the
   Prometheus TSDB is live; a live TSDB archive is best-effort by nature and
   metrics are not business data.
4. **`MANIFEST.txt`** — timestamp, git commit, per-node k3s version, and
   checksums of every file.
5. **`age-keys.txt`** — *only* with `--with-age-key`, mode 600. Off by default:
   the key should normally be stored separately from the backups.

Retention defaults to 7 copies. SQLite's CLI (`sqlite3`, 3.45.1) is installed by
`scripts/10-prepare-nodes.sh` so the backup path does not depend on a manual
step.

**Restore model:** a lost cluster is rebuilt from four inputs — git, the
datastore snapshot, the server identity (token/TLS), and the age key. There are
two documented paths in
[runbook 11](../runbooks/11-backup-restore-upgrade.md):

- **Fast path (restore):** reinstall k3s at the pinned version, stop it, replace
  `state.db`, restore `token`/`node-token`/`tls`/`cred`, remove the stale
  WAL/SHM files, start it. Keeps cluster identity, the CA (and therefore the
  kubeconfig), Leases, CR status and the `local-path` PV binding.
- **Clean path (rebuild):** reinstall k3s, re-add the age key and Flux, and let
  GitOps reconcile everything. Loses in-cluster history and PVC contents, so it
  is the fallback when the snapshot is unusable.

The token requirement is documented by upstream: *"you must also back up the
server token file at `/var/lib/rancher/k3s/server/token` … If you do not use the
same token value when restoring, the snapshot will be unusable."*

**Targets:** RPO 24 h once the systemd timer is enabled (on-demand otherwise);
RTO ~30 min for the fast path on this hardware.

## Consequences

- **Positive:** A single command produces a verified, self-describing backup
  without stopping the cluster. The restore steps are tested for the backup
  half (snapshot + integrity check + archive verification) and documented for
  the restore half.
- **Negative:** The backup lives on the same host as the VMs. That covers VM
  loss and cluster corruption, **not** host loss — the backup directory must be
  copied off-host (external disk, another machine) to be a real DR copy.
  Prometheus data is captured inconsistently by design.
- **Neutral:** No new cluster component. No Velero, no Longhorn, no S3 bucket.

## Alternatives considered

| Option | Why rejected |
|---|---|
| **Velero** | Backs up Kubernetes objects and PVs via CSI snapshots; on k3s with `local-path` there is no CSI snapshotter, so PV backup would still be file-level. Adds a controller and object storage for a 2-node lab. |
| **Longhorn** | Replicated storage would improve durability, but it needs ~1 GiB+ RAM per node and the nodes have 3 GiB / 1.5 GiB total. |
| **Embedded etcd (`--cluster-init`)** | Would enable `k3s etcd-snapshot`, at the cost of a control-plane rebuild and higher memory/IO. SQLite is the right trade at this size. |
| **Copy `state.db` with `cp` while running** | Can capture a torn database because of the WAL. `sqlite3 .backup` is the supported online method. |
| **Back up only git** | Loses PVC data, cluster identity and every runtime object not expressed in git. |

## References

- [Runbook 11 — Backup, restore, and upgrades](../runbooks/11-backup-restore-upgrade.md)
- [Runbook 12 — Migrate the homelab to a new host](../runbooks/12-migrate-host.md)
- [`scripts/50-backup.sh`](../../scripts/50-backup.sh)
- [k3s — Backup and restore](https://docs.k3s.io/datastore/backup-restore)
- [SQLite — Online Backup API](https://www.sqlite.org/backup.html)
- [ADR-0005 — No Ansible; scripts + GitOps](0005-no-ansible-node-config.md)
