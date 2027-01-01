# Runbook 10 — NetworkPolicies (pod-to-pod segmentation)

**Goal:** Enforce default-deny ingress on the namespaces we own, allow only the
traffic each workload actually needs, and prove the policy is enforced — using
the NetworkPolicy controller k3s already runs, with no CNI change. Correct the
earlier assumption that segmentation required Cilium.

**Topology:** 2-node k3s (`k8s-cp-01` 192.168.123.11 control plane,
`k8s-worker-01` 192.168.123.12 worker), Flannel CNI, k3s's embedded
NetworkPolicy controller, Flux Operator + FluxInstance, Envoy Gateway
(`envoy-gateway-system`), Prometheus/Grafana (`monitoring`), apps `podinfo` and
`ratlab-demo`.

**Preconditions:** Cluster healthy (`kubectl get nodes` both `Ready`); Flux
`Kustomization infrastructure` and `apps` `Ready=True`; the three public routes
reachable (`podinfo.local`, `ratlab-demo.local`, `grafana.local`).

## 01. Confirm the policy controller is enabled

The k3s unit must **not** contain `--disable-network-policy`:

```bash
ssh k8s-cp-01 'sudo systemctl cat k3s | grep -c -- --disable-network-policy'   # expect 0
```

k3s enables the controller (kube-router implementation) by default; the flag is
the only way to turn it off. See [ADR-0010](../adr/0010-network-policies.md).

## 02. Manifests

Policies are ordinary `networking.k8s.io/v1` objects, reconciled by Flux:

| File | Contents |
|---|---|
| [`apps/podinfo/networkpolicy.yaml`](../../apps/podinfo/networkpolicy.yaml) | default-deny ingress; Envoy Gateway and `monitoring` → 9898 |
| [`apps/ratlab-demo/networkpolicy.yaml`](../../apps/ratlab-demo/networkpolicy.yaml) | default-deny ingress; Envoy Gateway and `monitoring` → 8080 |
| [`infrastructure/monitoring/networkpolicy.yaml`](../../infrastructure/monitoring/networkpolicy.yaml) | default-deny; intra-namespace; Envoy Gateway → Grafana 3000; node CIDR → all pods (kubelet probes, apiserver → operator webhook) |
| [`infrastructure/trivy-operator/networkpolicy.yaml`](../../infrastructure/trivy-operator/networkpolicy.yaml) | default-deny; `monitoring` → trivy-operator 8080 |

Each file is listed in the namespace's `kustomization.yaml`, so a commit is the
only deployment step.

## 03. Apply and verify

```bash
flux reconcile source git flux-system
flux reconcile kustomization infrastructure --with-source
flux reconcile kustomization apps --with-source
kubectl get networkpolicy -A
```

Expected traffic matrix:

| Source | Destination | Result |
|---|---|---|
| `envoy-gateway-system` | `podinfo:9898`, `ratlab-demo:8080` | ✅ allowed |
| `monitoring` | podinfo, ratlab-demo, trivy-operator | ✅ allowed (scrapes) |
| `monitoring` (Grafana) | `envoy-gateway-system` | ✅ allowed (north/south response path is stateful) |
| any other namespace | app pod IP directly | ❌ refused |
| `kubelet` (node) | app pods | ✅ allowed (probes keep working) |
| `kube-apiserver` (node) | prometheus-operator webhook 10250 | ✅ allowed |

Checks:

```bash
# public routes still work (run from the host or workspace)
for h in podinfo.local ratlab-demo.local grafana.local; do
  curl -s -o /dev/null -w "$h %{http_code}\n" -H "Host: $h" http://192.168.123.11/
done

# no pod lost readiness
kubectl get pods -A --no-headers | grep -v -E 'Running|Completed' || true

# Prometheus still scrapes everything
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090 &
curl -s 'http://127.0.0.1:9090/api/v1/targets' \
  | jq -r '[.data.activeTargets[].health] | group_by(.) | map({(.[0]): length}) | add'
```

Verified 2026-11-08: all routes `200`/`302`, **16/16** scrape targets `up`, and a
`busybox` pod in `default` was refused when connecting to the app pod IPs
directly.

Negative test (optional, leaves no trace):

```bash
kubectl run netpol-test --image=busybox:1.36 --restart=Never --command -- sleep 120
kubectl wait --for=condition=Ready pod/netpol-test --timeout=90s
IP=$(kubectl get pod -n podinfo -o jsonpath='{.items[0].status.podIP}')
kubectl exec netpol-test -- wget -T 4 -qO- "http://$IP:9898/"   # expect failure
kubectl delete pod netpol-test
```

## 04. Guardrails in the same change

The app namespaces also gained a `ResourceQuota` and a `LimitRange`
(`resourcequota.yaml`), so a single workload cannot consume the node:
namespace requests ≤ 300m CPU / 256Mi, limits ≤ 1 CPU / 512Mi, 5 pods, and
defaults for containers that omit resources. Check usage with
`kubectl get resourcequota -n podinfo -n ratlab-demo`.

## 05. Rollback

Policies are additive; deleting them restores the previous allow-all behaviour
without touching the workloads:

```bash
kubectl delete -f apps/podinfo/networkpolicy.yaml -f apps/ratlab-demo/networkpolicy.yaml
```

To make the rollback permanent, revert the commit — Flux prunes the objects.

## Notes / exceptions

- Egress is **not** restricted. Rationale and the follow-up path are in
  [ADR-0010](../adr/0010-network-policies.md).
- `envoy-gateway-system` and `flux-system` are intentionally not default-denied
  (north/south entry point; operator-managed UI policy).
- The `monitoring` policy hardcodes the node subnet `192.168.123.0/24`; update
  it together with `inventory/nodes.yml` if the lab network changes.
- `podinfo` and `ratlab-demo` allow `monitoring` on the app port for future
  ServiceMonitors; today neither app is scraped.
