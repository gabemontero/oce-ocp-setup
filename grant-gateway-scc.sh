#!/usr/bin/env bash
# Apply the "Admit the Agent Gateway" SCC grant that the Console does not apply.
#
# A dedicated Agent's gateway Deployment runs under the ServiceAccount
# gateway-<hash>. Without permission to use the oce-fixed-uid-1000 SCC, its
# ReplicaSet cannot create Pods:
#
#   Error creating: ... unable to validate against any security context
#   constraint ... .initContainers[0].runAsUser: Invalid value: 1000 ...
#
# The grant is a tenant-local Role + RoleBinding on that exact ServiceAccount
# name (NOT "gateway"). Idempotent: safe to re-run after Deploy or a new Agent.
#
# Usage: ./grant-gateway-scc.sh [tenant-namespace]
#   Tenant namespace defaults to the only namespace labeled openclaw.dev/namespace.
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.local/state/openclaw-enterprise/rhoai/kubeconfig}"

TENANT="${1:-}"
if [ -z "$TENANT" ]; then
  TENANT="$(oc get namespaces -l openclaw.dev/namespace -o json |
    jq -er '.items | if length == 1 then .[0].metadata.name
      else error("Select the intended Namespace explicitly") end')"
fi
SCC="oce-fixed-uid-1000"
oc get scc "$SCC" >/dev/null 2>&1 ||
  { echo "SCC $SCC not found; is the OCE chart installed?" >&2; exit 1; }

GW_DEPLOY="$(oc -n "$TENANT" get deployments -o name 2>/dev/null |
  grep -E '/gateway-[a-z0-9]+$' | head -1 | sed 's|deployment.apps/||')"
[ -n "$GW_DEPLOY" ] ||
  { echo "No gateway-<hash> Deployment in $TENANT yet; deploy the Agent first." >&2; exit 1; }
SA="$(oc -n "$TENANT" get deployment "$GW_DEPLOY" -o jsonpath='{.spec.template.spec.serviceAccountName}')"
echo "tenant: $TENANT / deployment: $GW_DEPLOY / serviceaccount: $SA"

oc -n "$TENANT" apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: $SCC
  namespace: $TENANT
rules:
  - apiGroups: ["security.openshift.io"]
    resources: ["securitycontextconstraints"]
    resourceNames: ["$SCC"]
    verbs: ["use"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $SCC
  namespace: $TENANT
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: $SCC
subjects:
  - kind: ServiceAccount
    name: $SA
    namespace: $TENANT
EOF

# A ReplicaSet that already failed admission retries on its own schedule; a
# rollout restart clears its backoff so the next Pod starts promptly.
if ! oc -n "$TENANT" get pods -l "app.kubernetes.io/name=$GW_DEPLOY" --no-headers 2>/dev/null |
  grep -q Running; then
  case "${RESTART_GATEWAY:-ask}" in
    1|yes|true) oc -n "$TENANT" rollout restart deployment/"$GW_DEPLOY" ;;
    0|no|false) : ;;
    *) echo "Gateway pods are not Running; run with RESTART_GATEWAY=1 to restart them now." >&2 ;;
  esac
fi
echo "SCC grant ready for $SA in $TENANT."
