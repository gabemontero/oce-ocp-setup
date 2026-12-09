#!/usr/bin/env bash
# ArgoCD-flow OCE deployment on an ephemeral OpenShift cluster.
#
# Automates the two-part flow:
#   1. The GitOps layer from this repository (scripts/bootstrap-argocd) —
#      Argo CD owns the operators, database, admission, openshell, and
#      routing stages, rendered from the fork commit pinned in
#      manifests/openshift/overlays/stage (pin with scripts/pin-fork).
#   2. The manual runbook from the fork (red-hat-data-services/
#      openclaw-enterprise deploy/rhoai/README.md): image resolution,
#      OpenShell gateway + Envoy Helm releases, SQL bootstrap, system
#      Secrets, the oce Helm release, Console Route, tenant grants, CLI,
#      first Agent, and Control UI.
#
# Usage:
#   ./install-oce-argocd.sh [--skip-bootstrap] [--skip-stages]
#
#   --skip-bootstrap   Argo CD + root Application already installed
#   --skip-stages      the five stage Applications are already Synced/Healthy
#
# Environment:
#   OCC_INPUT_DIRECTORY  private input dir (default
#                        ~/.local/state/openclaw-enterprise/rhoai)
#   OCE_SETUP_CHECKOUT   this repository (default: script location)
#   FORK_CHECKOUT        red-hat-data-services/openclaw-enterprise clone
#                        (default ~/go/src/github.com/openclaw/oce-rhds-fork)
#   OCE_CHECKOUT         openclaw-enterprise checkout for chart/CLI (default:
#                        the fork clone — resolve-images verifies the image
#                        commit against origin/main)
#   OCC_ADMIN_EMAIL      console admin email (default gmontero@redhat.com)
#
# Everything cluster-specific (kubeconfig, passwords, rendered inputs,
# Secrets) stays in OCC_INPUT_DIRECTORY, outside every checkout.
set -euo pipefail

export OCC_INPUT_DIRECTORY="${OCC_INPUT_DIRECTORY:-$HOME/.local/state/openclaw-enterprise/rhoai}"
export OCE_SETUP_CHECKOUT="${OCE_SETUP_CHECKOUT:-$(cd "$(dirname "$0")" && pwd -P)}"
export FORK_CHECKOUT="${FORK_CHECKOUT:-$HOME/go/src/github.com/openclaw/openclaw-enterprise}"
export OCE_CHECKOUT="${OCE_CHECKOUT:-$FORK_CHECKOUT}"
OCC_ADMIN_EMAIL="${OCC_ADMIN_EMAIL:-gmontero@redhat.com}"
SKIP_BOOTSTRAP=false
SKIP_STAGES=false
RUN_CLEAN=false
for arg in "$@"; do
  case "$arg" in
    --skip-bootstrap) SKIP_BOOTSTRAP=true ;;
    --skip-stages) SKIP_STAGES=true ;;
    --clean) RUN_CLEAN=true ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

umask 077
install -d -m 700 "$OCC_INPUT_DIRECTORY"
# Sanitize inherited TLS trust (old recipe finding #8): a sourced occ-env.sh
# exports SSL_CERT_FILE pointing at the cluster's router CA, which silently
# breaks every other TLS connection (resolve-images' quay.io fetch). The
# script sets trust explicitly where it needs the router CA.
unset SSL_CERT_FILE SSL_CERT_DIR

# --- Optional --clean: reset the OCC layer, then exit ----------------------------
# Scope: ONLY the OCC's own state — the helm release (with its surviving hooks
# and installation-secrets namespace) and the database (Argo recreates the
# PostgresCluster fresh). The GitOps layer (Argo, stages, operators), the Envoy
# controller, the OpenShell gateway, and the private input directory (passwords,
# bootstrap credentials — kept consistent for reruns) are deliberately left
# alone. Validated manually 2026-12-01 before being scripted.
if [ "$RUN_CLEAN" = true ]; then
  echo "=== Cleaning OCC state ==="
  if helm -n openclaw-system list -q 2>/dev/null | grep -qx oce; then
    helm -n openclaw-system uninstall oce --wait
  else
    echo "no oce release to remove"
  fi
  # Chart-created namespace survives uninstall; hooks do too.
  for ns in $(oc get namespaces -o name | grep -o 'oce-installation-secrets-[^ ]*' | sed 's|^namespace/||'); do
    oc delete namespace "$ns" --wait=false
  done
  oc -n openclaw-system delete job oce-initialization --ignore-not-found --wait=false
  oc -n openclaw-system delete pods -l app.kubernetes.io/component=initialization --ignore-not-found 2>/dev/null || true
  # Tenant namespaces carry openclaw.dev/namespace labels; bootstrap recreates
  # them on the fresh install.
  for ns in $(oc get namespaces -l openclaw.dev/namespace -o json | python3 -c '
import json,sys
for item in json.load(sys.stdin)["items"]:
    print(item["metadata"]["name"])'); do
    oc delete namespace "$ns" --wait=false
  done
  # Database reset: deleting the PostgresCluster clears all OCC rows; the Argo
  # database stage recreates it. Wait for the fresh primary so the install that
  # follows does not race a half-ready database.
  oc -n openclaw-postgres delete postgrescluster oce-postgres --ignore-not-found --wait=false
  echo "Waiting for Argo to recreate the PostgresCluster..."
  until oc -n openclaw-postgres get postgrescluster oce-postgres >/dev/null 2>&1; do sleep 15; done
  until oc -n openclaw-postgres get pods \
      -l postgres-operator.crunchydata.com/cluster=oce-postgres,postgres-operator.crunchydata.com/role=master \
      -o name 2>/dev/null | grep -q pod; do sleep 15; done
  oc -n openclaw-postgres wait --for=condition=Ready pod \
    -l postgres-operator.crunchydata.com/cluster=oce-postgres,postgres-operator.crunchydata.com/role=master \
    --timeout=8m
  echo "OCC state cleaned. Rerun the install (the input directory is preserved)."
  exit 0
fi

# --- 0. Private kubeconfig -----------------------------------------------------
oc config view --raw --minify --flatten > "$OCC_INPUT_DIRECTORY/kubeconfig"
export KUBECONFIG="$OCC_INPUT_DIRECTORY/kubeconfig"
oc whoami --show-server

# --- 1. Node labels (runbook step 1; singular oce-role=agent in this flow) ----
# Pick the first worker for control, the rest for agents. Use a label
# selector, not output columns: the -L column position shifts with the
# cluster's node labels.
mapfile -t WORKERS < <(oc get nodes -l node-role.kubernetes.io/worker -o name | sed 's|^node/||')
[ "${#WORKERS[@]}" -ge 2 ] || { echo "Need at least two workers." >&2; exit 1; }
oc label node "${WORKERS[0]}" oce-role=control --overwrite
for n in "${WORKERS[@]:1}"; do oc label node "$n" oce-role=agent --overwrite; done
oc get nodes -L oce-role

# --- 1b. Pre-warm the OLM unpack executor image --------------------------------
# Stage Subscriptions trigger OLM bundle-unpack Jobs whose executor image
# (catalog-operator --opmImage) is absent on cold nodes; pulling it on a fresh
# cluster can exceed the Job deadline (DeadlineExceeded), wedging the crunchy
# Subscription at "Waiting for the Subscription install plan" (see
# argocd-install-prerequisites.md, Known issues). Pull the image on every node
# first via a throwaway DaemonSet — pod pulls go through CRI-O and warm the
# node cache, which the unpack Job then hits. Best-effort: on timeout, continue
# (the job+subscription delete retry remains the backstop).
OPM_IMAGE="$(oc -n openshift-operator-lifecycle-manager get deployment catalog-operator -o json |
  python3 -c 'import json,sys
c = json.load(sys.stdin)["spec"]["template"]["spec"]["containers"][0]
print(next(a.split("=",1)[1] for a in c.get("args",[]) if a.startswith("--opmImage=")))')"
echo "Pre-warming OLM executor image on all nodes: $OPM_IMAGE"
cat <<EOF | oc apply -f - >/dev/null
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: oce-image-prewarm
  namespace: openshift-marketplace
spec:
  selector:
    matchLabels:
      app: oce-image-prewarm
  template:
    metadata:
      labels:
        app: oce-image-prewarm
    spec:
      tolerations:
        - operator: Exists
      containers:
        - name: prewarm
          image: "$OPM_IMAGE"
          imagePullPolicy: IfNotPresent
          command: ["/bin/bash", "-c", "sleep 600"]
EOF
PREWARM_OK=false
for i in $(seq 1 60); do
  DESIRED="$(oc -n openshift-marketplace get daemonset oce-image-prewarm -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null)"
  READY="$(oc -n openshift-marketplace get daemonset oce-image-prewarm -o jsonpath='{.status.numberReady}' 2>/dev/null)"
  if [ -n "$DESIRED" ] && [ "$DESIRED" != "0" ] && [ "$DESIRED" = "$READY" ]; then
    PREWARM_OK=true; break
  fi
  [ $((i % 6)) -eq 0 ] && echo "[prewarm $i] desired=$DESIRED ready=$READY"
  sleep 20
done
oc -n openshift-marketplace delete daemonset oce-image-prewarm --wait=false >/dev/null 2>&1
if [ "$PREWARM_OK" = true ]; then
  echo "Executor image cached on all nodes."
else
  echo "Pre-warm did not complete on all nodes; continuing (retry remedy remains available)." >&2
fi

# --- 2. GitOps bootstrap: Argo CD + root Application ---------------------------
if [ "$SKIP_BOOTSTRAP" = false ]; then
  cd "$OCE_SETUP_CHECKOUT"
  oc kustomize gitops/bootstrap >/dev/null
  oc kustomize gitops/clusters/stage/apps >/dev/null
  python3 -m unittest discover -s tests >/dev/null
  scripts/bootstrap-argocd --env stage
  cd - >/dev/null
fi

# --- 3. Wait for the five stage Applications: Synced/Healthy -------------------
if [ "$SKIP_STAGES" = false ]; then
  # Wait for the four stages that CAN be healthy before the Envoy controller
  # exists. oce-routing stays Progressing ("GatewayClass waiting for
  # controller") until this script's Envoy step installs the controller —
  # requiring it here deadlocks the run (first full no-flags run,
  # 2026-12-02). The Envoy step below verifies routing goes green instead.
  echo "Waiting for operators, database, admission, openshell stages..."
  for i in $(seq 1 120); do
    STATE="$(oc -n openshift-gitops get applications -o json 2>/dev/null | python3 -c '
import json,sys
try:
    apps = json.load(sys.stdin)["items"]
    stages = [a for a in apps if a["metadata"]["name"] not in ("oce-stage-root", "oce-routing")]
    ok = (len(stages) == 4 and all(
        a["status"]["sync"]["status"] == "Synced" and
        a["status"]["health"]["status"] == "Healthy" for a in stages))
    print("ready" if ok else "%d/4" % len(stages))
except Exception:
    print("0/4")')"
    [ "$STATE" = "ready" ] && break
    [ $((i % 10)) -eq 0 ] && echo "[$i] $STATE"
    sleep 30
  done
  [ "$STATE" = "ready" ] || { oc -n openshift-gitops get applications; echo "Stages did not reach Synced/Healthy." >&2; exit 1; }
  oc -n openshift-gitops get applications
fi

# --- 4. Envoy Gateway controller (manual; unblocks the routing stage) ----------
# Argo applies the GatewayClass and RBAC, but the controller itself is a
# manual Helm release per the GitOps ownership table. Charts are digest-
# pinned per the fork runbook; only Envoy's CRDs are installed (OpenShift's
# managed Gateway API bundle stays untouched).
export ENVOY_CHARTS="$OCC_INPUT_DIRECTORY/envoy-charts"
install -d -m 700 "$ENVOY_CHARTS"
helm pull oci://docker.io/envoyproxy/gateway-crds-helm --version v1.7.5 \
  --destination "$ENVOY_CHARTS" >"$ENVOY_CHARTS/gateway-crds.pull" 2>&1
grep -q "sha256:f952368c9543948a9637178ddf37d0f90fda2560e4e0f54b3489b700a7b817fd" "$ENVOY_CHARTS/gateway-crds.pull"
helm pull oci://docker.io/envoyproxy/gateway-helm --version v1.7.5 \
  --destination "$ENVOY_CHARTS" >"$ENVOY_CHARTS/gateway.pull" 2>&1
grep -q "sha256:94a3efa254e19731a0e8093f563221c98f34d102b8fcfaf5cc37dd2f3e52739d" "$ENVOY_CHARTS/gateway.pull"
oc create namespace envoy-gateway-system --dry-run=client -o yaml | oc apply -f -
oc apply -f "$FORK_CHECKOUT/deploy/rhoai/manifests/openshift/base/routing/envoy-controller-scc-rbac.yaml"
helm template eg-crds "$ENVOY_CHARTS/gateway-crds-helm-v1.7.5.tgz" \
  --set crds.gatewayAPI.enabled=false \
  --set crds.envoyGateway.enabled=true \
  > "$OCC_INPUT_DIRECTORY/envoy-gateway-crds.yaml"
oc apply --server-side -f "$OCC_INPUT_DIRECTORY/envoy-gateway-crds.yaml" >/dev/null
helm upgrade --install eg "$ENVOY_CHARTS/gateway-helm-v1.7.5.tgz" \
  -n envoy-gateway-system --skip-crds --wait --timeout 7m >/dev/null
until [ "$(oc get gatewayclass eg -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)" = "True" ]; do
  sleep 10
done
echo "GatewayClass accepted; routing stage unblocked."

# --- 5. Resolve the published OCE images ---------------------------------------
# PATH fix (old recipe finding #2): a hand-installed jq 1.6 in /usr/local/bin
# breaks resolve-images' $label jq variables; the system jq is 1.8.
export PATH="/usr/bin:$PATH"
cd "$FORK_CHECKOUT"
deploy/rhoai/scripts/resolve-images
source "$OCC_INPUT_DIRECTORY/images.env"
# Opt-in override for a locally built controller (for example a fork fix
# awaiting upstream). prepare-inputs consumes the exported CONTROLLER_IMAGE,
# so this must be set before that stage runs. A locally built image carries no
# io.openshell.harness.version label that resolve-images would verify, which is
# why the published digests stay the default.
if [ -n "${CONTROLLER_IMAGE_OVERRIDE:-}" ]; then
  [[ "$CONTROLLER_IMAGE_OVERRIDE" =~ @sha256:[a-f0-9]{64}$ ]] ||
    { echo "CONTROLLER_IMAGE_OVERRIDE must be an immutable @sha256 digest." >&2; exit 1; }
  export CONTROLLER_IMAGE="$CONTROLLER_IMAGE_OVERRIDE"
  echo "Controller image override: $CONTROLLER_IMAGE"
fi
# Symmetric runtime override for a locally built runtime (for example a
# carried OpenClaw pin). Keep controller and runtime from the SAME build so
# their OpenClaw provenance matches; mixing makes the gateway unready.
if [ -n "${RUNTIME_IMAGE_OVERRIDE:-}" ]; then
  [[ "$RUNTIME_IMAGE_OVERRIDE" =~ @sha256:[a-f0-9]{64}$ ]] ||
    { echo "RUNTIME_IMAGE_OVERRIDE must be an immutable @sha256 digest." >&2; exit 1; }
  export RUNTIME_IMAGE="$RUNTIME_IMAGE_OVERRIDE"
  echo "Runtime image override: $RUNTIME_IMAGE"
fi
echo "CONTROLLER_IMAGE=$CONTROLLER_IMAGE"
echo "RUNTIME_IMAGE=$RUNTIME_IMAGE"

# --- 6. OpenShell gateway Helm release (manual per the ownership table) --------
cd "$FORK_CHECKOUT"
# Managed workspace mode is qualified only against agent-sandbox v1.0.3
# (fork deploy/rhoai/README.md: do not pair managed mode with an older
# controller).
curl -fsL https://github.com/kubernetes-sigs/agent-sandbox/releases/download/v1.0.3/sandbox.yaml \
  -o "$OCC_INPUT_DIRECTORY/agent-sandbox-v1.0.3.yaml"
printf '%s  %s\n' 725fafdabe6aac202a89dc57f1cfe0e2e92f3164c8c2bd343fffca52f7039d96 \
  "$OCC_INPUT_DIRECTORY/agent-sandbox-v1.0.3.yaml" | sha256sum -c
oc apply -f "$OCC_INPUT_DIRECTORY/agent-sandbox-v1.0.3.yaml" >/dev/null
oc -n agent-sandbox-system rollout status deployment/agent-sandbox-controller --timeout=5m
# The 0.1.11 chart is packaged from the pinned midstream commit (the rhaiv
# line carries chart changes absent from the upstream chart).
export OPENSHELL_CHART_COMMIT=c1f9051ee4cd026dde789db72a2da843db7f58f9
rm -f "$OCC_INPUT_DIRECTORY/openshell-charts/openshell-0.1.11.tgz"
# codeload DNS flakes transiently (observed 2026-12-07); retry so the run
# self-heals instead of exiting mid-stage.
curl -fL --retry 5 --retry-delay 5 --retry-all-errors \
  "https://github.com/opendatahub-io/openshell/archive/${OPENSHELL_CHART_COMMIT}.tar.gz" \
  -o "$OCC_INPUT_DIRECTORY/openshell-${OPENSHELL_CHART_COMMIT}.tar.gz"
printf '%s  %s\n' 92374b0a0c6bfbe05b9ccda2313fd346925c99873841be7a9753fc2a67674c01 \
  "$OCC_INPUT_DIRECTORY/openshell-${OPENSHELL_CHART_COMMIT}.tar.gz" | sha256sum -c
tar -xzf "$OCC_INPUT_DIRECTORY/openshell-${OPENSHELL_CHART_COMMIT}.tar.gz" \
  -C "$OCC_INPUT_DIRECTORY" "openshell-${OPENSHELL_CHART_COMMIT}/deploy/helm/openshell"
sed -i 's/^version: 0.0.0/version: 0.1.11/; s/^appVersion: "0.0.0"/appVersion: "0.1.11"/' \
  "$OCC_INPUT_DIRECTORY/openshell-${OPENSHELL_CHART_COMMIT}/deploy/helm/openshell/Chart.yaml"
yq -e '.version == "0.1.11" and .appVersion == "0.1.11"' \
  "$OCC_INPUT_DIRECTORY/openshell-${OPENSHELL_CHART_COMMIT}/deploy/helm/openshell/Chart.yaml" >/dev/null
helm package "$OCC_INPUT_DIRECTORY/openshell-${OPENSHELL_CHART_COMMIT}/deploy/helm/openshell" \
  --destination "$OCC_INPUT_DIRECTORY/openshell-charts" >/dev/null
# Managed workspace mode (fork 475679ed5, 2026-12-01): OpenShell creates and
# owns workspace namespaces; no workspace chart is rendered or merged, and the
# workspace-writer ClusterRole and its tenant grant are gone. The gateway
# values (applied below from the fork) select workspaceMode: managed.
oc create namespace openshell-system --dry-run=client -o yaml | oc apply -f -
oc apply -f deploy/rhoai/manifests/openshift/base/openshell/openshell-gateway-network-policy.yaml
oc apply -f deploy/rhoai/manifests/openshift/base/openshell/control-plane-openshell-egress.yaml
# Managed-mode supervisors (in openshell.ai/sandbox-workspace namespaces) must
# fetch startup configuration from the gateway on 8080, but the Argo-owned
# openshell-gateway-ingress policy (rendered from the pinned fork base) admits
# supervisors only from operator-mode labeled namespaces — and Argo's selfHeal
# reverts any manual patch to it (observed 2026-12-04). Apply a separate
# ADDITIVE policy Argo does not own; NetworkPolicies union, so this admits
# managed supervisors alongside the Argo-owned policy.
cat <<'EOF2' | oc apply -f - >/dev/null
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: openshell-gateway-managed-supervisor-ingress
  namespace: openshell-system
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: openshell-gateway
      app.kubernetes.io/name: openshell
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchExpressions:
              - key: openshell.ai/sandbox-workspace
                operator: Exists
          podSelector:
            matchLabels:
              openshell.ai/boundary-role: supervisor
      ports:
        - protocol: TCP
          port: 8080
EOF2
helm upgrade --install openshell-gateway \
  "$OCC_INPUT_DIRECTORY/openshell-charts/openshell-0.1.11.tgz" \
  --namespace openshell-system \
  -f deploy/rhoai/manifests/openshift/openshell-gateway-values.yaml \
  --wait --timeout 7m >/dev/null
oc -n openshell-system rollout status statefulset/openshell-gateway --timeout=3m

# --- 7. prepare-inputs, SQL bootstrap, secrets ----------------------------------
export OCC_ADMIN_EMAIL OCC_CLUSTER_APPS_DOMAIN OCC_CONSOLE_HOST
OCC_CLUSTER_APPS_DOMAIN="$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
OCC_CONSOLE_HOST="${OCC_CONSOLE_HOST:-occ.$OCC_CLUSTER_APPS_DOMAIN}"
install -m 600 deploy/rhoai/manifests/openshift/base/control-plane/console-route.yaml \
  "$OCC_INPUT_DIRECTORY/console-route.yaml"
yq -i '.spec.host = strenv(OCC_CONSOLE_HOST) |
  .spec.tls.termination = "edge" |
  .spec.tls.insecureEdgeTerminationPolicy = "Redirect"' \
  "$OCC_INPUT_DIRECTORY/console-route.yaml"
deploy/rhoai/scripts/prepare-inputs
oc apply -f "$OCC_INPUT_DIRECTORY/control-plane-postgres-egress.yaml"
oc apply -f "$OCC_INPUT_DIRECTORY/control-plane-kube-api-egress.yaml"
# Bootstrap credentials (generated once, kept; the chart reads them from the
# occ-bootstrap-credentials Secret — no PVC prep pod in this flow).
if [ ! -e "$OCC_INPUT_DIRECTORY/initial-admin-service-key.json" ]; then
python3 - "$OCC_INPUT_DIRECTORY" <<'PY'
import json, secrets, sys
from pathlib import Path
root = Path(sys.argv[1])
key = 'occ_' + secrets.token_urlsafe(32)
for name, value in (
    ('initial-admin-password', secrets.token_hex(24)),
    ('initial-admin-service-key', key),
    ('initial-admin-service-key.json', json.dumps({'data': {'key': key}})),
):
    with (root / name).open('x') as output:
        output.write(value)
PY
fi
yq -e '.bootstrap.credentials.secretName == "occ-bootstrap-credentials"' \
  "$OCC_INPUT_DIRECTORY/values.yaml" >/dev/null
oc -n openclaw-system create secret generic occ-bootstrap-credentials \
  --from-file=admin-password="$OCC_INPUT_DIRECTORY/initial-admin-password" \
  --from-file=admin-service-key="$OCC_INPUT_DIRECTORY/initial-admin-service-key" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
# SQL bootstrap (kept passwords on rerun; drop roles/database first if a
# previous partial run created them — the upstream SQL is not idempotent)
[ -e "$OCC_INPUT_DIRECTORY/occ-migrator-password" ] || openssl rand -hex 24 > "$OCC_INPUT_DIRECTORY/occ-migrator-password"
[ -e "$OCC_INPUT_DIRECTORY/occ-application-password" ] || openssl rand -hex 24 > "$OCC_INPUT_DIRECTORY/occ-application-password"
[ -e "$OCC_INPUT_DIRECTORY/occ-auth-secret" ] || openssl rand -hex 32 > "$OCC_INPUT_DIRECTORY/occ-auth-secret"
POSTGRES_POD="$(oc -n openclaw-postgres get pods \
  -l postgres-operator.crunchydata.com/cluster=oce-postgres,postgres-operator.crunchydata.com/role=master \
  -o jsonpath='{.items[0].metadata.name}')"
(
  printf "\\set migrator_password '%s'\n" "$(cat "$OCC_INPUT_DIRECTORY/occ-migrator-password")"
  printf "\\set application_password '%s'\n" "$(cat "$OCC_INPUT_DIRECTORY/occ-application-password")"
  # Idempotent variant of deploy/rhoai/manifests/openshift/postgres-bootstrap.sql
  # (the fork's plain CREATE ROLE/DATABASE/SCHEMA fails on any rerun against a
  # database a previous partial run already prepared — old recipe finding,
  # validated live 2026-11-17). psql \gexec executes each generated CREATE
  # only where the guard row exists; passwords are hex, so quote-wrapping is
  # safe. GRANT/REVOKE are naturally idempotent. Comments inside the SQL
  # block use SQL '--' syntax.
  cat <<'SQL'
-- Idempotent bootstrap: guarded CREATEs via \gexec (see script comments).
SELECT 'CREATE ROLE occ_migrator LOGIN PASSWORD ''' || :'migrator_password' || '''
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'occ_migrator') \gexec
SELECT 'CREATE ROLE occ_app LOGIN PASSWORD ''' || :'application_password' || '''
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'occ_app') \gexec
SELECT 'CREATE DATABASE openclaw_enterprise OWNER occ_migrator'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'openclaw_enterprise') \gexec
REVOKE ALL ON DATABASE openclaw_enterprise FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE openclaw_enterprise TO occ_migrator, occ_app;
\connect openclaw_enterprise
SELECT 'CREATE SCHEMA occ AUTHORIZATION occ_migrator'
WHERE NOT EXISTS (SELECT FROM information_schema.schemata WHERE schema_name = 'occ') \gexec
SELECT 'CREATE SCHEMA drizzle AUTHORIZATION occ_migrator'
WHERE NOT EXISTS (SELECT FROM information_schema.schemata WHERE schema_name = 'drizzle') \gexec
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SQL
) | oc -n openclaw-postgres exec -i "$POSTGRES_POD" -c database -- \
  psql -U postgres -d postgres -X -v ON_ERROR_STOP=1 -f - >/dev/null
oc -n openclaw-postgres get secret oce-postgres-cluster-cert \
  -o jsonpath='{.data.ca\.crt}' | base64 --decode > "$OCC_INPUT_DIRECTORY/occ-database-ca.pem"
python3 - "$OCC_INPUT_DIRECTORY" <<'PY'
from pathlib import Path
from urllib.parse import quote
import sys
root = Path(sys.argv[1])
for role, password_file, output_file in (
    ('occ_migrator', 'occ-migrator-password', 'occ-migration-url'),
    ('occ_app', 'occ-application-password', 'occ-application-url'),
):
    password = quote((root / password_file).read_text().strip(), safe='')
    authority = role + ':' + password + '@oce-postgres-primary.openclaw-postgres.svc:5432'
    url = 'postgresql://' + authority + '/openclaw_enterprise?sslmode=verify-full&sslrootcert=/etc/openclaw/database-ca/ca.pem'
    (root / output_file).write_text(url)
PY
# Merge the OpenShell fragment into the Installation. Managed workspace mode
# (fork 475679ed5): the fragment carries integrationMode: service and an empty
# gateway config — no workspace chart render, no operatorWorkspaceResources
# merge, no four-resource validation (all removed with the mode switch).
# A RETAINED installation.yaml from an operator-mode run still carries the
# old gateway keys, and yq's deep merge keeps them (an empty {} override
# deletes nothing) — the controller then refuses the contradictory mix
# ("service integration requires ... no operator namespace resources").
# Delete the operator-mode keys before merging.
yq -i 'del(.drivers.sandbox.configuration.gateway) |
  del(.drivers.sandbox.configuration.sandboxNamePrefix) |
  del(.drivers.sandbox.configuration.integrationMode)' \
  "$OCC_INPUT_DIRECTORY/installation.yaml"
export OPEN_SHELL_FRAGMENT=deploy/rhoai/manifests/openshift/openshell-installation-fragment.yaml
yq -i '. *= load(strenv(OPEN_SHELL_FRAGMENT))' "$OCC_INPUT_DIRECTORY/installation.yaml"
export OPENSHELL_SERVICE_IP="$(oc -n openshell-system get service openshell-gateway -o jsonpath='{.spec.clusterIP}')"
yq -i '.drivers.compute.configuration.network.providerHarness.address = strenv(OPENSHELL_SERVICE_IP)' \
  "$OCC_INPUT_DIRECTORY/installation.yaml"
# Dedicated OpenClaw prerequisites (2026-12-02 console findings): the fork's
# fragment is Codex-only, so dedicated OpenClaw agents need two additions —
# (1) userNamespaces: false in the sandbox driver config, and (2) a ceiling
# entry for the node binary the OpenClaw preset prescribes
# (model-credential-presets.ts defaultBinary). The Console's own errors name
# both. Harmless for Codex-only deployments; both edits live in the
# Installation only (validated before the startup Secret is created).
yq -i '.drivers.sandbox.configuration.kubernetes.userNamespaces = false |
  .sandboxNetworkPolicyCeiling = ((.sandboxNetworkPolicyCeiling // []) + [{
    "id": "openclaw-model-egress",
    "binary": "/usr/local/bin/node",
    "host": "api.openai.com",
    "ports": [{"from": 443, "to": 443}]
  }])' \
  "$OCC_INPUT_DIRECTORY/installation.yaml"
yq -e '.drivers.sandbox.configuration.kubernetes.userNamespaces == false and
  (.sandboxNetworkPolicyCeiling | map(.id) | contains(["openclaw-model-egress"]))' \
  "$OCC_INPUT_DIRECTORY/installation.yaml" >/dev/null
# Credential Proxy selection (410ad07cc4): staged credential delivery needs
# drivers.credential_proxy. Without it every model-Source deployment fails with
# "The selected Sandbox and Credential Proxy have no qualified staged
# credential enforcement." The bundled OpenShell proxy shares the Sandbox ID;
# the pre-upgrade installation-check hook validates this selection.
export SANDBOX_DRIVER_ID
SANDBOX_DRIVER_ID="$(yq -r '.drivers.sandbox.id' "$OCC_INPUT_DIRECTORY/installation.yaml")"
[ -n "$SANDBOX_DRIVER_ID" ] && [ "$SANDBOX_DRIVER_ID" != "null" ] ||
  { echo "Installation has no drivers.sandbox.id after the fragment merge." >&2; exit 1; }
yq -i '.drivers.credential_proxy = {"id": strenv(SANDBOX_DRIVER_ID), "implementation": "openshell"}' \
  "$OCC_INPUT_DIRECTORY/installation.yaml"
yq -e '.drivers.credential_proxy.id == strenv(SANDBOX_DRIVER_ID) and
  .drivers.credential_proxy.implementation == "openshell"' \
  "$OCC_INPUT_DIRECTORY/installation.yaml" >/dev/null
# Old recipe finding #6: validate-installation and build-occ import workspace
# modules — a fresh fork checkout without pnpm install fails mid-run with a
# confusing ERR_MODULE_NOT_FOUND. Fail fast with the remedy instead.
if [ ! -d "$FORK_CHECKOUT/node_modules" ]; then
  echo "Fork checkout is missing node_modules (old recipe finding #6)." >&2
  echo "Run: cd $FORK_CHECKOUT && pnpm install --frozen-lockfile" >&2
  exit 1
fi
deploy/rhoai/scripts/validate-installation "$OCC_INPUT_DIRECTORY/installation.yaml" >/dev/null
# NOTE: the openshell-sandbox RuntimeClass is owned by the Argo oce-openshell
# stage (it is in the pinned Kustomize base); applying it manually stamps a
# kubectl last-applied annotation that Argo reports as drift (observed
# 2026-12-01). The workspace-writer ClusterRole no longer exists in managed
# workspace mode (removed with the fork's 475679ed5 mode switch); the pinned
# Argo stage still renders the old copy harmlessly. Do not apply either here.

# --- 8. The oce Helm release -----------------------------------------------------
for spec in \
  "occ-installation-startup installation.yaml=$OCC_INPUT_DIRECTORY/installation.yaml" \
  "occ-database application-url=$OCC_INPUT_DIRECTORY/occ-application-url migration-url=$OCC_INPUT_DIRECTORY/occ-migration-url" \
  "occ-database-ca ca.pem=$OCC_INPUT_DIRECTORY/occ-database-ca.pem" \
  "occ-auth secret=$OCC_INPUT_DIRECTORY/occ-auth-secret"; do
  set -- $spec; name=$1; shift
  ARGS=(); for kv in "$@"; do ARGS+=(--from-file="$kv"); done
  oc -n openclaw-system create secret generic "$name" "${ARGS[@]}" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
done
yq -i '.worker.maxAttempts = 30 | .worker.leaseDurationMs = 30000' "$OCC_INPUT_DIRECTORY/values.yaml"
# The initialization Job is a helm hook, but `helm template` renders it into
# the dry-run apply below — and a Job left on the cluster by a previous
# install/upgrade (completed or failed) makes that server-side dry-run try to
# PATCH it, which Kubernetes rejects (spec.template is immutable). Delete it
# unconditionally BEFORE the dry-run; helm's before-hook-creation policy
# recreates it on every install/upgrade (observed 2026-12-07).
oc -n openclaw-system delete job oce-initialization --ignore-not-found --wait=false
for i in $(seq 1 20); do
  oc -n openclaw-system get job oce-initialization >/dev/null 2>&1 || break
  sleep 3
done
helm template oce "$FORK_CHECKOUT/deploy/helm/openclaw-enterprise" \
  --namespace openclaw-system -f "$OCC_INPUT_DIRECTORY/values.yaml" \
  > "$OCC_INPUT_DIRECTORY/oce-rendered.yaml"
# First-install dry-run: the chart's oce-installation-secrets-* namespace does
# not exist until helm creates it, so tolerate those objects in dry-run.
yq eval-all 'select(.metadata.namespace == null)' "$OCC_INPUT_DIRECTORY/oce-rendered.yaml" \
  | oc -n openclaw-system apply --dry-run=server -f - >/dev/null
# (The initialization Job cleanup moved above the helm template dry-run: the
# dry-run itself patches the rendered hook Job and fails on the immutable
# template whenever a previous run left the Job on the cluster.)
# Bootstrap starts reconciling the default Namespace the moment the worker
# comes up DURING the helm install, and the f0fbcba55 runtime's convergence
# budget is ~28 seconds (observed 2026-12-03: work items go permanent ~28s
# after creation, with grants landing one second late twice in a row). Start
# the grant loop BEFORE the helm install: it polls for the labeled tenant
# namespace (which does not exist yet), extracts the OCC Namespace ID, then
# applies the grants — so grants land within seconds of the namespace
# appearing instead of after the helm --wait duration.
rm -f "$OCC_INPUT_DIRECTORY/grants.done"
(
  for i in $(seq 1 300); do
    NS_ID="$(oc get namespaces -l openclaw.dev/namespace -o json 2>/dev/null |
      jq -er '.items | if length == 1 then .[0].metadata.labels["openclaw.dev/namespace"] else empty end' 2>/dev/null)" && break
    sleep 2
  done
  [ -n "${NS_ID:-}" ] || exit 1
  export OCC_NAMESPACE="$NS_ID"
  deploy/rhoai/scripts/grant-tenant-access
) > "$OCC_INPUT_DIRECTORY/grants.log" 2>&1 && touch "$OCC_INPUT_DIRECTORY/grants.done" &
helm upgrade --install oce "$FORK_CHECKOUT/deploy/helm/openclaw-enterprise" \
  --namespace openclaw-system -f "$OCC_INPUT_DIRECTORY/values.yaml" \
  --wait --timeout 7m >/dev/null
oc -n openclaw-system get pods

# --- 9. Console Route and tenant grants ------------------------------------------
oc apply -f "$OCC_INPUT_DIRECTORY/console-route.yaml"
# The cluster's default ingress certificate is self-signed (old finding #7):
# capture the router chain for curl/CLI verification. Capture-and-VERIFY in a
# retry loop: right after Route admission the hostname can briefly resolve to
# a stale cached record (a recycled AWS ELB serving an unrelated certificate),
# which self-heals as DNS settles — a single early capture then fails every
# healthz check forever (observed 2026-12-02: a 3-cert capture vs the real
# 2-cert chain). Re-capture until the captured chain actually verifies.
for i in $(seq 1 60); do
  openssl s_client -connect "$OCC_CONSOLE_HOST":443 -servername "$OCC_CONSOLE_HOST" -showcerts </dev/null 2>/dev/null |
    awk '/BEGIN CERT/,/END CERT/' > "$HOME/openshift-test-router-ca.pem"
  chmod 600 "$HOME/openshift-test-router-ca.pem"
  curl -fs --silent --cacert "$HOME/openshift-test-router-ca.pem" \
    "https://$OCC_CONSOLE_HOST/healthz" >/dev/null 2>&1 && break
  [ $((i % 6)) -eq 0 ] && echo "[console $i] waiting for stable router certificate"
  sleep 10
done
curl -fs --silent --cacert "$HOME/openshift-test-router-ca.pem" \
  "https://$OCC_CONSOLE_HOST/healthz" >/dev/null || { echo "Console never became reachable with a verifiable chain." >&2; exit 1; }
# Wait for the background grant loop to finish (15-minute convergence window).
for i in $(seq 1 90); do
  [ -e "$OCC_INPUT_DIRECTORY/grants.done" ] && break
  [ $((i % 12)) -eq 0 ] && echo "[grants $i] still waiting (see grants.log)"
  sleep 10
done
[ -e "$OCC_INPUT_DIRECTORY/grants.done" ] || { cat "$OCC_INPUT_DIRECTORY/grants.log"; echo "Tenant grants did not complete." >&2; exit 1; }
tail -1 "$OCC_INPUT_DIRECTORY/grants.log"

# --- 10. CLI and verification -----------------------------------------------------
export NVM_DIR="$HOME/.nvm"; . "$NVM_DIR/nvm.sh"; nvm use 24 >/dev/null
export OCC_URL="https://$OCC_CONSOLE_HOST"
export OCC_SERVICE_KEY_FILE="$OCC_INPUT_DIRECTORY/initial-admin-service-key.json"
export SSL_CERT_FILE="$HOME/openshift-test-router-ca.pem"
deploy/rhoai/scripts/build-occ >/dev/null
deploy/rhoai/bin/occ installation get
deploy/rhoai/bin/occ namespace list

# --- 11. Private Agent routing (required for ANY dedicated Agent) ------------------
# The console refuses dedicated agents without gatewayRouting ("Dedicated
# Agents need gatewayRouting in this Installation's Kubernetes Compute
# configuration"), and the fork runbook orders this after OCC install and
# before the first Agent. Validated live 2026-11-30 and 2026-12-02.
cd "$FORK_CHECKOUT"
export PATH="/usr/bin:$PATH"   # jq 1.8 for the $label patch below
test -e "$OCC_INPUT_DIRECTORY/gateway-api-key" || \
  (umask 077; python3 -c 'import secrets; print(secrets.token_hex(32), end="")' \
    > "$OCC_INPUT_DIRECTORY/gateway-api-key")
oc -n openclaw-system create secret generic occ-private-gateway-key \
  --from-file=occ="$OCC_INPUT_DIRECTORY/gateway-api-key" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
export CLUSTER_DNS_DOMAIN="$(oc -n openclaw-system exec deployment/openclaw-enterprise-api -- \
  cat /etc/resolv.conf | awk '/^search / { for (i = 2; i <= NF; i++) if ($i ~ /^svc[.]/) { sub(/^svc[.]/, "", $i); print $i; exit } }')"
export ENVOY_SERVICE="occ-gateway-$(printf '%s' 'openclaw-system/oce-agent-gateways' | sha256sum | cut -c1-12)"
export PRIVATE_GATEWAY_HOST="$ENVOY_SERVICE.envoy-gateway-system.svc.$CLUSTER_DNS_DOMAIN"
yq -i '.gatewayRouting.enabled = true |
  .gatewayRouting.gatewayClassName = "eg" |
  # Renamed upstream (410ad07cc4 batch): gatewayRouting.apiKeySecretName is
  # obsolete; the chart now requires gatewayRouting.private.apiKeySecretName.
  .gatewayRouting.private.apiKeySecretName = "occ-private-gateway-key" |
  .gatewayRouting.private.hostname = strenv(PRIVATE_GATEWAY_HOST)' \
  "$OCC_INPUT_DIRECTORY/values.yaml"
# Patch the Installation BEFORE the routing helm upgrade: the new controller's
# pre-upgrade installation-check Job (410ad07cc4) validates the Installation
# Secret on the cluster, and with gatewayRouting.enabled=true it REFUSES an
# explicit network.gatewayClients ("Gateway routing derives the Envoy gateway
# client peer"). The old order (upgrade first, patch after) fails the hook.
export POD_NETWORK_CIDR="$(oc get network.config.openshift.io cluster \
  -o jsonpath='{.spec.clusterNetwork[0].cidr}')"
# 410ad07cc4: gatewayRouting must NOT appear in the Installation at all
# (CHART_LISTENER_MISMATCH — "Configure gatewayRouting in Helm, including
# when disabled"). Only the network cleanup and proxy CIDRs belong here.
yq -i 'del(.drivers.compute.configuration.gatewayRouting) |
  del(.drivers.compute.configuration.network.gatewayClients) |
  .drivers.compute.configuration.network.gatewayTrustedProxyCidrs = [strenv(POD_NETWORK_CIDR)]' \
  "$OCC_INPUT_DIRECTORY/installation.yaml"
# No standalone validate-installation here: the tool composes the Installation
# without the chart's OCC_CHART_GATEWAY_ROUTING env, so with routing enabled
# it wrongly demands network.gatewayClients (410ad07cc4 derives the client
# peer from chart routing instead). The pre-upgrade installation-check hook is
# the authoritative validation for this state.
oc -n openclaw-system create secret generic occ-installation-startup \
  --from-file=installation.yaml="$OCC_INPUT_DIRECTORY/installation.yaml" \
  --dry-run=client -o json | jq '{data:.data}' | \
  oc -n openclaw-system patch secret occ-installation-startup --type=merge --patch-file=/dev/stdin
# A hook job left Failed by an aborted upgrade blocks the next one: helm tries
# to patch it and Kubernetes rejects the immutable template. Delete it first;
# the hook's before-hook-creation policy recreates it (observed 2026-12-07).
oc -n openclaw-system delete job oce-initialization --ignore-not-found >/dev/null 2>&1
helm upgrade --install oce "$FORK_CHECKOUT/deploy/helm/openclaw-enterprise" \
  --namespace openclaw-system -f "$OCC_INPUT_DIRECTORY/values.yaml" \
  --wait --timeout 7m >/dev/null
export ENVOY_DEPLOY="$(oc -n envoy-gateway-system get deployments \
  -l gateway.envoyproxy.io/owning-gateway-namespace=openclaw-system,gateway.envoyproxy.io/owning-gateway-name=oce-agent-gateways \
  -o jsonpath='{.items[0].metadata.name}')"
export ENVOY_SA="$(oc -n envoy-gateway-system get deployment "$ENVOY_DEPLOY" \
  -o jsonpath='{.spec.template.spec.serviceAccountName}')"
oc -n envoy-gateway-system create rolebinding eg-private-dataplane-nonroot \
  --role=eg-nonroot-v2 --serviceaccount="envoy-gateway-system:$ENVOY_SA" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
oc -n envoy-gateway-system rollout status deployment/"$ENVOY_DEPLOY" --timeout=3m
oc -n openclaw-system rollout restart deployment/openclaw-enterprise-api deployment/openclaw-enterprise-worker
oc -n openclaw-system rollout status deployment/openclaw-enterprise-api --timeout=4m
oc -n openclaw-system rollout status deployment/openclaw-enterprise-worker --timeout=4m
# Tenant namespace attachment (label + ingress policy), with ownership checks
export NAMESPACE_ID
NAMESPACE_ID="$(oc get namespaces -l openclaw.dev/namespace -o json |
  jq -er '.items | if length == 1 then .[0].metadata.labels["openclaw.dev/namespace"]
    else error("Select the intended Namespace explicitly") end')"
export GATEWAY_NAMESPACE
GATEWAY_NAMESPACE="$(oc get namespaces -l "openclaw.dev/namespace=$NAMESPACE_ID" -o json |
  jq -er '.items[0].metadata.name')"
ROUTING_BACKUP="$(mktemp -d "$OCC_INPUT_DIRECTORY/workspace-routing.XXXXXX")"
oc get namespace "$GATEWAY_NAMESPACE" -o json > "$ROUTING_BACKUP/namespace.json"
oc -n "$GATEWAY_NAMESPACE" get networkpolicy allow-gateway-ingress -o json > "$ROUTING_BACKUP/ingress.json"
oc -n openclaw-system get gateway oce-agent-gateways -o json > "$ROUTING_BACKUP/gateway.json"
jq -e --arg id "$NAMESPACE_ID" \
  '(.metadata.labels["openclaw.dev/namespace"] == $id) and
   .metadata.annotations["openclaw.dev/namespace-id"] == $id' "$ROUTING_BACKUP/namespace.json" >/dev/null
jq -e --arg id "$NAMESPACE_ID" \
  '.metadata.labels["openclaw.dev/namespace"] == $id and
   .metadata.annotations["openclaw.dev/namespace-id"] == $id and
   .metadata.labels["app.kubernetes.io/managed-by"] == "openclaw-enterprise" and
   .spec.podSelector.matchLabels["openclaw.dev/workload-role"] == "gateway"' \
  "$ROUTING_BACKUP/ingress.json" >/dev/null
export ROUTING_LABEL="$(jq -er '.spec.listeners[] | select(.name == "https") |
  .allowedRoutes.namespaces.selector.matchLabels["openclaw-enterprise.io/gateway"]' \
  "$ROUTING_BACKUP/gateway.json")"
jq '{metadata: {resourceVersion: .metadata.resourceVersion}, spec: {ingress: [{
  from: [{namespaceSelector: {matchLabels: {
    "kubernetes.io/metadata.name": "envoy-gateway-system"
  }}, podSelector: {matchLabels: {
    "gateway.envoyproxy.io/owning-gateway-namespace": "openclaw-system",
    "gateway.envoyproxy.io/owning-gateway-name": "oce-agent-gateways"
  }}}], ports: [{protocol: "TCP", port: 8080}]
}]}}' "$ROUTING_BACKUP/ingress.json" > "$ROUTING_BACKUP/ingress-patch.json"
jq --arg label "$ROUTING_LABEL" '{metadata: {
  resourceVersion: .metadata.resourceVersion,
  labels: {"openclaw-enterprise.io/gateway": $label}
}}' "$ROUTING_BACKUP/namespace.json" > "$ROUTING_BACKUP/namespace-patch.json"
oc -n "$GATEWAY_NAMESPACE" patch networkpolicy allow-gateway-ingress \
  --type=merge --patch-file="$ROUTING_BACKUP/ingress-patch.json"
oc patch namespace "$GATEWAY_NAMESPACE" --type=merge --patch-file="$ROUTING_BACKUP/namespace-patch.json"
until [ "$(oc -n openclaw-system get gateway oce-agent-gateways \
  -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" = "True" ]; do
  sleep 10
done
# Managed-mode supervisors run in OpenShell-owned namespaces, which the OCE
# chart's Envoy NetworkPolicy does not admit — apply the fork's additive
# supervisor-ingress policy (normally rendered by the routing stage from a
# managed-mode fork commit; the Argo pin may predate it).
oc apply -f "$FORK_CHECKOUT/deploy/rhoai/manifests/openshift/base/routing/openshell-managed-supervisor-ingress.yaml"
echo "Private routing enabled; installation is Agent-ready."

echo "OCC installed. Console: https://$OCC_CONSOLE_HOST/console/login"
echo "Sign in with $OCC_ADMIN_EMAIL and $OCC_INPUT_DIRECTORY/initial-admin-password."
echo "Create Agents from the Console (the wizard handles credential, model, and"
echo "configuration); the installation is dedicated-Agent ready."
