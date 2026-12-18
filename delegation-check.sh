#!/usr/bin/env bash
# delegation-check.sh - run the two-step delegation (GUIDE section 5) and print token claims only.
#
#   person token (scope agent-delegation, aud includes the broker)
#     -> broker exchanges it, authenticated by its ServiceAccount token: intermediate, aud = one agent
#     -> that agent exchanges it, authenticated by its own token: final, sub = person, azp = agent,
#        aud = AGENT_EXCHANGE_AUDIENCE
#   then a TokenReview of the final token, the check the MCP gateway's AuthPolicy makes.
#
# Usage: ./delegation-check.sh [--agent NAME] [--user-token-file FILE] [--negative]
#   --agent            agent ServiceAccount from agents.json (default: the first agent)
#   --user-token-file  a person's access token with scope agent-delegation. Without it the script
#                      asks for a username and password and uses the oc-cli password grant.
#   --negative         also check what must fail (another agent, the broker alone, the raw token)
# Needs: vars.env, agents.json with a broker, oc logged in with rights to create ServiceAccount
# tokens and TokenReviews. KEYCLOAK_CA_FILE in vars.env, if set, is passed to curl as --cacert.
# Token files hold no trailing newline: --data-urlencode @file would send it as part of the token.
# Tokens stay in a private temporary directory that is removed on exit; nothing prints a token.
set -euo pipefail
cd "$(dirname "$0")"

agent_sa=""; user_token_file=""; negative=0
while [ $# -gt 0 ]; do
  case "$1" in
    --agent) agent_sa="${2:?--agent needs a name}"; shift 2 ;;
    --user-token-file) user_token_file="${2:?--user-token-file needs a path}"; shift 2 ;;
    --negative) negative=1; shift ;;
    *) sed -n '2,20p' "$0" >&2; exit 1 ;;
  esac
done
[ -f vars.env ] || { echo "vars.env is required" >&2; exit 1; }
[ -f agents.json ] || { echo "agents.json is required" >&2; exit 1; }
set -a
# shellcheck disable=SC1091
. ./vars.env
set +a
: "${KEYCLOAK_ISSUER:?KEYCLOAK_ISSUER is required}"
AGENT_EXCHANGE_AUDIENCE="${AGENT_EXCHANGE_AUDIENCE:-oc-cli}"
jq -e 'has("broker")' agents.json >/dev/null || { echo "agents.json has no broker; delegation is off" >&2; exit 1; }
broker_ns="$(jq -r .broker.namespace agents.json)"; broker_sa="$(jq -r .broker.serviceAccount agents.json)"
[ -n "$agent_sa" ] || agent_sa="$(jq -r '.agents[0].serviceAccount' agents.json)"
agent_ns="$(jq -r --arg sa "$agent_sa" '[.agents[] | select(.serviceAccount == $sa) | .namespace][0] // empty' agents.json)"
[ -n "$agent_ns" ] || { echo "agent $agent_sa is not in agents.json" >&2; exit 1; }
other_sa="$(jq -r --arg sa "$agent_sa" '[.agents[] | select(.serviceAccount != $sa) | .serviceAccount][0] // empty' agents.json)"
other_ns="$(jq -r --arg sa "$other_sa" '[.agents[] | select(.serviceAccount == $sa) | .namespace][0] // empty' agents.json)"
agent_client="agent-${agent_ns}-${agent_sa}"

umask 077
T="$(mktemp -d "${TMPDIR:-/tmp}/delegation-check.XXXXXX")"
# Invoked by the EXIT trap.
# shellcheck disable=SC2329
cleanup() { rm -rf -- "$T"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
case "$KEYCLOAK_ISSUER" in https://*) ;; *) echo "KEYCLOAK_ISSUER must be https://" >&2; exit 1 ;; esac
curl_tls=(); [ -z "${KEYCLOAK_CA_FILE:-}" ] || curl_tls=(--cacert "$KEYCLOAK_CA_FILE")
token_endpoint="${KEYCLOAK_ISSUER%/}/protocol/openid-connect/token"
jwt_bearer=urn:ietf:params:oauth:client-assertion-type:jwt-bearer
access_type=urn:ietf:params:oauth:token-type:access_token

claims() { cut -d. -f2 "$1" | tr '_-' '/+' | base64 -d 2>/dev/null \
  | jq -c '{sub, preferred_username, azp, aud, scope, ttl: (.exp - .iat)}' 2>/dev/null || echo '(not a JWT)'; }
sa_token() { oc create token "$2" -n "$1" --audience "$KEYCLOAK_ISSUER" --duration 10m | tr -d '\n' > "$3"; }
# exchange <assertion-file> <subject-token-file> <out-file> <form-field>...: prints "HTTP <code> <error>".
# Form fields are name=value pairs (audience=..., requested_token_type=...), repeated as needed.
exchange() {
  local code a="$1" st="$2" out="$3" f; shift 3
  local fields=()
  for f in "$@"; do fields+=(--data-urlencode "$f"); done
  code="$(curl -s "${curl_tls[@]}" -o "$T/resp" -w '%{http_code}' "$token_endpoint" \
    --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
    --data-urlencode "client_assertion_type=$jwt_bearer" --data-urlencode "client_assertion@$a" \
    --data-urlencode "subject_token@$st" --data-urlencode "subject_token_type=$access_type" "${fields[@]}")"
  jq -j '.access_token // empty' "$T/resp" > "$out"
  echo "HTTP $code $(jq -c '{error, error_description} | with_entries(select(.value != null))' "$T/resp")"
}

# 1. The person's token.
if [ -n "$user_token_file" ]; then
  tr -d '\n' < "$user_token_file" > "$T/user"
else
  read -r -p "Keycloak username: " kc_user
  read -r -s -p "Password for $kc_user: " kc_pass; echo
  printf '%s' "$kc_pass" > "$T/pw"; unset kc_pass
  printf '%s' "$kc_user" > "$T/un"
  curl -s "${curl_tls[@]}" "$token_endpoint" -d grant_type=password -d client_id=oc-cli \
    --data-urlencode "username@$T/un" --data-urlencode "password@$T/pw" \
    --data-urlencode "scope=openid agent-delegation" | jq -j '.access_token // empty' > "$T/user"
  # The same person without the scope, for the negative check: the broker must not accept it.
  curl -s "${curl_tls[@]}" "$token_endpoint" -d grant_type=password -d client_id=oc-cli \
    --data-urlencode "username@$T/un" --data-urlencode "password@$T/pw" \
    --data-urlencode "scope=openid" | jq -j '.access_token // empty' > "$T/user-plain"
  rm -f "$T/pw"
fi
[ -s "$T/user" ] || { echo "no person token (wrong password, or oc-cli has no password grant: use --user-token-file)" >&2; exit 1; }
echo "person token:       $(claims "$T/user")"

# 2. Broker: person token -> intermediate for one agent.
sa_token "$broker_ns" "$broker_sa" "$T/broker"
echo "broker exchange:    $(exchange "$T/broker" "$T/user" "$T/intermediate" "audience=$agent_client" "requested_token_type=$access_type")"
[ -s "$T/intermediate" ] || exit 1
echo "intermediate token: $(claims "$T/intermediate")"

# 3. Agent: intermediate -> final.
sa_token "$agent_ns" "$agent_sa" "$T/agent"
echo "agent exchange:     $(exchange "$T/agent" "$T/intermediate" "$T/final" "audience=$AGENT_EXCHANGE_AUDIENCE" "requested_token_type=$access_type")"
[ -s "$T/final" ] || exit 1
echo "final token:        $(claims "$T/final")"

# 4. What the MCP gateway checks: a TokenReview with the Kubernetes audience.
jq -n --rawfile t "$T/final" '{apiVersion: "authentication.k8s.io/v1", kind: "TokenReview",
  spec: {token: ($t | rtrimstr("\n")), audiences: ["https://kubernetes.default.svc"]}}' > "$T/review.json"
oc create -f "$T/review.json" -o json \
  | jq -c '.status | {authenticated, username: .user.username, groups: .user.groups, audiences, error}' \
  | sed 's/^/TokenReview:        /'

if [ "$negative" -eq 1 ]; then
  at="requested_token_type=$access_type"
  echo "--- must fail:"
  if [ -n "$other_sa" ]; then
    sa_token "$other_ns" "$other_sa" "$T/other"
    echo "another agent ($other_sa) exchanges the intermediate:  $(exchange "$T/other" "$T/intermediate" "$T/x" "audience=$AGENT_EXCHANGE_AUDIENCE" "$at")"
  fi
  if [ -s "$T/user-plain" ]; then
    echo "broker exchanges a token without agent-delegation:    $(exchange "$T/broker" "$T/user-plain" "$T/x" "audience=$agent_client" "$at")"
  fi
  echo "broker asks for the final audience directly:          $(exchange "$T/broker" "$T/user" "$T/x" "audience=$AGENT_EXCHANGE_AUDIENCE" "$at")"
  echo "agent exchanges the person's token itself:            $(exchange "$T/agent" "$T/user" "$T/x" "audience=$AGENT_EXCHANGE_AUDIENCE" "$at")"
  echo "agent asks for another agent's audience:              $(exchange "$T/agent" "$T/intermediate" "$T/x" "audience=agent-${other_ns:-x}-${other_sa:-x}" "$at")"
  echo "agent asks for a refresh token:                       $(exchange "$T/agent" "$T/intermediate" "$T/x" "audience=$AGENT_EXCHANGE_AUDIENCE" "requested_token_type=urn:ietf:params:oauth:token-type:refresh_token")"
  echo "--- allowed by Keycloak; shown so they are known (lifetime never exceeds the person's token):"
  if [ -n "$other_sa" ]; then
    echo "broker asks for two agents at once:                   $(exchange "$T/broker" "$T/user" "$T/x" "audience=$agent_client" "audience=agent-${other_ns}-${other_sa}" "$at") aud=$(claims "$T/x" | jq -c .aud 2>/dev/null)"
  fi
  echo "agent re-exchanges its own final token:               $(exchange "$T/agent" "$T/final" "$T/x" "audience=$AGENT_EXCHANGE_AUDIENCE" "$at") ttl=$(claims "$T/x" | jq -c .ttl 2>/dev/null)"
fi
