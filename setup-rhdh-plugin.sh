#!/usr/bin/env bash
# Create (idempotently) the static Connection Template and the static Credential
# Source an RHDH plugin binding needs, then print the Source ID.
#
# The template scopes exactly the reviewed catalog reads to the RHDH host, and
# the Source binds the portal backend token to that template. Both are
# Namespace/Installation-scoped per the OCE connection-template contract.
#
# Usage: setup-rhdh-plugin.sh <rhdh-base-url> <token-file>
#   rhdh-base-url  https://<rhdh-route-host> (443; the route must be TLS)
#   token-file     file holding the RHDH backend token (static externalAccess)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
RHDH_URL="${1:?Usage: setup-rhdh-plugin.sh <rhdh-base-url> <token-file>}"
TOKEN_FILE="${2:?Usage: setup-rhdh-plugin.sh <rhdh-base-url> <token-file>}"

# shellcheck source=/dev/null
. "$SCRIPT_DIR/occ-env.sh" >/dev/null
[ -s "$TOKEN_FILE" ] || { echo "Token file missing or empty: $TOKEN_FILE" >&2; exit 1; }

case "$RHDH_URL" in
  https://*) ;;
  *) echo "The RHDH base URL must be https:// (the schema requires TLS)." >&2; exit 1 ;;
esac
HOST="$(printf '%s' "$RHDH_URL" | sed -E 's|^https://||; s|/.*$||; s|:[0-9]+$||')"
[ -n "$HOST" ] || { echo "Could not derive the RHDH host from $RHDH_URL" >&2; exit 1; }

api() {
  local method="$1" path="$2" body="${3:-}"
  local key
  key="$(jq -er '.data.key' "$OCC_SERVICE_KEY_FILE")"
  if [ -n "$body" ]; then
    printf 'x-api-key: %s\n' "$key" | CURL_CA_BUNDLE="${SSL_CERT_FILE:-}" \
      curl -q -s --fail-with-body --show-error --max-time 60 \
        --header @- --header 'Content-Type: application/json' \
        --request "$method" --data "$body" "$OCC_URL$path"
  else
    printf 'x-api-key: %s\n' "$key" | CURL_CA_BUNDLE="${SSL_CERT_FILE:-}" \
      curl -q -s --fail-with-body --show-error --max-time 60 \
        --header @- --request "$method" "$OCC_URL$path"
  fi
}

DISPLAY_NAME="OCE RHDH catalog reads"
# The reviewed reads, named exactly as the plugin policy's request rules so the
# template intersection matches byte for byte.
DESTINATIONS="$(jq -cn --arg host "$HOST" '[
  {host: $host, port: 443, path: "/api/catalog/entities", method: "GET"},
  {host: $host, port: 443, path: "/api/catalog/entities/by-name/**", method: "GET"}
]')"

TEMPLATE_ID="$(api GET /connection-templates | jq -r --arg name "$DISPLAY_NAME" --argjson destinations "$DESTINATIONS" '
  [.data[]?
   | select(.displayName == $name and .current.mode == "static"
       and ((.current.destinations // []) | length) == ($destinations | length))]
  | .[0].id // empty' 2>/dev/null || true)"

if [ -z "$TEMPLATE_ID" ]; then
  TEMPLATE_ID="$(api POST /connection-templates "$(jq -cn \
    --arg name "$DISPLAY_NAME" --argjson destinations "$DESTINATIONS" \
    '{displayName: $name, mode: "static", destinations: $destinations}')" |
    jq -er '.data.id')"
  echo "Connection template: $TEMPLATE_ID (created)" >&2
else
  echo "Connection template: $TEMPLATE_ID (reused)" >&2
fi

# The plugin's egress must sit inside the Installation's network ceiling, and
# a fresh prepare-inputs run regenerates the ceiling without it. Add the entry
# when missing (Installation change: patch the startup Secret and restart both
# control-plane pods, as the contract requires).
CEILING_ID="rhdh-catalog-egress"
INSTALLATION_FILE="$OCC_INPUT_DIRECTORY/installation.yaml"
if [ "$(yq -o=json ".sandboxNetworkPolicyCeiling // []" "$INSTALLATION_FILE" |
  jq -c --arg id "$CEILING_ID" --arg host "$HOST" \
    '[.[] | select(.id == $id and .host == $host)] | length')" = "0" ]; then
  yq -i ".sandboxNetworkPolicyCeiling = ((.sandboxNetworkPolicyCeiling // []) + [{
    \"id\": \"$CEILING_ID\",
    \"binary\": \"/usr/bin/curl\",
    \"host\": \"$HOST\",
    \"ports\": [{\"from\": 443, \"to\": 443}]
  }])" "$INSTALLATION_FILE"
  oc -n openclaw-system create secret generic occ-installation-startup \
    --from-file=installation.yaml="$INSTALLATION_FILE" \
    --dry-run=client -o json | jq '{data:.data}' | \
    oc -n openclaw-system patch secret occ-installation-startup --type=merge --patch-file=/dev/stdin
  oc -n openclaw-system rollout restart deployment/openclaw-enterprise-api deployment/openclaw-enterprise-worker >/dev/null
  for _ in $(seq 1 60); do
    [ "$(oc -n openclaw-system get deployment openclaw-enterprise-api -o jsonpath='{.status.readyReplicas}')" = "1" ] && break
    sleep 10
  done
  echo "Network ceiling: added $CEILING_ID for $HOST (control plane restarted)" >&2
else
  echo "Network ceiling: $CEILING_ID present for $HOST" >&2
fi

SOURCE_NAME="rhdh-backend-token"
SOURCE_ID="$(api GET "/namespaces/$OCC_NAMESPACE/credential-sources" |
  jq -r --arg name "$SOURCE_NAME" '[.data[]? | select(.name == $name)][0].id // empty')"

if [ -z "$SOURCE_ID" ]; then
  source_file="$(mktemp -- "${TMPDIR:-/tmp}/rhdh-source.XXXXXX")"
  trap 'rm -f -- "$source_file"' EXIT
  umask 077
  jq -Rs --arg name "$SOURCE_NAME" --arg template "$TEMPLATE_ID" \
    '{name: $name, type: "static", connectionTemplateId: $template, secret: gsub("\n$"; "")}' \
    <"$TOKEN_FILE" >"$source_file"
  # --data @file keeps the token out of process arguments.
  key="$(jq -er '.data.key' "$OCC_SERVICE_KEY_FILE")"
  SOURCE_ID="$(printf 'x-api-key: %s\n' "$key" | CURL_CA_BUNDLE="${SSL_CERT_FILE:-}" \
    curl -q -s --fail-with-body --show-error --max-time 60 \
      --header @- --header 'Content-Type: application/json' \
      --request POST --data @"$source_file" \
      "$OCC_URL/namespaces/$OCC_NAMESPACE/credential-sources" | jq -er '.data.id')"
  unset key
  rm -f -- "$source_file"
  echo "Credential source: $SOURCE_ID (created, $SOURCE_NAME)" >&2
else
  echo "Credential source: $SOURCE_ID (reused)" >&2
fi

printf '%s\n' "$SOURCE_ID"
