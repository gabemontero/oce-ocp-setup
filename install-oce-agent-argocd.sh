#!/usr/bin/env bash
# install-oce-agent-argocd.sh — create, deploy, permit, and smoke-test a
# dedicated OpenClaw Agent without the Console.
#
# Run after a completed install-oce-argocd.sh (occ-env.sh must resolve).
# Idempotent within one input directory: reuses the Credential Source,
# Configuration and Agent recorded in agent-argocd-state.env, and stops an
# active Agent before redeploying (OCC requires Stop before a new revision
# when a managed model Source is bound).
#
# Usage: ./install-oce-agent-argocd.sh [-a agent-name] [-k key-file]
#        [agent-name] [key-file]
#
# The model credential file may be chosen three ways (highest precedence first):
#   -k PATH                    flag
#   CREDENTIAL_SECRET_FILE     environment variable
#   second positional argument
# Default: ~/oce-secure/model-api-key
#
# Environment overrides:
#   AGENT_NAME                 default gabe-agent
#   CREDENTIAL_SECRET_FILE     see above
#   CREDENTIAL_SOURCE_NAME     default <agent-name>-model
#   SKIP_SMOKE_CHAT            1 to skip the final chat turn
#   AGENT_DEPLOY_TIMEOUT_MINUTES  default 15
#
# The Configuration template below is a proven-good document exported from a
# working dedicated OpenClaw Agent (2026-12-07). Change the model by editing
# the template; a different provider needs its own models entry.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_NAME="${AGENT_NAME:-}"
CREDENTIAL_SECRET_FILE="${CREDENTIAL_SECRET_FILE:-}"
RHDH_BASE_URL="${RHDH_BASE_URL:-}"
RHDH_TOKEN_FILE="${RHDH_TOKEN_FILE:-}"
SKIP_SMOKE_CHAT="${SKIP_SMOKE_CHAT:-0}"
AGENT_DEPLOY_TIMEOUT_MINUTES="${AGENT_DEPLOY_TIMEOUT_MINUTES:-15}"

usage() {
  cat >&2 <<'USAGE'
Usage: ./install-oce-agent-argocd.sh [-a agent-name] [-k key-file]
       [agent-name] [key-file]

  -a AGENT    Agent name (or AGENT_NAME; default gabe-agent)
  -r URL      RHDH base URL; enables the oce-rhdh plugin binding
              (also RHDH_BASE_URL)
  -t FILE     RHDH backend token file (also RHDH_TOKEN_FILE)
  -k FILE     Model API key file (or CREDENTIAL_SECRET_FILE; the second
              positional argument also fills this). Default:
              ~/oce-secure/model-api-key
  -h          Show this help

Other environment: CREDENTIAL_SOURCE_NAME, SKIP_SMOKE_CHAT=1,
AGENT_DEPLOY_TIMEOUT_MINUTES.
USAGE
}
while getopts "a:k:r:t:h" opt; do
  case "$opt" in
    a) AGENT_NAME="$OPTARG" ;;
    k) CREDENTIAL_SECRET_FILE="$OPTARG" ;;
    r) RHDH_BASE_URL="$OPTARG" ;;
    t) RHDH_TOKEN_FILE="$OPTARG" ;;
    h) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
# Positional arguments fill whichever slot a flag/env did not set, in order.
POSITIONAL=("$@")
if [ -z "$AGENT_NAME" ] && [ "${#POSITIONAL[@]}" -gt 0 ]; then
  AGENT_NAME="${POSITIONAL[0]}"
  POSITIONAL=("${POSITIONAL[@]:1}")
fi
if [ -z "$CREDENTIAL_SECRET_FILE" ] && [ "${#POSITIONAL[@]}" -gt 0 ]; then
  CREDENTIAL_SECRET_FILE="${POSITIONAL[0]}"
fi
AGENT_NAME="${AGENT_NAME:-gabe-agent}"
# Expand a leading ~/ in a quoted path (the shell expands unquoted ones).
case "$CREDENTIAL_SECRET_FILE" in
  "~/"*) CREDENTIAL_SECRET_FILE="$HOME/${CREDENTIAL_SECRET_FILE#"~/"}" ;;
esac
CREDENTIAL_SECRET_FILE="${CREDENTIAL_SECRET_FILE:-$HOME/oce-secure/model-api-key}"
CREDENTIAL_SOURCE_NAME="${CREDENTIAL_SOURCE_NAME:-${AGENT_NAME}-model}"

# shellcheck source=/dev/null
. "$SCRIPT_DIR/occ-env.sh" >/dev/null
for tool in jq occ oc; do
  command -v "$tool" >/dev/null || { echo "$tool is required." >&2; exit 1; }
done
[ -n "${OCC_URL:-}" ] || { echo "OCC_URL is not set (is the Console Route up?)." >&2; exit 1; }
[ -s "$OCC_SERVICE_KEY_FILE" ] || { echo "Service key missing: $OCC_SERVICE_KEY_FILE" >&2; exit 1; }

STATE_FILE="$OCC_INPUT_DIRECTORY/agent-argocd-state.env"
if [ -s "$STATE_FILE" ]; then
  # shellcheck source=/dev/null
  . "$STATE_FILE"
  if [ "${STATE_AGENT_NAME:-}" != "$AGENT_NAME" ]; then
    echo "State file tracks agent '${STATE_AGENT_NAME:-?}', not '$AGENT_NAME'; starting fresh." >&2
    CREDENTIAL_SOURCE_ID=""
    CONFIGURATION_ID=""
    AGENT_ID=""
  fi
fi
CREDENTIAL_SOURCE_ID="${CREDENTIAL_SOURCE_ID:-}"
CONFIGURATION_ID="${CONFIGURATION_ID:-}"
AGENT_ID="${AGENT_ID:-}"

write_state() {
  umask 077
  cat >"$STATE_FILE" <<EOF
STATE_AGENT_NAME=$AGENT_NAME
CREDENTIAL_SOURCE_ID=$CREDENTIAL_SOURCE_ID
CONFIGURATION_ID=$CONFIGURATION_ID
AGENT_ID=$AGENT_ID
EOF
}

# The tenant Kubernetes namespace (distinct from the OCC Namespace ID).
TENANT_K8S="$(oc get namespaces -l openclaw.dev/namespace -o json |
  jq -er '.items | if length == 1 then .[0].metadata.name
    else error("Select the intended Namespace explicitly") end')"

# --- 1. Credential Source ------------------------------------------------------
if [ -n "$CREDENTIAL_SOURCE_ID" ] &&
  occ credential-source get "$CREDENTIAL_SOURCE_ID" >/dev/null 2>&1; then
  echo "Credential source: $CREDENTIAL_SOURCE_ID (reused)"
else
  [ -s "$CREDENTIAL_SECRET_FILE" ] ||
    { echo "Model credential file missing: $CREDENTIAL_SECRET_FILE" >&2; exit 1; }
  # Keep the write-only secret off the command line and out of the shell history.
  source_file="$(mktemp -- "${TMPDIR:-/tmp}/occ-source.XXXXXX")"
  trap 'rm -f -- "$source_file"' EXIT
  umask 077
  jq -Rs --arg name "$CREDENTIAL_SOURCE_NAME" \
    '{name: $name, type: "static", config: {provider_preset: "openai"}, secret: gsub("\n"; "")}' \
    <"$CREDENTIAL_SECRET_FILE" >"$source_file"
  CREDENTIAL_SOURCE_ID="$(occ credential-source create --file "$source_file" -o json |
    jq -er '.id')"
  rm -f -- "$source_file"
  echo "Credential source: $CREDENTIAL_SOURCE_ID (created, $CREDENTIAL_SOURCE_NAME)"
fi
write_state

# --- 2. Agent Configuration ----------------------------------------------------
if [ -n "$CONFIGURATION_ID" ] &&
  occ configuration get "$CONFIGURATION_ID" >/dev/null 2>&1; then
  echo "Configuration: $CONFIGURATION_ID (reused)"
else
  config_file="$(mktemp -- "${TMPDIR:-/tmp}/occ-config.XXXXXX")"
  trap 'rm -f -- "$config_file"' EXIT
  cat >"$config_file" <<'JSON'
{
  "kind": "agent",
  "values": {
    "agents": {
      "defaults": {
        "model": "openai/gpt-6-luna",
        "models": {
          "openai/gpt-6-luna": {
            "agentRuntime": {
              "id": "openclaw"
            }
          }
        }
      }
    },
    "browser": {
      "enabled": false
    },
    "gateway": {
      "auth": {
        "password": {
          "id": "OPENCLAW_GATEWAY_PASSWORD",
          "provider": "default",
          "source": "env"
        }
      },
      "bind": "lan",
      "controlUi": {
        "enabled": true
      },
      "mode": "local"
    },
    "models": {
      "providers": {
        "openai": {
          "api": "openai-responses",
          "baseUrl": "https://api.openai.com/v1",
          "models": [
            {
              "contextWindow": 128000,
              "cost": {
                "cacheRead": 0,
                "cacheWrite": 0,
                "input": 0,
                "output": 0
              },
              "id": "gpt-6-luna",
              "maxTokens": 8192,
              "name": "gpt-6-luna",
              "reasoning": true
            }
          ]
        }
      }
    },
    "tools": {
      "elevated": {
        "enabled": false
      },
      "web": {
        "fetch": {
          "enabled": false
        },
        "search": {
          "enabled": true
        }
      }
    }
  }
}
JSON
  CONFIGURATION_ID="$(occ configuration create --file "$config_file" -o json |
    jq -er '.id')"
  rm -f -- "$config_file"
  echo "Configuration: $CONFIGURATION_ID (created)"
fi
write_state

# --- 2b. RHDH plugin binding (optional) ----------------------------------------
RHDH_SOURCE_ID=""
if [ -n "$RHDH_BASE_URL" ] || [ -n "$RHDH_TOKEN_FILE" ]; then
  [ -n "$RHDH_BASE_URL" ] && [ -n "$RHDH_TOKEN_FILE" ] ||
    { echo "-r/--rhdh-url and -t/--rhdh-token-file must be given together." >&2; exit 2; }
  RHDH_SOURCE_ID="$("$SCRIPT_DIR/setup-rhdh-plugin.sh" "$RHDH_BASE_URL" "$RHDH_TOKEN_FILE")"
  echo "RHDH binding: source $RHDH_SOURCE_ID -> $RHDH_BASE_URL"
  # The plugin package bakes its RHDH base URL; a different value needs a
  # package regeneration and image rebuild (see the vendored generator).
  baked="$(jq -r '.deployment.baseUrl' "$FORK_CHECKOUT/apps/controller/plugins/oce-rhdh/ai.openclaw.oce/operations.json" 2>/dev/null || true)"
  if [ -n "$baked" ] && [ "$baked" != "$RHDH_BASE_URL" ]; then
    echo "WARNING: the deployed plugin package targets $baked, not $RHDH_BASE_URL." >&2
    echo "Regenerate with scripts/build-rhdh-oce-package.sh and rebuild both images." >&2
  fi
fi

# --- 3. Agent ------------------------------------------------------------------
if [ -n "$AGENT_ID" ] && occ agent get "$AGENT_ID" >/dev/null 2>&1; then
  echo "Agent: $AGENT_ID (reused)"
else
  # No configuration list command exists; find by exact name before creating.
  AGENT_ID="$(occ agent list -o json |
    jq -r --arg name "$AGENT_NAME" '[.[] | select(.name == $name)][0].id // empty')"
  if [ -n "$AGENT_ID" ]; then
    echo "Agent: $AGENT_ID (found by name)"
  else
    agent_file="$(mktemp -- "${TMPDIR:-/tmp}/occ-agent.XXXXXX")"
    trap 'rm -f -- "$agent_file"' EXIT
    # The selection pins the reviewed release: exactly releaseSha256 and the
    # single account binding, checked against the deployed package.
    rhdh_release_sha="$(sha256sum "$FORK_CHECKOUT/apps/controller/plugins/oce-rhdh/ai.openclaw.oce/release.json" 2>/dev/null | awk '{print $1}')"
    plugins_json="$([ -n "$RHDH_SOURCE_ID" ] && [ -n "$rhdh_release_sha" ] &&
      jq -cn --arg source "$RHDH_SOURCE_ID" --arg sha "$rhdh_release_sha" '{"occ-plugin:rhdh@1.1.0": {enabled: true, driverPolicy: {releaseSha256: $sha, credentials: {account: $source}}}}' || true)"
    jq -n --arg name "$AGENT_NAME" --arg config "$CONFIGURATION_ID" \
      --arg source "$CREDENTIAL_SOURCE_ID" --arg plugins "$plugins_json" '{
        name: $name,
        configurationId: $config,
        executionMode: "dedicated",
        harnessAuth: {method: "credential_source", sourceId: $source},
        credentialSources: [{sourceId: $source}]
      } + (if $plugins != "" then {plugins: ($plugins | fromjson)} else {} end)' >"$agent_file"
    AGENT_ID="$(occ agent create --file "$agent_file" -o json | jq -er '.id')"
    rm -f -- "$agent_file"
    echo "Agent: $AGENT_ID (created)"
  fi
fi
write_state

# --- 4. Stop an active revision before deploying --------------------------------
# Stop only when a revision is running. A freshly created Agent reports
# lifecycle status "active" with no revision, and its stop never changes that
# field; the meaningful signal is desiredRuntimeState.
has_revision="$(occ agent get "$AGENT_ID" -o json | jq -r '.activeRevisionId != null')"
if [ "$has_revision" = "true" ]; then
  echo "Stopping active Agent before redeploy..."
  occ agent stop "$AGENT_ID" >/dev/null
  for _ in $(seq 1 60); do
    [ "$(occ agent get "$AGENT_ID" -o json | jq -r '.desiredRuntimeState // ""')" = "stopped" ] && break
    sleep 5
  done
fi

# --- 5. Deploy, granting the gateway SCC as soon as the Deployment appears ----
# Granting before the first Pod creation avoids the FailedCreate backoff the
# Console flow hits (the Console does not apply the runbook's SCC grant).
# Keep granting for the whole deploy window: each revision renders its own
# gateway-<hash> Deployment/ServiceAccount, and a missed one fails FailedCreate
# and can push the revision past its convergence deadline (observed 2026-12-09).
rm -f "$OCC_INPUT_DIRECTORY/grant.done"
(
  for _ in $(seq 1 480); do
    if oc -n "$TENANT_K8S" get deployments -o name 2>/dev/null |
      grep -qE '/gateway-[a-z0-9]+$'; then
      "$SCRIPT_DIR/grant-gateway-scc.sh" "$TENANT_K8S" >/dev/null 2>&1 || true
    fi
    [ -e "$OCC_INPUT_DIRECTORY/grant.done" ] && exit 0
    sleep 5
  done
) &
GRANT_PID=$!

echo "Deploying $AGENT_ID ..."
# A Stop that is still settling refuses the deploy (409 RESOURCE_CONFLICT,
# "Complete Stop before deploying again") and creates no revision; desired
# state flips to stopped before completion, so retry until the deadline.
deploy_ok=0
for _ in $(seq 1 20); do
  if deploy_output="$(occ agent deploy "$AGENT_ID" --timeout-seconds 600 2>&1)"; then
    deploy_ok=1
    break
  fi
  grep -qE "RESOURCE_CONFLICT|Complete Stop before deploying again" <<<"$deploy_output" || break
  sleep 15
done
if [ "$deploy_ok" -ne 1 ]; then
  printf '%s\n' "$deploy_output" >&2
  echo "Deploy was refused; status polling skipped. Fix the cause and rerun." >&2
  exit 1
fi

deadline=$(( $(date +%s) + AGENT_DEPLOY_TIMEOUT_MINUTES * 60 ))
final_status=pending
while [ "$(date +%s)" -lt "$deadline" ]; do
  final_status="$(occ agent deployment-status "$AGENT_ID" -o json 2>/dev/null |
    jq -r '.status // "pending"')"
  case "$final_status" in
    succeeded|failed) break ;;
  esac
  sleep 10
done
touch "$OCC_INPUT_DIRECTORY/grant.done"
wait "$GRANT_PID" 2>/dev/null || true

if [ "$final_status" != "succeeded" ]; then
  echo "Deployment did not succeed (status: $final_status)." >&2
  occ agent deployment-status "$AGENT_ID" 2>&1 | tail -5 >&2
  exit 1
fi
echo "Deployment succeeded."

# --- 6. Wait for the sandbox and smoke-test a chat turn ------------------------
MANAGED_NS="openshell-openshell-gateway-$TENANT_K8S"
for _ in $(seq 1 120); do
  if oc -n "$MANAGED_NS" get pods --no-headers 2>/dev/null | grep '^oc-' | grep -q '1/1'; then
    break
  fi
  sleep 5
done

if [ "$SKIP_SMOKE_CHAT" = "1" ]; then
  echo "Skipping smoke chat (SKIP_SMOKE_CHAT=1)."
else
  echo "Smoke test:"
  "$SCRIPT_DIR/chat-with-agent.sh" -a "$AGENT_ID" -m "Reply with a short greeting."
fi

echo "Agent ready: $AGENT_ID ($AGENT_NAME) in $TENANT_K8S"
