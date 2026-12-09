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

# Each revision renders its own gateway-<hash> Deployment with its own
# ServiceAccount, so grant every one present: a revision-level gateway whose
# SA is missed fails admission with FailedCreate. Idempotent.
GW_DEPLOYS="$(oc -n "$TENANT" get deployments -o name 2>/dev/null |
  grep -E '/gateway-[a-z0-9]+$' | sed 's|deployment.apps/||')"
[ -n "$GW_DEPLOYS" ] ||
  { echo "No gateway-<hash> Deployment in $TENANT yet; deploy the Agent first." >&2; exit 1; }
SUBJECTS="["
for d in $GW_DEPLOYS; do
  sa="$(oc -n "$TENANT" get deployment "$d" -o jsonpath='{.spec.template.spec.serviceAccountName}')"
  echo "tenant: $TENANT / deployment: $d / serviceaccount: $sa"
  SUBJECTS="$SUBJECTS{\"kind\":\"ServiceAccount\",\"name\":\"$sa\",\"namespace\":\"$TENANT\"},"
done
SUBJECTS="${SUBJECTS%,}]"
SA="$(oc -n "$TENANT" get deployment "$(printf '%s\n' "$GW_DEPLOYS" | head -1)" -o jsonpath='{.spec.template.spec.serviceAccountName}')"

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

# Replace the single-subject RoleBinding with every gateway SA present.
oc -n "$TENANT" patch rolebinding "$SCC" --type=merge -p "{\"subjects\":$SUBJECTS}"

# A ReplicaSet that already failed admission retries on its own schedule; a
# rollout restart clears its backoff so the next Pod starts promptly.
for d in $GW_DEPLOYS; do
  if ! oc -n "$TENANT" get pods -l "app.kubernetes.io/name=$d" --no-headers 2>/dev/null |
    grep -q Running; then
    case "${RESTART_GATEWAY:-ask}" in
      1|yes|true) oc -n "$TENANT" rollout restart deployment/"$d" ;;
      0|no|false) : ;;
      *) echo "Gateway pods for $d are not Running; run with RESTART_GATEWAY=1 to restart them now." >&2 ;;
    esac
  fi
done
echo "SCC grant ready for $SA in $TENANT."
