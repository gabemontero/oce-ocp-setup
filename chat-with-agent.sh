#!/usr/bin/env bash
# Chat with a deployed OCE Agent over the Agent HTTP chat API
# (POST /agents/:agentId/chat). No browser chat is required.
#
#   . ./occ-env.sh is sourced automatically; the service key stays in its file
#   and is passed to curl on stdin, never on the command line.
#
# Usage:
#   ./chat-with-agent.sh [-a AGENT] [-u LABEL] [-s] [-r] [-m MESSAGE] [MESSAGE...]
#
#   -a AGENT    Agent ID or exact name (default: $OCC_AGENT, else the newest
#               Agent the service key can read).
#   -u LABEL    Conversation label. Reuse the label to continue a conversation;
#               omit it for one independent turn. Interactive mode picks one
#               per invocation automatically.
#   -s          Stream (SSE) instead of waiting for the completion JSON.
#   -r          Print the raw response body instead of the reply text.
#   -m MESSAGE  Send one turn and exit. Without -m, reads lines from stdin
#               (interactive prompt when attached to a TTY) and keeps one
#               conversation for the session.
#
# Examples:
#   ./chat-with-agent.sh -m "Reply with a short greeting."
#   ./chat-with-agent.sh -a gabe-agent -u incident-42 -m "What is the repo state?"
#   ./chat-with-agent.sh -s -m "Count to five."
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

AGENT_REF="${OCC_AGENT:-}"
USER_LABEL=""
MESSAGE=""
STREAM=0
RAW=0
while getopts "a:u:sm:rh" opt; do
  case "$opt" in
    a) AGENT_REF="$OPTARG" ;;
    u) USER_LABEL="$OPTARG" ;;
    s) STREAM=1 ;;
    r) RAW=1 ;;
    m) MESSAGE="$OPTARG" ;;
    h) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "See -h for usage." >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [ -z "$MESSAGE" ] && [ $# -gt 0 ]; then
  MESSAGE="$*"
fi

# shellcheck source=/dev/null
. "$SCRIPT_DIR/occ-env.sh" >/dev/null
command -v jq >/dev/null || { echo "jq is required." >&2; exit 1; }
[ -s "$OCC_SERVICE_KEY_FILE" ] || { echo "Service key file missing: $OCC_SERVICE_KEY_FILE" >&2; exit 1; }
[ -n "${OCC_URL:-}" ] || { echo "OCC_URL is not set (is the console Route up?)." >&2; exit 1; }

# Resolve the Agent by ID or exact name. Agents are namespaced; the occ CLI
# scopes to OCC_NAMESPACE, and the chat route takes the bare Agent ID.
resolve_agent() {
  local ref="$1" list
  list="$(occ agent list -o json 2>/dev/null)" || { echo "Could not list Agents (is the API reachable?)." >&2; exit 1; }
  if [ -n "$ref" ]; then
    jq -er --arg ref "$ref" '
      [.[] | select(.id == $ref or .name == $ref)][0]
      | if . == null then error("no Agent matches \($ref)") else .id end' <<<"$list" 2>/dev/null || {
      echo "No Agent matches '$ref' in $OCC_NAMESPACE." >&2; exit 1; }
  else
    jq -er '[.[] | select(.status == "active")][0].id // empty' <<<"$list" 2>/dev/null || {
      echo "No active Agent found; pass -a AGENT." >&2; exit 1; }
  fi
}

AGENT_ID="$(resolve_agent "$AGENT_REF")"
echo "agent: $AGENT_ID ($OCC_NAMESPACE)" >&2

send_turn() {
  local content="$1" label="$2" body response key
  body="$(jq -cn --arg content "$content" --arg user "$label" --argjson stream "$([ "$STREAM" -eq 1 ] && echo true || echo false)" '
    {messages: [{role: "user", content: $content}]}
    + (if $user != "" then {user: $user} else {} end)
    + (if $stream then {stream: true} else {} end)')"
  key="$(jq -er '.data.key' "$OCC_SERVICE_KEY_FILE")"
  [[ "$key" != *$'\r'* && "$key" != *$'\n'* ]] || { echo "Malformed service key." >&2; exit 1; }
  # -q must come first so curl ignores ~/.curlrc (which can enable redirects).
  if [ "$STREAM" -eq 1 ]; then
    printf 'x-api-key: %s\n' "$key" | CURL_CA_BUNDLE="${SSL_CERT_FILE:-}" \
      curl -q --fail-with-body --silent --show-error --no-buffer --max-time 660 \
        --header @- --header 'Content-Type: application/json' \
        --data "$body" "$OCC_URL/agents/$AGENT_ID/chat"
    return
  fi
  response="$(printf 'x-api-key: %s\n' "$key" | CURL_CA_BUNDLE="${SSL_CERT_FILE:-}" \
    curl -q --fail-with-body --silent --show-error --max-time 660 \
      --header @- --header 'Content-Type: application/json' \
      --data "$body" "$OCC_URL/agents/$AGENT_ID/chat")"
  unset key
  if [ "$RAW" -eq 1 ]; then
    printf '%s\n' "$response"
  else
    jq -r '.choices[0].message.content // .' <<<"$response"
  fi
}

if [ -n "$MESSAGE" ]; then
  send_turn "$MESSAGE" "$USER_LABEL"
  exit 0
fi

# Interactive mode: one conversation label per invocation so turns continue
# each other (the label selects history for this principal and Agent only).
USER_LABEL="${USER_LABEL:-cli-$(date +%s)}"
if [ -t 0 ]; then
  echo "chatting with $AGENT_ID (label $USER_LABEL); Ctrl-D to exit" >&2
  while :; do
    printf 'you> ' >&2
    IFS= read -r line || break
    [ -n "${line//[[:space:]]/}" ] || continue
    send_turn "$line" "$USER_LABEL"
    printf '\n' >&2
  done
else
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    send_turn "$line" "$USER_LABEL"
  done
fi
