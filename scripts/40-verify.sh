#!/usr/bin/env bash
# ==================================== #
#   k8s-homelab-kvm                    #
#   scripts/40-verify.sh               #
#   wasim hassan                       #
# ==================================== #
#
# 40-verify.sh — confirm the cluster is healthy end to end.
#
# Read-only. Safe to run any time. Answers "is this a working cluster?"
# rather than "did the install commands return 0?".
#
# Usage:  ./scripts/40-verify.sh
#
# Exit:   0 = all checks passed, 1 = something is wrong.

set -uo pipefail

APP_NAME="Verify cluster"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

require_cmd ssh
require_cmd kubectl

expected_nodes=$(inv_all | grep -c '|')
cp_ip=$(inv_role_one control-plane | awk -F'|' '{print $2}')

heading "$APP_NAME"

# ═══════════════════════════════════════════════════════════════
# STEP 1: LOCAL TOOLING
# ═══════════════════════════════════════════════════════════════

section "Local tooling"
if command -v kubectl >/dev/null 2>&1; then
  success "kubectl present ($(kubectl version --client 2>/dev/null | awk '/Client Version/{print $3}'))"
else
  error "kubectl not found on PATH"
fi

KC_PATH="${KUBECONFIG:-$REPO_DIR/.local/kube/config}"
if [[ -f "$KC_PATH" ]]; then
  perms=$(stat -c '%a' "$KC_PATH")
  if [[ "$perms" == "600" ]]; then
    success "$KC_PATH exists, mode 600"
  else
    error "$KC_PATH mode is $perms — should be 600 (it is a cluster-admin credential)"
  fi
else
  error "$KC_PATH missing — run ./scripts/20-install-k3s-server.sh"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 2: API REACHABILITY
# ═══════════════════════════════════════════════════════════════

section "API reachability"
if kubectl --request-timeout=10s cluster-info >/dev/null 2>&1; then
  success "kubectl can talk to the cluster"
else
  error "kubectl cannot reach the API"
  summary; exit 1
fi

if timeout 5 bash -c "echo > /dev/tcp/$cp_ip/6443" 2>/dev/null; then
  success "host can reach https://$cp_ip:6443 directly"
else
  error "host cannot reach $cp_ip:6443"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 3: NODES
# ═══════════════════════════════════════════════════════════════

section "Nodes"
node_total=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
if [[ "$node_total" -eq "$expected_nodes" ]]; then
  success "$node_total node(s) registered (inventory expects $expected_nodes)"
else
  error "$node_total node(s) registered, inventory expects $expected_nodes"
fi

kubectl get nodes -o wide 2>/dev/null | sed 's/^/      /'

notready=$(kubectl get nodes --no-headers 2>/dev/null | grep -vc ' Ready ')
if [[ "$notready" -eq 0 ]]; then
  success "all nodes Ready"
else
  error "$notready node(s) not Ready"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 4: K3S SERVICES
# ═══════════════════════════════════════════════════════════════

section "k3s services"
while IFS='|' read -r node _ _ role _ _; do
  [[ -z "$node" ]] && continue
  svc="k3s"
  [[ "$role" == "worker" ]] && svc="k3s-agent"
  if ssh_node "$node" "sudo -n systemctl is-active --quiet $svc" 2>/dev/null; then
    success "$node $svc active"
  else
    error "$node $svc not active"
  fi
done < <(inv_all)

# ═══════════════════════════════════════════════════════════════
# STEP 5: CORE ADD-ONS
# ═══════════════════════════════════════════════════════════════

section "Core add-ons"
kubectl get pods -n kube-system --no-headers 2>/dev/null | sed 's/^/      /'

for want in coredns local-path-provisioner metrics-server; do
  if kubectl get deployment -n kube-system "$want" >/dev/null 2>&1; then
    ready_replicas=$(kubectl get deployment -n kube-system "$want" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    if [[ "${ready_replicas:-0}" -ge 1 ]]; then
      success "$want ready (${ready_replicas} replica)"
    else
      error "$want has no ready replicas"
    fi
  else
    warn "$want not found (may not be part of this k3s build)"
  fi
done

if kubectl get deployment -n kube-system traefik >/dev/null 2>&1; then
  warn "traefik is deployed — expected it to be disabled (reclaimable ~180 MiB)"
else
  success "traefik disabled (as designed)"
fi

# ═══════════════════════════════════════════════════════════════
# STEP 6: WORKLOAD HEALTH
# ═══════════════════════════════════════════════════════════════

section "Workload health"
bad_pods=$(kubectl get pods -A --no-headers 2>/dev/null \
  | awk '$4 !~ /Running|Completed/ {print $0}' | wc -l)
if [[ "$bad_pods" -eq 0 ]]; then
  success "no pods stuck in Pending/Error/CrashLoop"
else
  warn "$bad_pods pod(s) not Running/Completed:"
  kubectl get pods -A --no-headers 2>/dev/null \
    | awk '$4 !~ /Running|Completed/ {print "      " $0}'
fi

# ═══════════════════════════════════════════════════════════════
# COMPLETION
# ═══════════════════════════════════════════════════════════════

section "Result"
summary
_exit_status=$?
complete_msg "$APP_NAME completed"
exit "$_exit_status"
