#!/usr/bin/env bash
# Manage one secretless Keycloak client for each agent ServiceAccount.
set -euo pipefail

usage() {
  echo "usage: $0 <realm> [--inventory FILE] [--dry-run] [--login] [--fix-client-auth-flow]" >&2
  exit 1
}

[ $# -ge 1 ] || usage
realm="$1"; shift
[[ "$realm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "realm name must match [A-Za-z0-9._-]+" >&2; exit 1; }
inventory="agents.json"
dry_run=0
do_login=0
fix_flow=0
while [ $# -gt 0 ]; do
  case "$1" in
    --inventory)
      [ $# -ge 2 ] || { echo "--inventory needs a path" >&2; exit 1; }
      inventory="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --login) do_login=1; shift ;;
    --fix-client-auth-flow) fix_flow=1; shift ;;
    *) usage ;;
  esac
done

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
[ -f vars.env ] || { echo "vars.env is required" >&2; exit 1; }
[ -f "$inventory" ] || { echo "no such inventory file: $inventory" >&2; exit 1; }
# Read once: validation and both loops use this copy, so the file cannot change mid-run.
inventory_json="$(cat "$inventory")"
set -a
# shellcheck disable=SC1091
. ./vars.env
set +a
: "${AGENT_CLIENT_AUTH:?AGENT_CLIENT_AUTH is required in vars.env (kubernetes or spiffe)}"
case "$AGENT_CLIENT_AUTH" in
  kubernetes)
    : "${CLUSTER_NAME:?CLUSTER_NAME is required for kubernetes client authentication}"
    KUBERNETES_SA_ISSUER="${KUBERNETES_SA_ISSUER:-https://kubernetes.default.svc}"
    idp_alias="k8s-${CLUSTER_NAME}"
    ;;
  spiffe)
    : "${TRUST_DOMAIN:?TRUST_DOMAIN is required for spiffe client authentication}"
    : "${SPIRE_JWT_ISSUER:?SPIRE_JWT_ISSUER is required for spiffe client authentication}"
    idp_alias="spiffe"
    ;;
  *) echo "AGENT_CLIENT_AUTH must be kubernetes or spiffe" >&2; exit 1 ;;
esac

# --- kcadm: local, or inside the RHBK pod ------------------------------------
in_cluster=0
user_set_config=0
if [ -n "${KCADM_CONFIG:-}" ]; then user_set_config=1; fi
if [ -n "${KEYCLOAK_POD:-}" ] && [ -n "${KEYCLOAK_NAMESPACE:-}" ]; then
  in_cluster=1
  command -v oc >/dev/null || { echo "oc is required when KEYCLOAK_POD and KEYCLOAK_NAMESPACE are set" >&2; exit 1; }
  if [ "$user_set_config" -eq 0 ]; then KCADM_CONFIG="/tmp/kcadm-agent-clients.config"; fi
  echo "running kcadm inside pod $KEYCLOAK_POD (namespace $KEYCLOAK_NAMESPACE), kcadm config file: $KCADM_CONFIG"
  kcadm() { oc exec -i -n "$KEYCLOAK_NAMESPACE" "$KEYCLOAK_POD" -- /opt/keycloak/bin/kcadm.sh "$@" --config "$KCADM_CONFIG"; }
else
  command -v kcadm.sh >/dev/null || {
    echo "kcadm.sh is not on PATH and KEYCLOAK_POD/KEYCLOAK_NAMESPACE are not set." >&2
    echo "Log the admin in first with kcadm.sh config credentials, or set KEYCLOAK_POD and KEYCLOAK_NAMESPACE." >&2
    exit 1
  }
  if [ "$user_set_config" -eq 1 ]; then
    echo "using local kcadm with config file: $KCADM_CONFIG"
    kcadm() { kcadm.sh "$@" --config "$KCADM_CONFIG"; }
  else
    kcadm() { kcadm.sh "$@"; }
  fi
fi

cleanup_pod_config() {
  oc exec -n "$KEYCLOAK_NAMESPACE" "$KEYCLOAK_POD" -- rm -f "$KCADM_CONFIG" >/dev/null 2>&1 || true
}
if [ "$in_cluster" -eq 1 ]; then
  if [ "$do_login" -eq 1 ] || [ "$user_set_config" -eq 0 ]; then trap cleanup_pod_config EXIT; fi
fi

if [ "$do_login" -eq 1 ]; then
  if [ "$in_cluster" -eq 0 ]; then
    echo "--login works only in-cluster (set KEYCLOAK_POD and KEYCLOAK_NAMESPACE)" >&2
    exit 1
  fi
  secret="${KEYCLOAK_ADMIN_SECRET:-${KEYCLOAK_POD%-0}-initial-admin}"
  kuser="$(oc get secret "$secret" -n "$KEYCLOAK_NAMESPACE" -o jsonpath='{.data.username}' | base64 -d)"
  [ -n "$kuser" ] || { echo "secret $secret has no usable username key" >&2; exit 1; }
  echo "logging in as user '$kuser' from secret '$secret' (password is piped, never shown)"
  oc get secret "$secret" -n "$KEYCLOAK_NAMESPACE" -o jsonpath='{.data.password}' | base64 -d | \
    oc exec -i -n "$KEYCLOAK_NAMESPACE" "$KEYCLOAK_POD" -- bash -c 'read -r P; KC_CLI_PASSWORD="$P" /opt/keycloak/bin/kcadm.sh config credentials --config "$1" --server http://localhost:8080 --realm master --user "$2"' bash "$KCADM_CONFIG" "$kuser"
  echo "logged in. The kcadm config file $KCADM_CONFIG is removed from the pod when this run ends."
fi

plan_or_write() {
  action="$1"; endpoint="$2"; payload="${3:-}"
  if [ "$dry_run" -eq 1 ]; then
    echo "PLAN $action"
    return 0
  fi
  case "$action" in
    create*) kcadm create "$endpoint" -r "$realm" -f - <<<"$payload" >/dev/null ;;
    update*) kcadm update "$endpoint" -r "$realm" -f - <<<"$payload" >/dev/null ;;
    *) echo "internal error: unknown write action $action" >&2; exit 1 ;;
  esac
  echo "$action"
}

# (a) Read-only preflight and inventory validation.
if ! serverinfo="$(kcadm get serverinfo 2>/dev/null)"; then
  echo "Keycloak preflight failed: kcadm is not logged in or the server is unreachable. Log in with kcadm.sh config credentials." >&2
  exit 1
fi
server_version="$(jq -r '.systemInfo.version // .version // empty' <<<"$serverinfo")"
[ -n "$server_version" ] || { echo "Keycloak preflight failed: serverinfo did not contain a version" >&2; exit 1; }
echo "Keycloak version: $server_version"
# The kubernetes provider needs the kubernetes-service-accounts feature, the spiffe provider the
# spiffe feature (Technology Preview). Without it the identity provider create would fail late.
if ! jq -e --arg p "$AGENT_CLIENT_AUTH" 'any(.identityProviders[]?; .id == $p)' <<<"$serverinfo" >/dev/null; then
  echo "Keycloak does not offer the $AGENT_CLIENT_AUTH identity provider; enable its feature first" >&2
  exit 1
fi

if ! jq -e '
  type == "object" and (.agents | type == "array") and
  all(.agents[];
    (.namespace | type == "string" and (contains("\n") | not) and test("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" ) and length <= 63) and
    (.serviceAccount | type == "string" and (contains("\n") | not) and test("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" ) and length <= 63) and
    .serviceAccount != "default") and
  ([.agents[] | [.namespace, .serviceAccount]] as $pairs |
    ($pairs | length) == ($pairs | unique | length)) and
  all(.agents[]; ("agent-" + .namespace + "-" + .serviceAccount | length) <= 255) and
  # Hyphens are legal in both names, so namespace a-b/sa c and namespace a/sa b-c give the same
  # client id. Two entries must never map to one client.
  ([.agents[] | "agent-" + .namespace + "-" + .serviceAccount] as $ids |
    ($ids | length) == ($ids | unique | length))
' <<<"$inventory_json" >/dev/null; then
  echo "invalid inventory: expected unique DNS-1123 namespace/serviceAccount pairs that give unique client ids, no default ServiceAccount, and client ids no longer than 255 characters" >&2
  exit 1
fi

# Read the flow before any writes. A missing execution without explicit repair approval must
# leave the realm untouched.
realm_json="$(kcadm get "realms/$realm")"
flow_alias="$(jq -r '.clientAuthenticationFlow // empty' <<<"$realm_json")"
[ -n "$flow_alias" ] || { echo "realm $realm has no clientAuthenticationFlow" >&2; exit 1; }
flow_executions="$(kcadm get "authentication/flows/$flow_alias/executions" -r "$realm")"
if ! jq -e 'any(.[]?; .providerId == "federated-jwt")' <<<"$flow_executions" >/dev/null \
    && [ "$fix_flow" -eq 0 ]; then
  echo "client authentication flow '$flow_alias' has no federated-jwt execution; rerun with --fix-client-auth-flow to copy it to 'clients-federated', add the execution, and bind the realm" >&2
  exit 1
fi

# Check every agent against the existing clients before the first write, so that a refusal
# leaves the realm untouched. The loop in (d) repeats the cheap checks.
clients="$(kcadm get clients -r "$realm" -q first=0 -q max=10000)"
wanted_scopes='["acr","basic","email","profile","roles","web-origins"]'
while IFS= read -r agent; do
  namespace="$(jq -r .namespace <<<"$agent")"
  service_account="$(jq -r .serviceAccount <<<"$agent")"
  client_id="agent-${namespace}-${service_account}"
  if [ "$AGENT_CLIENT_AUTH" = kubernetes ]; then
    subject="system:serviceaccount:${namespace}:${service_account}"
  else
    subject="spiffe://${TRUST_DOMAIN}/ns/${namespace}/sa/${service_account}"
  fi
  problem="$(jq -r --arg sub "$subject" --arg cid "$client_id" '
    [([.[]? | select(.clientId != $cid and .attributes["jwt.credential.sub"] == $sub) | .clientId][0]
      // empty | "its federated subject is already used by client \(.)"),
    (.[]? | select(.clientId == $cid) |
      if ((.description // "") | endswith("managed by keycloak-agent-clients.sh") | not)
      then "it exists but was not created by this script (description lacks the managed-by marker)"
      elif ((.attributes["jwt.credential.sub"] // "") as $s | $s != "" and $s != $sub)
      then "it is bound to subject \(.attributes["jwt.credential.sub"]), not \($sub)"
      else empty end)] | .[0] // empty' <<<"$clients")"
  client_uuid="$(jq -r --arg cid "$client_id" '[.[]? | select(.clientId == $cid) | .id][0] // empty' <<<"$clients")"
  if [ -z "$problem" ] && [ -n "$client_uuid" ]; then
    # A client update does not change role scope mappings or default client scopes, so the
    # script cannot repair them. Refuse rather than report a client OK that carries extra roles.
    mappings="$(kcadm get "clients/$client_uuid/scope-mappings" -r "$realm")"
    if ! jq -e '((.realmMappings // []) | length) == 0 and ((.clientMappings // {}) | length) == 0' \
        <<<"$mappings" >/dev/null; then
      problem="it has role scope mappings; remove them by hand (Client scopes > Dedicated scope > Scope)"
    else
      scopes="$(kcadm get "clients/$client_uuid/default-client-scopes" -r "$realm")"
      if ! jq -e --argjson wanted "$wanted_scopes" '[.[]?.name] | sort == $wanted' <<<"$scopes" >/dev/null; then
        problem="its default client scopes are $(jq -c '[.[]?.name] | sort' <<<"$scopes"), not $wanted_scopes; fix them by hand"
      fi
    fi
  fi
  if [ -n "$problem" ]; then
    echo "refusing client $client_id: $problem. Nothing was changed." >&2
    exit 1
  fi
done < <(jq -c '.agents[]' <<<"$inventory_json")

# A clients-federated flow left by an earlier run, or made by hand, is bound only if it is a
# client flow that still holds the stock client authenticators; otherwise binding it could lock
# every confidential sign-in client out.
if ! jq -e 'any(.[]?; .providerId == "federated-jwt")' <<<"$flow_executions" >/dev/null; then
  all_flows="$(kcadm get authentication/flows -r "$realm")"
  if jq -e 'any(.[]?; .alias == "clients-federated")' <<<"$all_flows" >/dev/null; then
    if ! jq -e 'any(.[]?; .alias == "clients-federated" and .providerId == "client-flow")' <<<"$all_flows" >/dev/null; then
      echo "refusing to reuse flow clients-federated: it is not a client authentication flow. Nothing was changed." >&2
      exit 1
    fi
    reused_executions="$(kcadm get authentication/flows/clients-federated/executions -r "$realm")"
    missing="$(jq -r '[.[]?.providerId] as $have |
      ["client-secret","client-jwt","client-secret-jwt","client-x509"] - $have | join(" ")' <<<"$reused_executions")"
    if [ -n "$missing" ]; then
      echo "refusing to reuse flow clients-federated: it lacks the stock executions: $missing. Nothing was changed." >&2
      exit 1
    fi
  fi
fi

# (b) Create or reconcile the selected identity provider by alias.
idps="$(kcadm get identity-provider/instances -r "$realm")"
existing_idp="$(jq -c --arg alias "$idp_alias" '[.[]? | select(.alias == $alias)][0] // empty' <<<"$idps")"
if [ "$AGENT_CLIENT_AUTH" = kubernetes ]; then
  wanted_idp="$(jq -nc --arg alias "$idp_alias" --arg issuer "$KUBERNETES_SA_ISSUER" \
    '{alias:$alias,providerId:"kubernetes",hideOnLogin:true,config:{issuer:$issuer}}')"
else
  trust_key="trustDomain"
  case "$server_version" in 26.4.*) trust_key="issuer" ;; esac
  wanted_idp="$(jq -nc --arg alias "$idp_alias" --arg bundle "${SPIRE_JWT_ISSUER%/}/keys" \
    --arg key "$trust_key" --arg trust "spiffe://${TRUST_DOMAIN}" \
    '{alias:$alias,providerId:"spiffe",hideOnLogin:true,config:({bundleEndpoint:$bundle} + {($key):$trust})}')"
fi
if [ -z "$existing_idp" ]; then
  plan_or_write "create identity provider $idp_alias" identity-provider/instances "$wanted_idp"
else
  idp_payload="$(jq -c --argjson wanted "$wanted_idp" \
    '.providerId=$wanted.providerId | .hideOnLogin=$wanted.hideOnLogin | .config=((.config // {}) + $wanted.config)' <<<"$existing_idp")"
  if ! jq -e --argjson wanted "$wanted_idp" \
    '(.config // {}) as $config | .providerId == $wanted.providerId and
     .hideOnLogin == $wanted.hideOnLogin and
     all($wanted.config | to_entries[]; $config[.key] == .value)' \
    <<<"$existing_idp" >/dev/null; then
    plan_or_write "update identity provider $idp_alias" "identity-provider/instances/$idp_alias" "$idp_payload"
  else
    echo "identity provider $idp_alias: OK"
  fi
fi

# (c) Verify or repair the realm's client authentication flow.
if jq -e 'any(.[]?; .providerId == "federated-jwt")' <<<"$flow_executions" >/dev/null; then
  echo "client authentication flow $flow_alias: federated-jwt OK"
else
  all_flows="$(kcadm get authentication/flows -r "$realm")"
  target_exists=1
  if ! jq -e 'any(.[]?; .alias == "clients-federated")' <<<"$all_flows" >/dev/null; then
    target_exists=0
    copy_payload='{"newName":"clients-federated"}'
    plan_or_write "create flow clients-federated by copying $flow_alias" "authentication/flows/$flow_alias/copy" "$copy_payload"
  else
    echo "client authentication flow clients-federated: reusing existing flow"
  fi
  if [ "$target_exists" -eq 0 ] && [ "$dry_run" -eq 1 ]; then
    target_executions='[]'
  else
    target_executions="$(kcadm get authentication/flows/clients-federated/executions -r "$realm")"
  fi
  execution_id="$(jq -r '[.[]? | select(.providerId == "federated-jwt") | .id][0] // empty' <<<"$target_executions")"
  if [ -z "$execution_id" ]; then
    plan_or_write "create federated-jwt execution in clients-federated" \
      authentication/flows/clients-federated/executions/execution '{"provider":"federated-jwt"}'
    if [ "$dry_run" -eq 1 ]; then
      echo "PLAN update federated-jwt execution requirement ALTERNATIVE"
    else
      target_executions="$(kcadm get authentication/flows/clients-federated/executions -r "$realm")"
      execution_id="$(jq -r '[.[]? | select(.providerId == "federated-jwt") | .id][0] // empty' <<<"$target_executions")"
      [ -n "$execution_id" ] || { echo "federated-jwt execution was created but could not be read back" >&2; exit 1; }
      plan_or_write "update federated-jwt execution requirement ALTERNATIVE" \
        "authentication/flows/executions/$execution_id" '{"requirement":"ALTERNATIVE"}'
    fi
  elif ! jq -e --arg id "$execution_id" '.[] | select(.id == $id) | .requirement == "ALTERNATIVE"' <<<"$target_executions" >/dev/null; then
    plan_or_write "update federated-jwt execution requirement ALTERNATIVE" \
      "authentication/flows/executions/$execution_id" '{"requirement":"ALTERNATIVE"}'
  fi
  if [ "$flow_alias" != clients-federated ]; then
    plan_or_write "update realm clientAuthenticationFlow clients-federated" "realms/$realm" \
      '{"clientAuthenticationFlow":"clients-federated"}'
  fi
  echo "WARNING: confidential sign-in clients now use clients-federated; test console and dashboard sign-in."
fi

# (d) Reconcile one confidential, zero-grant client per inventory entry.
clients="$(kcadm get clients -r "$realm" -q first=0 -q max=10000)"
while IFS= read -r agent; do
  namespace="$(jq -r .namespace <<<"$agent")"
  service_account="$(jq -r .serviceAccount <<<"$agent")"
  client_id="agent-${namespace}-${service_account}"
  if [ "$AGENT_CLIENT_AUTH" = kubernetes ]; then
    subject="system:serviceaccount:${namespace}:${service_account}"
  else
    subject="spiffe://${TRUST_DOMAIN}/ns/${namespace}/sa/${service_account}"
  fi
  collision="$(jq -r --arg sub "$subject" --arg cid "$client_id" \
    '[.[]? | select(.clientId != $cid and .attributes["jwt.credential.sub"] == $sub) | .clientId][0] // empty' <<<"$clients")"
  if [ -n "$collision" ]; then
    echo "refusing client $client_id: its federated subject is already used by client $collision" >&2
    exit 1
  fi
  # Attribute names from FederatedJWTClientAuthenticator (Keycloak 26.6.9):
  # JWT_CREDENTIAL_ISSUER_KEY and JWT_CREDENTIAL_SUBJECT_KEY.
  wanted_client="$(jq -nc --arg cid "$client_id" --arg alias "$idp_alias" --arg sub "$subject" \
    --arg description "agent ${namespace}/${service_account}, managed by keycloak-agent-clients.sh" \
    '{clientId:$cid,description:$description,publicClient:false,protocol:"openid-connect",
      clientAuthenticatorType:"federated-jwt",fullScopeAllowed:false,
      standardFlowEnabled:false,implicitFlowEnabled:false,directAccessGrantsEnabled:false,
      serviceAccountsEnabled:false,
      defaultClientScopes:["web-origins","acr","roles","profile","basic","email"],
      optionalClientScopes:[],
      # Grants that live in attributes, not top-level fields: set off and compare them too.
      attributes:{"jwt.credential.issuer":$alias,"jwt.credential.sub":$sub,
        "oauth2.device.authorization.grant.enabled":"false","oidc.ciba.grant.enabled":"false",
        "standard.token.exchange.enabled":"false"}}')"
  existing_client="$(jq -c --arg cid "$client_id" '[.[]? | select(.clientId == $cid)][0] // empty' <<<"$clients")"
  if [ -z "$existing_client" ]; then
    plan_or_write "create client $client_id" clients "$wanted_client"
    continue
  fi
  client_uuid="$(jq -r .id <<<"$existing_client")"
  # Never take over a client this script did not create, and never rebind one to another
  # subject: either would hand an existing client (and anything granted to it) to a different
  # workload. Fix such a conflict by hand.
  if ! jq -e '(.description // "") | endswith("managed by keycloak-agent-clients.sh")' <<<"$existing_client" >/dev/null; then
    echo "refusing client $client_id: it exists but was not created by this script (description lacks the managed-by marker)" >&2
    exit 1
  fi
  existing_sub="$(jq -r '.attributes["jwt.credential.sub"] // empty' <<<"$existing_client")"
  if [ -n "$existing_sub" ] && [ "$existing_sub" != "$subject" ]; then
    echo "refusing client $client_id: it is bound to subject $existing_sub, not $subject" >&2
    exit 1
  fi
  # Scope mappings and default client scopes were checked before the first write; a client
  # update does not change them, so they are not in this payload.
  client_payload="$(jq -c --argjson wanted "$wanted_client" '
    del(.defaultClientScopes, .optionalClientScopes) | .description=$wanted.description | .publicClient=$wanted.publicClient | .protocol=$wanted.protocol |
    .clientAuthenticatorType=$wanted.clientAuthenticatorType | .fullScopeAllowed=$wanted.fullScopeAllowed |
    .standardFlowEnabled=$wanted.standardFlowEnabled | .implicitFlowEnabled=$wanted.implicitFlowEnabled |
    .directAccessGrantsEnabled=$wanted.directAccessGrantsEnabled |
    .serviceAccountsEnabled=$wanted.serviceAccountsEnabled |
    .attributes=((.attributes // {}) + $wanted.attributes)' <<<"$existing_client")"
  if jq -e --argjson wanted "$wanted_client" '
    .description == $wanted.description and .publicClient == $wanted.publicClient and
    .protocol == $wanted.protocol and .clientAuthenticatorType == $wanted.clientAuthenticatorType and
    .fullScopeAllowed == $wanted.fullScopeAllowed and .standardFlowEnabled == $wanted.standardFlowEnabled and
    .implicitFlowEnabled == $wanted.implicitFlowEnabled and
    .directAccessGrantsEnabled == $wanted.directAccessGrantsEnabled and
    .serviceAccountsEnabled == $wanted.serviceAccountsEnabled and
    ((.attributes // {}) as $a | all($wanted.attributes | to_entries[]; $a[.key] == .value))' \
    <<<"$existing_client" >/dev/null; then
    echo "client $client_id ($client_uuid): OK"
  else
    plan_or_write "update client $client_id ($client_uuid)" "clients/$client_uuid" "$client_payload"
  fi
done < <(jq -c '.agents[]' <<<"$inventory_json")

# (e) Dry-run writes are emitted by plan_or_write and never invoke kcadm create/update.
# (f) Output is limited to object names and ids; no credentials or kcadm configuration are read.
echo "done"
