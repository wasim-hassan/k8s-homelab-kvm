# ADR-0010 — NetworkPolicies without changing the CNI

- **Status:** Accepted (2026-11-08)
- **Deciders:** AI + user
- **Supersedes:** the "NetworkPolicy needs Cilium" assumption recorded in
  [ADR-0007](0007-security-hardening.md) and in the Phase 4/7 sections of the
  [roadmap](../roadmap.md).
- **Context:** Phase 7 deferred pod-to-pod segmentation because the roadmap
  assumed a "policy-capable CNI" was required, and Phase 4 (Cilium) is skipped.
  That assumption is wrong for k3s.

## Context

k3s ships its own NetworkPolicy controller (the kube-router implementation)
inside the server and agent processes. It is **enabled by default** and can only
be turned off by starting k3s with `--disable-network-policy`. This cluster's
systemd unit starts `k3s server` with `--node-name`, `--node-ip`,
`--write-kubeconfig-mode` and `--disable traefik` only — the network-policy
controller is running.

So standard `networking.k8s.io/v1` NetworkPolicies are enforced today, on the
default Flannel CNI, with no Cilium, no CNI replacement, and no control-plane
reinstall. The earlier deferral was based on an untested assumption.

## Decision

Add default-deny ingress policies plus explicit allow rules for the namespaces
that run workloads we own, and for the two namespaces that receive traffic from
inside the cluster:

| Namespace | Policy | Allowed ingress |
|---|---|---|
| `podinfo` | default-deny | Envoy Gateway → 9898; `monitoring` → 9898 |
| `ratlab-demo` | default-deny | Envoy Gateway → 8080; `monitoring` → 8080 |
| `monitoring` | default-deny | intra-namespace (scrapes, Grafana → Prometheus); Envoy Gateway → Grafana 3000; node CIDR (kubelet probes + apiserver → operator webhook) |
| `trivy-system` | default-deny | `monitoring` → trivy-operator 8080 (metrics) |

Deliberate exclusions:

- **Egress stays unrestricted everywhere.** No namespace in this lab needs
  outbound filtering: the apps are stateless and accept only inbound; Flux,
  Envoy and the Trivy scan jobs need outbound access to GitHub, GHCR, the
  vulnerability DB and the Kubernetes API. An egress default-deny would add DNS,
  image-pull and apiserver failure modes for no practical gain at two nodes.
  It is the documented next step if the lab ever runs untrusted workloads.
- **`envoy-gateway-system` has no default-deny.** It is the north/south entry
  point by design and must accept traffic from anywhere (`0.0.0.0/0`). A policy
  there would be pure ceremony.
- **`flux-system` is not default-denied.** Flux needs to accept git webhooks
  from GitHub and the Flux Web UI is routed through Envoy Gateway; the Flux
  Operator already manages a `flux-operator-web` NetworkPolicy for its own UI
  and sets `spec.cluster.networkPolicy: false` in the `FluxInstance` for the
  same reason. Adding a hand-written policy here would fight the operator.
- **`kube-system` is left to k3s.** It is system-managed and its traffic
  patterns (CoreDNS, metrics-server, servicelb) change with k3s releases.

The node CIDR in the `monitoring` policy (`192.168.123.0/24`) matches
[`inventory/nodes.yml`](../../inventory/nodes.yml). It is needed because kubelet
probes and the kube-apiserver's calls to the prometheus-operator admission
webhook originate from the node network, not from a pod, so they cannot be
selected with a `namespaceSelector`.

## Consequences

- **Positive:** App workloads are isolated by default; a compromised pod cannot
  reach another app's pods directly. Cross-namespace traffic is explicit and
  reviewable in git. No new component, no CNI change, no extra RAM.
- **Negative:** New app ports or new cross-namespace callers require a policy
  change in the same commit. The monitoring policy has one environment-specific
  value (the node subnet) that must be updated if the lab network changes.
- **Neutral:** The policies are plain Kubernetes objects delivered by Flux, so
  they are reconciled and pruned like everything else.

## Verification

Executed 2026-11-08 against `main@sha1:5aff1e1`:

- `kubectl get networkpolicy -A` shows the expected policies.
- `curl -H 'Host: podinfo.local' http://192.168.123.11/` → `200`;
  `ratlab-demo.local` → `200`; `grafana.local` → `302` (login redirect).
- Direct pod-IP access from an unlabelled namespace is refused:
  a `busybox` pod in `default` could not connect to `podinfo:9898` or
  `ratlab-demo:8080`, while the same ports were reachable through the gateway.
- Prometheus reports **16/16 active targets `up`**, including the Grafana,
  operator, node-exporter, kube-state-metrics and `trivy-operator` targets.
- `kubectl get resourcequota` shows usage well under the new ceilings.

## Alternatives considered

| Option | Why rejected |
|---|---|
| **Cilium (Phase 4)** | Would enable the same NetworkPolicy API plus L7/Hubble, at the cost of a control-plane reinstall and more RAM on a 3 GiB node. Not required for L3/L4 policy. |
| **Calico** | Same API as what k3s already enforces; another CNI migration for no new capability at this scale. |
| **Kyverno / OPA for "policy"** | Admission policy answers a different question (what may be *created*); it does not segment traffic between running pods. |
| **No policies** | Leaves east-west traffic wide open and is the first gap a reviewer notices. |

## References

- [Runbook 10 — NetworkPolicies](../runbooks/10-network-policies.md)
- [Kubernetes — Network Policies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)
- [k3s — Networking](https://docs.k3s.io/networking)
- [ADR-0007 — Security hardening](0007-security-hardening.md)
- [ADR-0004 — Gateway API and ingress](0004-gateway-api-and-ingress.md)
