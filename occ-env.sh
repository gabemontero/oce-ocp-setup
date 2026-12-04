#!/usr/bin/env bash
# Source this file to use the occ CLI against the ArgoCD-flow OCE deployment.
#
#   . ./occ-env.sh
#
# Requires a completed install-oce-argocd.sh run (the fork runbook's
# build-occ step produced the CLI in the fork checkout, and the bootstrap
# service key is in the private input directory). occ authenticates with
# the bootstrap service key over HTTPS; SSL_CERT_FILE makes the Go runtime
# trust the cluster's default ingress certificate (this deployment uses no
# custom CA).

export OCC_INPUT_DIRECTORY="${OCC_INPUT_DIRECTORY:-$HOME/.local/state/openclaw-enterprise/rhoai}"
export FORK_CHECKOUT="${FORK_CHECKOUT:-$HOME/go/src/github.com/openclaw/openclaw-enterprise}"

# Console host: prefer the Route on the cluster, fall back to the prepared
# console-route.yaml input.
CONSOLE_HOST="$(oc -n openclaw-system get route openclaw-enterprise-console \
  -o jsonpath='{.spec.host}' 2>/dev/null)"
[ -n "$CONSOLE_HOST" ] || CONSOLE_HOST="$(yq -r '.spec.host' \
  "$OCC_INPUT_DIRECTORY/console-route.yaml" 2>/dev/null)"
export OCC_URL="https://$CONSOLE_HOST"
export OCC_SERVICE_KEY_FILE="$OCC_INPUT_DIRECTORY/initial-admin-service-key.json"
# Always resolve to the fork's version-matched binary: a stale OCC_BIN from
# an earlier build would otherwise survive the ${:-} default.
export OCC_BIN="$FORK_CHECKOUT/deploy/rhoai/bin/occ"

# TLS trust: the cluster's default router certificate (self-signed by the
# ingress operator). Fallback to the live chain if the file is absent.
export SSL_CERT_FILE="${SSL_CERT_FILE:-$HOME/openshift-test-router-ca.pem}"
if [ ! -s "$SSL_CERT_FILE" ]; then
  openssl s_client -connect "$CONSOLE_HOST":443 -servername "$CONSOLE_HOST" \
    -showcerts </dev/null 2>/dev/null \
    | awk '/BEGIN CERT/,/END CERT/' > "$SSL_CERT_FILE"
  chmod 600 "$SSL_CERT_FILE"
fi

# A function (not an alias) so it also works in non-interactive shells.
occ() { "$OCC_BIN" "$@"; }

# Default namespace for namespaced operations (agents, configurations, etc.).
if [ -s "$OCC_SERVICE_KEY_FILE" ]; then
  export OCC_NAMESPACE="$(occ namespace list -o json 2>/dev/null |
    jq -r '.[] | select(.name == "default") | .id')"
fi

cat <<'REMINDER'
occ environment ready for the ArgoCD-flow deployment:
  OCC_URL              (console/API base URL)
  OCC_SERVICE_KEY_FILE (bootstrap service key — treat like a root password)
  SSL_CERT_FILE        (cluster default ingress CA trust)
  OCC_NAMESPACE        (default namespace ID, when the key is present)
  occ                  (function -> the fork's version-matched CLI)

Common commands:

  occ installation get
  occ namespace list
  occ agent list

Console sign-in (browser): $OCC_URL/console/login with the admin email and
the password in $OCC_INPUT_DIRECTORY/initial-admin-password.

ArgoCD console: the openshift-gitops route (oc -n openshift-gitops get route).
REMINDER
