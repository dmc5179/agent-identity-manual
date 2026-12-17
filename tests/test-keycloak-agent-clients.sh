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
[ "$verb" = get ] || exit 2
case "$endpoint" in
  serverinfo)
    jq -nc --arg version "${FAKE_VERSION:-26.6.9}" --arg idps "${FAKE_IDP_TYPES:-kubernetes spiffe}" \
      '{systemInfo:{version:$version},identityProviders:[$idps | splits(" ") | {id:.}]}' ;;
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
  clients/*/scope-mappings)
    if [ "${FAKE_MAPPINGS:-none}" = some ]; then printf '%s\n' '{"realmMappings":[{"name":"admin"}]}'
    else printf '%s\n' '{}'; fi ;;
  clients/*/default-client-scopes)
    if [ "${FAKE_SCOPES:-good}" = bad ]; then printf '%s\n' '[{"name":"roles"},{"name":"microprofile-jwt"}]'
    else jq -nc '[("web-origins","acr","roles","profile","basic","email") | {name:.}]'; fi ;;
  clients)
    case "${FAKE_CLIENT_STATE:-missing}" in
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
          '[{id:"agent-uuid",clientId:"agent-agent-id-test-agent-a",description:"agent agent-id-test/agent-a, managed by keycloak-agent-clients.sh",publicClient:false,protocol:"openid-connect",clientAuthenticatorType:"federated-jwt",fullScopeAllowed:false,standardFlowEnabled:false,implicitFlowEnabled:false,directAccessGrantsEnabled:false,serviceAccountsEnabled:false,defaultClientScopes:["web-origins","acr","roles","profile","basic","email"],attributes:{"jwt.credential.issuer":$alias,"jwt.credential.sub":$sub,"oauth2.device.authorization.grant.enabled":"false","oidc.ciba.grant.enabled":"false","standard.token.exchange.enabled":"false",unowned:"keep"}}]' ;;
    esac ;;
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

if [ "$FAILURES" -eq 0 ]; then
  printf 'PASS: %d offline cases\n' "${#CASES[@]}"
  printf '  - %s\n' "${CASES[@]}"
  exit 0
fi
echo "FAIL: $FAILURES case(s)"
exit 1
