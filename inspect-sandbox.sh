#!/usr/bin/env bash
# Inspect a dedicated agent's sandbox to find why the in-sandbox app-server
# never starts serving (supervisor "relay bridge failed" on 127.0.0.1:18790,
# worker DEPENDENCY_UNAVAILABLE — baseline observed 2026-12-04).
#
# Usage: ./inspect-sandbox.sh [tenant-namespace]
#   Tenant namespace defaults to the newest oce-* namespace; the sandbox lives
#   in the OpenShell-managed namespace openshell-<gateway>-<tenant>.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.local/state/openclaw-enterprise/rhoai/kubeconfig}"

TENANT="${1:-$(oc get namespaces -o name | grep -oE 'oce-[a-f0-9]+' | sort | tail -1)}"
# Newest managed namespace paired with this tenant.
MANAGED="$(oc get namespaces -o name | grep -oE "openshell-openshell-gateway-${TENANT}" | tail -1)"
SBX_POD="$(oc -n "$MANAGED" get pods -o name | grep -E '^pod/oc-' | head -1 | sed 's|pod/||')"
echo "tenant: $TENANT / managed: $MANAGED / sandbox: $SBX_POD"

echo "=== process tree (agent container) ==="
oc -n "$MANAGED" exec "$SBX_POD" -c agent -- ps -ef 2>/dev/null || \
  oc -n "$MANAGED" debug "$SBX_POD" -- ps -ef 2>/dev/null

NODE_PID="$(oc -n "$MANAGED" exec "$SBX_POD" -c agent -- sh -c \
  "ps -ef | grep 'node -e' | grep -v grep | awk '{print \$2}' | head -1" 2>/dev/null || true)"
if [ -n "$NODE_PID" ]; then
  echo "=== node entrypoint PID $NODE_PID: open sockets ==="
  oc -n "$MANAGED" exec "$SBX_POD" -c agent -- sh -c "ls -l /proc/$NODE_PID/fd 2>/dev/null | grep socket | wc -l; cat /proc/$NODE_PID/net/tcp 2>/dev/null | head -5"
  echo "=== node entrypoint: wchan/stack hint ==="
  oc -n "$MANAGED" exec "$SBX_POD" -c agent -- sh -c "cat /proc/$NODE_PID/wchan 2>/dev/null; echo; cat /proc/$NODE_PID/status 2>/dev/null | grep -E 'State|Threads'"
  echo "=== setup-code / envelope env presence (NATIVE_WORKER_ENTRYPOINT requires exactly one) ==="
  oc -n "$MANAGED" exec "$SBX_POD" -c agent -- sh -c \
    "env | grep -cE '^OPENCLAW_NODE_SETUP_(CODE|ENVELOPE)=' || echo 'NEITHER SET (entrypoint should have thrown)'"
  echo "=== node state dir (nodeStateCurrent gate) ==="
  oc -n "$MANAGED" exec "$SBX_POD" -c agent -- sh -c "ls -la \$OPENCLAW_NODE_STATE_DIR 2>/dev/null | head -10"
  echo "=== readiness endpoint ==="
  oc -n "$MANAGED" exec "$SBX_POD" -c agent -- sh -c "curl -s -m 3 localhost:18790/readyz 2>&1 | head -3" || true
else
  echo "NO node -e PROCESS FOUND in agent container — the harness entrypoint was never launched"
fi

echo "=== supervisor relay-bridge tail ==="
SUP_POD="$(oc -n "$MANAGED" get pods -o name | grep supervisor | head -1 | sed 's|pod/||')"
oc -n "$MANAGED" logs "$SUP_POD" --tail=10 2>/dev/null | grep -E "relay|NET:" | tail -6 || true
