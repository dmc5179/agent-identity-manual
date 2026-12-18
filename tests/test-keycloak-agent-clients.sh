#!/usr/bin/env bash
# Offline contract tests for keycloak-agent-clients.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d "${TMPDIR:-/tmp}/agent-clients-test.XXXXXX")"
# Invoked indirectly by the EXIT trap.
# shellcheck disable=SC2329
cleanup() { rm -rf -- "$TMP"; }
trap cleanup EXIT
SCRIPT="$PWD/keycloak-agent-clients.sh"

FAILURES=0
CASES=()
ok() { printf '  PASS %s\n' "$*"; CASES+=("$*"); }
fail() {
  printf '  FAIL %s\n' "$*"
  [ ! -s "$TMP/err" ] || sed 's/^/    /' "$TMP/err"
  FAILURES=$((FAILURES + 1))
}

mkdir -p "$TMP/bin" "$TMP/run"
cat > "$TMP/bin/kcadm.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
verb="$1"; endpoint="$2"; shift 2
log="${FAKE_WRITE_LOG:?}"
if [ "$verb" = create ] || [ "$verb" = update ]; then
  payload=""
  while [ $# -gt 0 ]; do
    if [ "$1" = -f ] && [ "${2:-}" = - ]; then payload="$(cat)"; break; fi
    shift
  done
  printf '%s %s|%s\n' "$verb" "$endpoint" "$(jq -c . <<<"$payload")" >> "$log"
  exit 0
fi
if [ "$verb" = delete ]; then printf 'delete %s|\n' "$endpoint" >> "$log"; exit 0; fi
[ "$verb" = get ] || exit 2
# Like oc exec -i, swallow stdin on reads, to prove no loop depends on stdin.
[ "${FAKE_EAT_STDIN:-0}" = 0 ] || cat >/dev/null
case "$endpoint" in
  serverinfo)
    jq -nc --arg version "${FAKE_VERSION:-26.6.9}" --arg idps "${FAKE_IDP_TYPES:-kubernetes spiffe}" \
      '{systemInfo:{version:$version},identityProviders:[$idps | splits(" ") | {id:.}]}' ;;
  realms/*/default-default-client-scopes) printf '%s\n' '[]' ;;
  realms/*)
    printf '%s\n' '{"clientAuthenticationFlow":"clients"}' ;;
  identity-provider/instances)
    if [ "${FAKE_IDP_STATE:-missing}" = correct ]; then
      if [ "$AGENT_CLIENT_AUTH" = kubernetes ]; then
        jq -nc --arg alias "k8s-$CLUSTER_NAME" --arg issuer "$KUBERNETES_SA_ISSUER" \
          '[{alias:$alias,providerId:"kubernetes",hideOnLogin:true,config:{issuer:$issuer,unowned:"keep"}}]'
      else
        key=trustDomain; case "${FAKE_VERSION:-26.6.9}" in 26.4.*) key=issuer;; esac
        jq -nc --arg bundle "${SPIRE_JWT_ISSUER%/}/keys" --arg key "$key" \
          --arg trust "spiffe://$TRUST_DOMAIN" \
          '[{alias:"spiffe",providerId:"spiffe",hideOnLogin:true,config:({bundleEndpoint:$bundle,unowned:"keep"}+{($key):$trust})}]'
      fi
    else
      printf '%s\n' '[]'
    fi ;;
  authentication/flows/clients/executions)
    if [ "${FAKE_FLOW_STATE:-good}" != good ]; then printf '%s\n' '[]'
    else printf '%s\n' '[{"id":"stock-1","providerId":"client-secret","requirement":"ALTERNATIVE"},{"id":"fed-1","providerId":"federated-jwt","requirement":"ALTERNATIVE"}]'; fi ;;
  authentication/flows)
    case "${FAKE_FLOW_STATE:-good}" in
      reuse-*) printf '%s\n' '[{"alias":"clients","providerId":"client-flow"},{"alias":"clients-federated","providerId":"client-flow"}]' ;;
      *)
        if grep -q '^create authentication/flows/clients/copy|' "$log" 2>/dev/null; then
          printf '%s\n' '[{"alias":"clients","providerId":"client-flow"},{"alias":"clients-federated","providerId":"client-flow"}]'
        else
          printf '%s\n' '[{"alias":"clients","providerId":"client-flow"}]'
        fi ;;
    esac ;;
  authentication/flows/clients-federated/executions)
    if [ "${FAKE_FLOW_STATE:-}" = reuse-good ]; then
      printf '%s\n' '[{"providerId":"client-secret"},{"providerId":"client-jwt"},{"providerId":"client-secret-jwt"},{"providerId":"client-x509"},{"id":"fed-r","providerId":"federated-jwt","requirement":"ALTERNATIVE"}]'
    elif [ "${FAKE_FLOW_STATE:-}" = reuse-bad ]; then
      printf '%s\n' '[{"providerId":"client-secret"}]'
    elif grep -q '^create authentication/flows/clients-federated/executions/execution|' "$log" 2>/dev/null; then
      printf '%s\n' '[{"id":"fed-new","providerId":"federated-jwt","requirement":"DISABLED"}]'
    else
      printf '%s\n' '[]'
    fi ;;
  clients/*/protocol-mappers/models)
    case "${FAKE_MAPPERS:-none}" in
      foreign) printf '%s\n' '[{"id":"m1","name":"hardcoded-role","protocolMapper":"oidc-hardcoded-role-mapper","config":{}}]' ;;
      stale) printf '%s\n' '[{"id":"m2","name":"aud-oc-cli","protocolMapper":"oidc-audience-mapper","config":{"included.client.audience":"oc-cli"}}]' ;;
      handaud) printf '%s\n' '[{"id":"m3","name":"aud-legacy-billing","protocolMapper":"oidc-audience-mapper","config":{"included.client.audience":"legacy-billing"}}]' ;;
      *) printf '%s\n' '[]' ;;
    esac ;;
  client-scopes)
    if [ "${FAKE_SCOPE_STATE:-missing}" = default ]; then printf '%s\n' '[{"id":"cs1","name":"agent-delegation","description":"x, managed by keycloak-agent-clients.sh"}]'
    elif [ "${FAKE_SCOPE_STATE:-missing}" = foreign ]; then printf '%s\n' '[{"id":"cs1","name":"agent-delegation","description":"made by hand"}]'
    elif grep -q '^create client-scopes|' "$log" 2>/dev/null; then printf '%s\n' '[{"id":"cs-new","name":"agent-delegation","description":"x, managed by keycloak-agent-clients.sh"}]'
    else printf '%s\n' '[]'; fi ;;
  client-scopes/*/protocol-mappers/models) printf '%s\n' '[]' ;;
  clients/agent-uuid/optional-client-scopes)
    if [ "${FAKE_OPTIONAL:-none}" = some ]; then printf '%s\n' '[{"id":"o1","name":"offline_access"}]'; else printf '%s\n' '[]'; fi ;;
  clients/occli-uuid/default-client-scopes)
    if [ "${FAKE_SCOPE_STATE:-missing}" = default ]; then printf '%s\n' '[{"id":"cs1","name":"agent-delegation"}]'; else printf '%s\n' '[]'; fi ;;
  clients/*/optional-client-scopes) printf '%s\n' '[]' ;;
  clients/*/scope-mappings)
    if [ "${FAKE_MAPPINGS:-none}" = some ]; then printf '%s\n' '{"realmMappings":[{"name":"admin"}]}'
    else printf '%s\n' '{}'; fi ;;
  clients/*/default-client-scopes)
    if [ "${FAKE_SCOPES:-good}" = bad ]; then printf '%s\n' '[{"name":"roles"},{"name":"microprofile-jwt"}]'
    else jq -nc '[("web-origins","acr","roles","profile","basic","email") | {name:.}]'; fi ;;
  clients)
    { case "${FAKE_CLIENT_STATE:-missing}" in
      missing) printf '%s\n' '[]' ;;
      collision)
        jq -nc --arg sub "${FAKE_SUBJECT:?}" '[{id:"other-uuid",clientId:"other-client",attributes:{"jwt.credential.sub":$sub}}]' ;;
      wrong)
        jq -nc --arg cid "agent-agent-id-test-agent-a" \
          '[{id:"agent-uuid",clientId:$cid,description:"agent agent-id-test/agent-a, managed by keycloak-agent-clients.sh",publicClient:true,protocol:"openid-connect",clientAuthenticatorType:"client-secret",fullScopeAllowed:true,standardFlowEnabled:true,implicitFlowEnabled:true,directAccessGrantsEnabled:true,serviceAccountsEnabled:true,defaultClientScopes:[],attributes:{unowned:"keep"}}]' ;;
      unmanaged)
        jq -nc '[{id:"agent-uuid",clientId:"agent-agent-id-test-agent-a",description:"made by hand",attributes:{}}]' ;;
      rebind)
        jq -nc '[{id:"agent-uuid",clientId:"agent-agent-id-test-agent-a",description:"agent x/y, managed by keycloak-agent-clients.sh",attributes:{"jwt.credential.sub":"system:serviceaccount:other:agent-a"}}]' ;;
      correct)
        if [ "$AGENT_CLIENT_AUTH" = kubernetes ]; then
          alias="k8s-$CLUSTER_NAME"; sub="system:serviceaccount:agent-id-test:agent-a"
        else
          alias=spiffe; sub="spiffe://$TRUST_DOMAIN/ns/agent-id-test/sa/agent-a"
        fi
        jq -nc --arg alias "$alias" --arg sub "$sub" \
          '[{id:"agent-uuid",clientId:"agent-agent-id-test-agent-a",description:"agent agent-id-test/agent-a, managed by keycloak-agent-clients.sh",publicClient:false,protocol:"openid-connect",clientAuthenticatorType:"federated-jwt",fullScopeAllowed:false,standardFlowEnabled:false,implicitFlowEnabled:false,directAccessGrantsEnabled:false,serviceAccountsEnabled:false,defaultClientScopes:["web-origins","acr","roles","profile","basic","email"],attributes:{"jwt.credential.issuer":$alias,"jwt.credential.sub":$sub,"oauth2.device.authorization.grant.enabled":"false","oidc.ciba.grant.enabled":"false","standard.token.exchange.enabled":"false","standard.token.exchange.enableRefreshRequestedTokenType":"NO","standard.token.exchange.allowTokenExpirationAfterSubjectTokenExpiration":"false",unowned:"keep"}}]' ;;
    esac; } | jq -c '. + [{id: "occli-uuid", clientId: "oc-cli", publicClient: true}]' ;;
  *) echo "fake kcadm: unhandled get $endpoint" >&2; exit 2 ;;
esac
STUB
chmod +x "$TMP/bin/kcadm.sh"

write_vars() {
  auth="$1"
  cat > "$TMP/run/vars.env" <<EOF
AGENT_CLIENT_AUTH=$auth
KEYCLOAK_ISSUER=https://keycloak.example.test/realms/agents
TRUST_DOMAIN=example.test
SPIRE_JWT_ISSUER=https://spire.example.test
KUBERNETES_SA_ISSUER=https://kubernetes.default.svc
CLUSTER_NAME=test-cluster
EOF
}
write_inventory() {
  printf '%s\n' '{"agents":[{"namespace":"agent-id-test","serviceAccount":"agent-a"}]}' > "$TMP/agents.json"
}
run_script() {
  (cd "$TMP/run" && PATH="$TMP/bin:$PATH" FAKE_WRITE_LOG="$TMP/writes" "$SCRIPT" agents \
    --inventory "$TMP/agents.json" "$@")
}
reset_log() { : > "$TMP/writes"; }
expect_no_writes() { [ ! -s "$TMP/writes" ]; }

write_vars kubernetes; write_inventory; reset_log
if run_script --dry-run >"$TMP/out" 2>"$TMP/err" && expect_no_writes \
    && grep -q 'PLAN create identity provider k8s-test-cluster' "$TMP/out" \
    && grep -q 'PLAN create client agent-agent-id-test-agent-a' "$TMP/out"; then
  ok "dry-run performs all reads and makes zero writes"
else fail "dry-run"; fi

reset_log
if run_script >"$TMP/out" 2>"$TMP/err" \
    && grep -q '"providerId":"kubernetes"' "$TMP/writes" \
    && grep -q '"issuer":"https://kubernetes.default.svc"' "$TMP/writes" \
    && grep -q '"jwt.credential.sub":"system:serviceaccount:agent-id-test:agent-a"' "$TMP/writes"; then
  ok "kubernetes mode writes the issuer and ServiceAccount subject"
else fail "kubernetes mode payload"; fi

for version in 26.4.18 26.6.9; do
  write_vars spiffe; reset_log
  if FAKE_VERSION="$version" run_script >"$TMP/out" 2>"$TMP/err" \
      && grep -q '"bundleEndpoint":"https://spire.example.test/keys"' "$TMP/writes" \
      && grep -q '"jwt.credential.sub":"spiffe://example.test/ns/agent-id-test/sa/agent-a"' "$TMP/writes"; then
    if [ "$version" = 26.4.18 ]; then key=issuer; else key=trustDomain; fi
    if grep -q "\"$key\":\"spiffe://example.test\"" "$TMP/writes"; then
      ok "spiffe mode $version writes $key and the SPIFFE subject"
    else fail "spiffe $version trust-domain key"; fi
  else fail "spiffe $version payload"; fi
done

write_vars kubernetes; reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=wrong run_script >"$TMP/out" 2>"$TMP/err" \
    && grep -q '^update clients/agent-uuid|' "$TMP/writes" \
    && ! grep -q '^create clients|' "$TMP/writes" \
    && grep -q '"unowned":"keep"' "$TMP/writes"; then
  ok "existing client is updated without create and keeps unrelated attributes"
else fail "existing-client update"; fi

reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct run_script >"$TMP/out" 2>"$TMP/err" \
    && expect_no_writes && grep -q 'client agent-agent-id-test-agent-a (agent-uuid): OK' "$TMP/out"; then
  ok "an already-correct second run makes no client or IdP writes"
else fail "already-correct idempotency"; fi

reset_log
if FAKE_FLOW_STATE=missing run_script >"$TMP/out" 2>"$TMP/err"; then
  fail "missing federated-jwt unexpectedly succeeded"
elif expect_no_writes && grep -q -- '--fix-client-auth-flow' "$TMP/err"; then
  ok "missing federated-jwt fails without the flag and makes no writes"
else fail "missing federated-jwt failure behavior"; fi

reset_log
if FAKE_FLOW_STATE=missing run_script --fix-client-auth-flow >"$TMP/out" 2>"$TMP/err" \
    && grep -q '^create authentication/flows/clients/copy|' "$TMP/writes" \
    && grep -q '^create authentication/flows/clients-federated/executions/execution|' "$TMP/writes" \
    && grep -q '^update authentication/flows/executions/fed-new|' "$TMP/writes" \
    && grep -q '^update realms/agents|' "$TMP/writes" \
    && grep -q 'WARNING: confidential sign-in clients' "$TMP/out"; then
  ok "flow repair copies, adds, sets ALTERNATIVE, binds, and warns"
else fail "flow repair calls"; fi

invalid_case() {
  name="$1"; json="$2"
  printf '%s\n' "$json" > "$TMP/agents.json"; reset_log
  if run_script >"$TMP/out" 2>"$TMP/err"; then fail "$name inventory unexpectedly succeeded"
  elif expect_no_writes && grep -q 'invalid inventory' "$TMP/err"; then ok "$name inventory is rejected"
  else fail "$name inventory rejection"; fi
}
invalid_case "default ServiceAccount" '{"agents":[{"namespace":"good","serviceAccount":"default"}]}'
invalid_case "duplicate pair" '{"agents":[{"namespace":"good","serviceAccount":"agent-a"},{"namespace":"good","serviceAccount":"agent-a"}]}'
invalid_case "bad DNS-1123 name" '{"agents":[{"namespace":"Bad_Name","serviceAccount":"agent-a"}]}'

write_inventory; reset_log
if FAKE_CLIENT_STATE=collision FAKE_SUBJECT=system:serviceaccount:agent-id-test:agent-a \
    run_script >"$TMP/out" 2>"$TMP/err"; then
  fail "duplicate federated subject unexpectedly succeeded"
elif grep -q 'already used by client other-client' "$TMP/err" \
    && ! grep -q '^create clients|' "$TMP/writes"; then
  ok "a subject already used by another client is refused"
else fail "duplicate federated subject rejection"; fi

for state in unmanaged rebind; do
  write_inventory; reset_log
  if FAKE_CLIENT_STATE=$state run_script >"$TMP/out" 2>"$TMP/err"; then fail "$state client unexpectedly succeeded"
  elif expect_no_writes && grep -q "refusing client agent-agent-id-test-agent-a" "$TMP/err"; then ok "$state existing client is refused before any write"
  else fail "$state client refusal"; fi
done
invalid_case "client-id collision (a-b/c vs a/b-c)" '{"agents":[{"namespace":"a-b","serviceAccount":"c"},{"namespace":"a","serviceAccount":"b-c"}]}'
write_inventory; reset_log
if FAKE_CLIENT_STATE=collision FAKE_SUBJECT=system:serviceaccount:agent-id-test:agent-a run_script >/dev/null 2>&1 || true; expect_no_writes; then
  ok "a subject collision makes no writes at all (identity provider included)"
else fail "subject collision wrote something"; fi

for case_ in "FAKE_MAPPINGS=some:role scope mappings" "FAKE_SCOPES=bad:default client scopes"; do
  setting="${case_%%:*}"; label="${case_#*:}"; write_inventory; reset_log
  if (export "${setting?}"; FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct run_script) >"$TMP/out" 2>"$TMP/err"; then
    fail "$label unexpectedly succeeded"
  elif expect_no_writes && grep -q 'refusing client agent-agent-id-test-agent-a' "$TMP/err"; then
    ok "a managed client with unexpected $label is refused before any write"
  else fail "$label refusal"; fi
done

write_inventory; reset_log
if FAKE_IDP_STATE=correct FAKE_FLOW_STATE=reuse-bad run_script --fix-client-auth-flow >"$TMP/out" 2>"$TMP/err"; then
  fail "reuse of a stripped clients-federated flow unexpectedly succeeded"
elif expect_no_writes && grep -q 'lacks the stock executions' "$TMP/err"; then
  ok "an existing clients-federated flow without the stock executions is not bound"
else fail "stripped clients-federated refusal"; fi

reset_log
if FAKE_FLOW_STATE=reuse-good run_script --fix-client-auth-flow >"$TMP/out" 2>"$TMP/err" \
    && ! grep -q '^create authentication/flows/clients/copy|' "$TMP/writes" \
    && grep -q '^update realms/agents|' "$TMP/writes"; then
  ok "an existing complete clients-federated flow is reused and bound"
else fail "complete clients-federated reuse"; fi

reset_log
if run_script >"$TMP/out" 2>"$TMP/err" \
    && grep -q '"oauth2.device.authorization.grant.enabled":"false"' "$TMP/writes" \
    && grep -q '"oidc.ciba.grant.enabled":"false"' "$TMP/writes" \
    && grep -q '"standard.token.exchange.enabled":"false"' "$TMP/writes"; then
  ok "attribute-backed grants are written as off"
else fail "attribute-backed grants"; fi

reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=wrong run_script >"$TMP/out" 2>"$TMP/err" \
    && ! grep -q 'defaultClientScopes' "$TMP/writes"; then
  ok "client updates leave scope lists out (an update cannot change them)"
else fail "update payload carries scope lists"; fi

invalid_case "trailing newline in a name" '{"agents":[{"namespace":"good\n","serviceAccount":"agent-a"}]}'

write_inventory; reset_log
if (cd "$TMP/run" && PATH="$TMP/bin:$PATH" FAKE_WRITE_LOG="$TMP/writes" "$SCRIPT" 'agents/../master' \
    --inventory "$TMP/agents.json") >"$TMP/out" 2>"$TMP/err"; then fail "bad realm name unexpectedly accepted"
elif expect_no_writes && grep -q 'realm name must match' "$TMP/err"; then ok "a realm name with a slash is rejected"
else fail "bad realm name rejection"; fi

write_vars spiffe; write_inventory; reset_log
if FAKE_IDP_TYPES=kubernetes run_script >"$TMP/out" 2>"$TMP/err"; then fail "missing spiffe provider unexpectedly accepted"
elif expect_no_writes && grep -q 'does not offer the spiffe identity provider' "$TMP/err"; then
  ok "a Keycloak without the selected identity provider type is refused before any write"
else fail "identity provider type preflight"; fi

write_vars kubernetes
write_broker_inventory() {
  printf '%s\n' '{"broker":{"namespace":"agent-id-test","serviceAccount":"agent-broker"},"agents":[{"namespace":"agent-id-test","serviceAccount":"agent-a"}]}' > "$TMP/agents.json"
}
write_broker_inventory; reset_log
if run_script --dry-run >"$TMP/out" 2>"$TMP/err" && expect_no_writes \
    && grep -q 'PLAN create client broker-agent-id-test-agent-broker' "$TMP/out" \
    && grep -q 'PLAN create client scope agent-delegation' "$TMP/out" \
    && grep -q 'PLAN update client oc-cli: add optional scope agent-delegation' "$TMP/out"; then
  ok "delegation dry-run plans the broker, the scope and the oc-cli optional scope with zero writes"
else fail "delegation dry-run"; fi

reset_log
if run_script >"$TMP/out" 2>"$TMP/err" \
    && grep '^create clients|' "$TMP/writes" | grep '"clientId":"broker-agent-id-test-agent-broker"' \
       | grep -q '"included.client.audience":"agent-agent-id-test-agent-a"' \
    && grep '^create clients|' "$TMP/writes" | grep '"clientId":"agent-agent-id-test-agent-a"' \
       | grep '"standard.token.exchange.enabled":"true"' | grep -q '"included.client.audience":"oc-cli"' \
    && grep '^create client-scopes|' "$TMP/writes" | grep -q '"included.client.audience":"broker-agent-id-test-agent-broker"' \
    && grep -q '^update clients/occli-uuid/optional-client-scopes/cs-new|' "$TMP/writes"; then
  ok "delegation creates the broker and agent audience mappers, turns exchange on, and offers the scope on oc-cli"
else fail "delegation create"; fi

reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct run_script >"$TMP/out" 2>"$TMP/err" \
    && grep '^update clients/agent-uuid|' "$TMP/writes" | grep -q '"standard.token.exchange.enabled":"true"' \
    && ! grep '^update clients/agent-uuid|' "$TMP/writes" | grep -q protocolMappers \
    && grep -q '^create clients/agent-uuid/protocol-mappers/models|.*"included.client.audience":"oc-cli"' "$TMP/writes"; then
  ok "an existing agent gains exchange and its audience mapper through the mapper endpoint"
else fail "delegation on an existing agent"; fi

printf '%s\n' '{"broker":{"namespace":"agent-id-test","serviceAccount":"agent-a"},"agents":[{"namespace":"agent-id-test","serviceAccount":"agent-a"}]}' > "$TMP/agents.json"; reset_log
if run_script >"$TMP/out" 2>"$TMP/err"; then fail "broker that is also an agent unexpectedly accepted"
elif expect_no_writes && grep -q 'not also an agent' "$TMP/err"; then ok "a broker that is also an agent is rejected"
else fail "broker-is-agent rejection"; fi

write_broker_inventory; reset_log
if (export AGENT_EXCHANGE_AUDIENCE=no-such-client; run_script) >"$TMP/out" 2>"$TMP/err"; then fail "missing exchange audience accepted"
elif expect_no_writes && grep -q 'client no-such-client' "$TMP/err"; then ok "a missing AGENT_EXCHANGE_AUDIENCE client is refused before any write"
else fail "missing exchange audience refusal"; fi

reset_log
if FAKE_SCOPE_STATE=foreign run_script >"$TMP/out" 2>"$TMP/err"; then fail "hand-made agent-delegation scope accepted"
elif expect_no_writes && grep -q 'client scope agent-delegation exists but was not created' "$TMP/err"; then ok "a hand-made agent-delegation scope is refused before any write"
else fail "foreign scope refusal"; fi

write_inventory; reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct FAKE_MAPPERS=foreign run_script >"$TMP/out" 2>"$TMP/err"; then fail "foreign mapper accepted"
elif expect_no_writes && grep -q 'protocol mappers this script did not set (hardcoded-role)' "$TMP/err"; then ok "a client with a mapper this script did not set is refused before any write"
else fail "foreign mapper refusal"; fi

reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct FAKE_MAPPERS=stale run_script >"$TMP/out" 2>"$TMP/err" \
    && grep -q '^delete clients/agent-uuid/protocol-mappers/models/m2|' "$TMP/writes"; then
  ok "an audience mapper no longer wanted is deleted"
else fail "stale mapper delete"; fi

reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct FAKE_MAPPERS=handaud run_script >"$TMP/out" 2>"$TMP/err"; then fail "hand-added aud mapper accepted"
elif expect_no_writes && grep -q 'did not set (aud-legacy-billing)' "$TMP/err"; then ok "a hand-added aud-* mapper for an unmanaged client is refused, not deleted"
else fail "hand-added aud mapper refusal"; fi

printf '%s\n' '{"broker":{"namespace":"agent-id-test","serviceAccount":"agent-broker"},"agents":[{"namespace":"agent-id-test","serviceAccount":"agent-a"},{"namespace":"agent-id-test","serviceAccount":"agent-b"}]}' > "$TMP/agents.json"; reset_log
if FAKE_EAT_STDIN=1 FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct run_script --dry-run </dev/null >"$TMP/out" 2>"$TMP/err" \
    && grep -q 'client agent-agent-id-test-agent-a\|PLAN update client agent-agent-id-test-agent-a' "$TMP/out" \
    && grep -q 'PLAN create client agent-agent-id-test-agent-b' "$TMP/out" \
    && grep -q 'PLAN update client oc-cli' "$TMP/out"; then
  ok "every inventory entry is handled even when kcadm reads stdin (as oc exec -i does)"
else fail "loop stdin"; fi

write_inventory; reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct FAKE_OPTIONAL=some run_script >"$TMP/out" 2>"$TMP/err"; then fail "optional scope accepted"
elif expect_no_writes && grep -q 'it has optional client scopes' "$TMP/err"; then ok "a managed client with optional client scopes is refused before any write"
else fail "optional scope refusal"; fi

printf '%s\n' '{"agents":[{"namespace":"agent-id-test","serviceAccount":"agent-b"}]}' > "$TMP/agents.json"; reset_log
if FAKE_IDP_STATE=correct FAKE_CLIENT_STATE=correct run_script --dry-run >"$TMP/out" 2>"$TMP/err" \
    && grep -q 'WARNING: client agent-agent-id-test-agent-a was made by this script but is not in the inventory' "$TMP/err"; then
  ok "a managed client dropped from the inventory is reported"
else fail "orphan warning"; fi

write_broker_inventory; reset_log
if FAKE_SCOPE_STATE=default run_script >"$TMP/out" 2>"$TMP/err"; then fail "default-attached scope accepted"
elif expect_no_writes && grep -q 'is a default scope of client oc-cli' "$TMP/err"; then ok "agent-delegation attached as a default scope is refused before any write"
else fail "default scope refusal"; fi

reset_log
if (export DELEGATION_USER_CLIENTS=""; run_script) >"$TMP/out" 2>"$TMP/err" \
    && ! grep -q 'optional-client-scopes' "$TMP/writes" && grep -q 'DELEGATION_USER_CLIENTS is empty' "$TMP/err"; then
  ok "an empty DELEGATION_USER_CLIENTS attaches the scope nowhere, with a warning"
else fail "empty DELEGATION_USER_CLIENTS"; fi

reset_log
if run_script >"$TMP/out" 2>"$TMP/err" \
    && grep '^create clients|' "$TMP/writes" | grep -q '"standard.token.exchange.enableRefreshRequestedTokenType":"NO"'; then
  ok "refresh-token exchange is pinned off"
else fail "refresh pin"; fi

if [ "$FAILURES" -eq 0 ]; then
  printf 'PASS: %d offline cases\n' "${#CASES[@]}"
  printf '  - %s\n' "${CASES[@]}"
  exit 0
fi
echo "FAIL: $FAILURES case(s)"
exit 1
