#!/usr/bin/env bash
# verify.sh - one line per component: what is configured and healthy. Read-only.
#   ./verify.sh
set -uo pipefail
cd "$(dirname "$0")" || exit 1; if [ -f vars.env ]; then set -a; . ./vars.env; set +a; fi
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
chk() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "ZTWIM / SPIRE"
chk "ZeroTrustWorkloadIdentityManager cluster exists" "oc get zerotrustworkloadidentitymanagers.operator.openshift.io cluster"
td=$(oc get zerotrustworkloadidentitymanagers.operator.openshift.io cluster -o jsonpath='{.spec.trustDomain}' 2>/dev/null); echo "    trust domain: ${td:-?}"
chk "spire-server running" "oc get pod spire-server-0 -n zero-trust-workload-identity-manager -o jsonpath='{.status.phase}' | grep -q Running"
na=$(oc get pods -n zero-trust-workload-identity-manager --no-headers 2>/dev/null | grep -c '^spire-agent.*Running'); nn=$(oc get nodes --no-headers | wc -l)
if [ "$na" -eq "$nn" ]; then ok "spire-agent on every node ($na/$nn)"; else bad "spire-agent on $na of $nn nodes (tolerations?)"; fi
iss=$(oc get spireservers.operator.openshift.io cluster -o jsonpath='{.spec.jwtIssuer}' 2>/dev/null)
chk "OIDC discovery answers at ${iss:-?}" "curl -skf ${iss}/.well-known/openid-configuration"
st=$(oc get clusterspiffeids.spire.spiffe.io agents -o jsonpath='{.status.stats.podsSelected}/{.status.stats.entryFailures}' 2>/dev/null); echo "    ClusterSPIFFEID agents: pods selected / failures = ${st:-not created}"

echo "Sign-in"
at=$(oc get authentications.config.openshift.io cluster -o jsonpath='{.spec.type}'); echo "    OpenShift authentication type: ${at:-IntegratedOAuth}"
oi=$(oc get gatewayconfigs.services.platform.opendatahub.io default-gateway -o jsonpath='{.spec.oidc.issuerURL} cookie.refresh={.spec.cookie.refresh}' 2>/dev/null); echo "    RHOAI gateway OIDC: ${oi:-not set}"

echo "Tracing"
chk "OpenShift AI Tempo data-science-tempomonolithic Ready" "oc get tempomonolithics.tempo.grafana.com data-science-tempomonolithic -n redhat-ods-monitoring -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -q True"
chk "OpenShift AI collector data-science-collector running" "oc get statefulsets.apps data-science-collector-collector -n redhat-ods-monitoring -o jsonpath='{.status.readyReplicas}' | grep -q -E '^[1-9]'"
chk "Tracing UI plugin Available" "oc get uiplugins.observability.openshift.io distributed-tracing -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}' | grep -q True"

echo "MCP gateway (optional)"
url="${MCP_URL:-http://mcp-gateway-openshift-default.openshift-ingress.svc.cluster.local:8080/mcp}"
host="${MCP_HOST:-mcp.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')}"
if [ "$(oc get mcpgatewayextensions.mcp.kuadrant.io -A --no-headers 2>/dev/null | wc -l)" -eq 0 ]; then
  echo "    not installed"
else
  st=$(oc get mcpserverregistrations.mcp.kuadrant.io -A -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null)
  echo "    MCPServerRegistrations: $(grep -c . <<<"$st" || true), Ready: $(grep -c '^True$' <<<"$st" || true)"
  echo "    gateway $url (Host $host) is an in-cluster URL, not reachable from this workstation"
fi

echo "RHOKP (optional, file 21)"
if oc get namespace rhokp >/dev/null 2>&1; then
  chk "rhokp-server Ready (readiness passes only when the portal core has documents)" \
    "oc get pods -n rhokp -l app.kubernetes.io/name=rhokp-server -o jsonpath='{.items[*].status.conditions[?(@.type==\"Ready\")].status}' | grep -q True"
  chk "rhokp-mcp deployment has a ready replica" \
    "oc get deploy rhokp-mcp -n rhokp -o jsonpath='{.status.readyReplicas}' | grep -q -E '^[1-9]'"
else
  echo "    not installed"
fi

# check_mlflow_pods - readiness check for the mlflow workload pods. stdin: `oc get pods
# --no-headers` lines (NAME READY STATUS ...). $1 lists pod names owned by a Job (e.g. the
# database-migration pod); those and Succeeded/Completed pods run to completion by design and
# are skipped. Fails only when a remaining pod is not Ready or none of them is Running.
check_mlflow_pods() {
  local jobpods="$1" name ready status running=0 notready=""
  while read -r name ready status _; do
    [ -n "$name" ] || continue
    case " $jobpods " in *" $name "*) continue ;; esac
    case "$status" in
      Succeeded|Completed) continue ;;
      Running) running=$((running + 1)) ;;
    esac
    [ "${ready%/*}" = "${ready#*/}" ] || notready="$notready $name"
  done
  if [ "$running" -eq 0 ]; then
    bad "no running mlflow pod found in redhat-ods-applications"
  elif [ -n "$notready" ]; then
    bad "an mlflow pod is not Ready:$notready"
  else
    ok "mlflow server pod Ready in redhat-ods-applications"
  fi
}

echo "MLflow (optional, file 23)"
# doc 4.2's .status.installedComponents.mlflowoperator does not exist on RHOAI 3.5.2; the live
# cluster carries the DSC condition instead (verify.sh, FIPS retest 2026-11-29).
if [ "$(oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="MLflowOperatorReady")].status}' 2>/dev/null)" != "True" ]; then
  echo "    not installed"
else
  mp=$(oc get pods -n redhat-ods-applications --no-headers 2>/dev/null | grep -i mlflow | grep -v mlflow-operator)
  if [ -z "$mp" ]; then
    bad "no mlflow server pod found in redhat-ods-applications (is the MLflow CR in file 23 applied?)"
  else
    # Pods owned by a Job (e.g. the database-migration pod) run to completion by design;
    # collect their names so the readiness check below skips them.
    jp=$(oc get pods -n redhat-ods-applications -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.ownerReferences[*].kind}{"\n"}{end}' 2>/dev/null | awk '{for (i = 2; i <= NF; i++) if ($i == "Job") printf "%s ", $1}')
    check_mlflow_pods "$jp" <<<"$mp"
  fi
fi

echo "Agent Sandbox (optional, file 24)"
if ! oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then
  echo "    not installed"
else
  csv=$(oc get csv -n agent-sandbox-system --no-headers 2>/dev/null | awk 'NR==1{print $1}')
  if [ -z "$csv" ]; then
    warn "no CSV in agent-sandbox-system yet - approve the Subscription's InstallPlan (file 24 header)"
  else
    ph=$(oc get csv "$csv" -n agent-sandbox-system -o jsonpath='{.status.phase}' 2>/dev/null)
    if [ "$ph" = "Succeeded" ]; then ok "CSV $csv Succeeded"; else bad "CSV $csv phase is ${ph:-?} (want Succeeded)"; fi
  fi
  chk "sandbox-router deployment has a ready replica (ships unauthenticated: keep the router NetworkPolicy from 24)" \
    "oc get deploy sandbox-router-deployment -n agent-sandbox-system -o jsonpath='{.status.readyReplicas}' | grep -q -E '^[1-9]'"
  sb=$(oc get sandboxes.agents.x-k8s.io -A --no-headers 2>/dev/null | grep -c . || true)
  echo "    live Sandboxes: ${sb} (each expires at its spec.shutdownTime when shutdownPolicy is Delete)"
  stn=$(oc get sandboxtemplates.extensions.agents.x-k8s.io -A --no-headers 2>/dev/null | grep -c . || true)
  echo "    SandboxTemplates: ${stn}"
  if oc get netpol sandboxed-agent-egress -n "${AGENT_NAMESPACE:-agents}" >/dev/null 2>&1; then
    ok "egress policy sandboxed-agent-egress is enforcing in ${AGENT_NAMESPACE:-agents}"
  else
    warn "no sandboxed-agent-egress policy in ${AGENT_NAMESPACE:-agents} - render file 24 with AGENT_SANDBOX_ENABLED=true (the router ships without one)"
  fi
  echo "    guardrail checks inside a real sandbox: ./sandbox-rules-test.sh"
fi

echo "OGX"
sv=$(oc get ogxservers.ogx.io -A --no-headers 2>/dev/null | awk 'NR==1{print $1, $2}')
if [ -z "$sv" ]; then
  echo "    not installed - skipping OGX checks"
else
  read -r ons oname <<<"$sv"; ns="${OGX_NAMESPACE:-$ons}"
  chk "OGXServer $oname exists in $ns" "oc get ogxservers.ogx.io $oname -n $ns"
  ar=$(oc get deployments.apps "$oname" -n "$ns" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  if [ "${ar:-0}" -ge 1 ]; then ok "deployment $oname has an available replica"; else bad "deployment $oname has no available replica"; fi
  # Secret keys are checked by name only, never by value.
  pk=$(oc get secret ogx-postgres -n "$ns" -o go-template='{{range $k,$_ := .data}}{{$k}} {{end}}' 2>/dev/null)
  if [[ " $pk " == *" password "* ]]; then ok "secret ogx-postgres has key password"; else bad "secret ogx-postgres has no key password"; fi
  mk=$(oc get secret ogx-maas-key -n "$ns" -o go-template='{{range $k,$_ := .data}}{{$k}} {{end}}' 2>/dev/null)
  if [[ " $mk " == *" apikey "* ]]; then ok "secret ogx-maas-key has key apikey"; else bad "secret ogx-maas-key has no key apikey"; fi
  cm=$(oc get ogxservers.ogx.io "$oname" -n "$ns" -o jsonpath='{.spec.tls.trust.caCertificates[0].name}' 2>/dev/null)
  if [ -n "$cm" ]; then
    chk "configmap $cm exists and is labeled ogx.io/watch=true" "oc get configmap $cm -n $ns -o jsonpath='{.metadata.labels.ogx\\.io/watch}' | grep -qx true"
  else
    echo "    spec.tls.trust.caCertificates is not set"
  fi
  ev=$(oc get ogxservers.ogx.io "$oname" -n "$ns" -o jsonpath='{range .spec.workload.overrides.env[*]}{.name}{"\n"}{end}' 2>/dev/null)
  if grep -qx OTEL_SERVICE_NAME <<<"$ev"; then ok "env OTEL_SERVICE_NAME is set"; else bad "env OTEL_SERVICE_NAME is not set"; fi
  if grep -qx PGSSLMODE <<<"$ev"; then ok "env PGSSLMODE is set"; else warn "env PGSSLMODE is not set - RDS refuses plaintext connections"; fi
  if [ -n "${KEYCLOAK_ISSUER:-}" ]; then
    if kc=$(curl -skf "$KEYCLOAK_ISSUER/.well-known/openid-configuration" 2>/dev/null) && [ -n "$kc" ]; then
      if grep -q '"ogx-api"' <<<"$kc"; then ok "Keycloak realm advertises the ogx-api scope"; else warn "Keycloak realm does not advertise the ogx-api scope - OGX tokens need it"; fi
    else
      warn "Keycloak realm discovery at $KEYCLOAK_ISSUER/.well-known/openid-configuration failed"
    fi
  fi
fi
