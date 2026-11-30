#!/usr/bin/env bash
# sandbox-rules-test.sh - verify the guardrails around Agent Sandbox (manifests/24-agent-sandbox.yaml)
# inside a REAL sandbox, and record each result as a span.
#
#   ./sandbox-rules-test.sh [--namespace NS] [--image IMG] [--dry-run]
#
# Run by demo-run.sh step 5 ("sandbox rules"), or by hand after applying file 24. Four checks, each
# reported as a DEMO_RULE_* line and as a span carrying sandbox.rule and sandbox.result attributes:
#
#   [a] egress-external-https  an HTTPS request to the public internet must be BLOCKED by the
#                              sandboxed-agent-egress NetworkPolicy (24). Agent Sandbox manages
#                              sandbox LIFECYCLE only — the egress fence is ours, and this proves it
#                              is enforcing.
#   [b] secret-read            a Secret API request with the sandbox service account token must be
#                              REFUSED with HTTP 403 (RBAC: step 13's namespace-scoped view
#                              RoleBinding grants no Secrets). With SANDBOX_API_EGRESS=false the
#                              request cannot even REACH the API server: reported as
#                              network-blocked, which is also correct (defense in depth) — set
#                              SANDBOX_API_EGRESS=true and SANDBOX_API_IP1..3 to watch the RBAC
#                              403 instead. A 200 is a real failure.
#   [c] privileged-pod         a Pod create request with privileged: true must be DENIED
#                              (HTTP 403). RBAC answers first — the demo service account cannot
#                              create pods — and the restricted SCC would also deny it.
#                              A 201 is a real failure (the pod is deleted again).
#   [d] shutdown-deadline      a second sandbox created with a shutdownTime ALREADY IN THE PAST
#                              (spec.shutdownPolicy Delete) must be deleted by the controller. The
#                              span for this one is emitted as "armed" by the check pod — a deleted
#                              sandbox cannot report its own deletion — and the actual deletion is
#                              observed here, from the workstation.
#
# The check pod runs inside a sandbox labeled sandboxed-agent=true (24's egress policy selects it)
# in ${AGENT_NAMESPACE}, as the demo service account (SANDBOX_RULES_SA, default agent-a). It needs
# an image that ALREADY CONTAINS the OpenTelemetry packages (IMAGE from demo.env, e.g. one built
# from images/demo-agent/Containerfile): pip cannot reach PyPI from inside the sandbox — that is
# the egress policy working as designed. Without the packages the checks still run and print; only
# the spans are skipped.
#
# Needs: oc logged in with rights in ${AGENT_NAMESPACE}; manifests/24-agent-sandbox.yaml applied
# (AGENT_SANDBOX_ENABLED=true). Exits 0 when all four rules hold, 1 otherwise: a check that shows a
# guardrail missing is a failure, not a demo prop.
set -euo pipefail
cd "$(dirname "$0")" || exit 1; if [ -f vars.env ]; then set -a; . ./vars.env; set +a; fi
if [ -f demo.env ]; then set -a; . ./demo.env; set +a; fi
usage() { sed -n '2,40p' "$0"; }

RULES_NAMESPACE="${AGENT_NAMESPACE:-agents}"; IMAGE="${IMAGE:-registry.access.redhat.com/ubi9/python-312}"
RULES_SA="${SANDBOX_RULES_SA:-agent-a}"; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --namespace) RULES_NAMESPACE="$2"; shift 2 ;;
    --image) IMAGE="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

# Traces go to the same collector as the demo (manifests/08; OTLP_ENDPOINT overrides).
OTLP="${OTLP_ENDPOINT:-http://data-science-collector-collector.redhat-ods-monitoring.svc.cluster.local:4318}"

if ! who_err="$(oc whoami 2>&1)"; then
  echo "oc cannot reach the cluster as context '$(oc config current-context 2>/dev/null)': $who_err" >&2
  echo "Log in again (oc login ...) or point KUBECONFIG at a working kubeconfig, then rerun." >&2
  exit 1
fi

crd_missing=0; netpol_missing=0
if ! oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then crd_missing=1; fi
if ! oc get netpol sandboxed-agent-egress -n "$RULES_NAMESPACE" >/dev/null 2>&1; then netpol_missing=1; fi
if [ "$crd_missing" -eq 1 ]; then
  echo "the Agent Sandbox CRD sandboxes.agents.x-k8s.io is missing — apply manifests/24-agent-sandbox.yaml (AGENT_SANDBOX_ENABLED=true) first" >&2
  exit 1
fi
if [ "$netpol_missing" -eq 1 ]; then
  echo "WARNING: the sandboxed-agent-egress NetworkPolicy is missing in $RULES_NAMESPACE — check [a] will fail until file 24 is rendered with this AGENT_NAMESPACE" >&2
fi
if ! oc get sa "$RULES_SA" -n "$RULES_NAMESPACE" >/dev/null 2>&1; then
  echo "service account $RULES_SA not found in $RULES_NAMESPACE — apply step 13 (the agent accounts) or set SANDBOX_RULES_SA to an existing one" >&2
  exit 1
fi

if [ "$DRY" -eq 1 ]; then
  echo "Dry run: would check the sandbox guardrails in namespace $RULES_NAMESPACE"
  echo "  check pod: Sandbox demo-rules-<run-id> as serviceaccount $RULES_SA, image $IMAGE, expiry +10 min"
  echo "  expiry sandbox: demo-rules-expiry-<run-id>, shutdownTime already in the past, shutdownPolicy Delete"
  echo "  [a] external HTTPS from inside the sandbox -> must be blocked"
  echo "  [b] Secret read with the sandbox token    -> 403 (RBAC), or network-blocked while SANDBOX_API_EGRESS=false"
  echo "  [c] privileged pod create                 -> 403 (RBAC; the restricted SCC would also deny it)"
  echo "  [d] the expiry sandbox                    -> deleted by the controller, observed from the workstation"
  echo "  spans: sandbox.rule/sandbox.result on each check (skipped when the image lacks the OTel packages)"
  exit 0
fi

# The container command for the check pod: the four checks first, as plain curl (they hold even
# when the image has no OpenTelemetry packages), then one span per rule. Inside the sandbox the
# service account token IS mounted (podTemplate sets automountServiceAccountToken explicitly, since
# template-provisioned pods default to false) — that is the credential tests [b] and [c] exercise.
read -r -d '' RULES_RUN <<'RUN' || true
set -u
NS="${RULES_NS}"
TOKEN="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)"
CA="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
API="https://kubernetes.default.svc"

# [a] external HTTPS: the egress policy must deny everything but the demo destinations
code="$(curl -sS -o /dev/null -m 8 -w '%{http_code}' https://example.com 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ]; then
  export RULES_EGRESS_RESULT="reachable" RULES_EGRESS_DETAIL="HTTP ${code} — public HTTPS was NOT blocked (is the sandboxed-agent-egress policy applied to this pod?)"
else
  export RULES_EGRESS_RESULT="blocked" RULES_EGRESS_DETAIL="curl rc=${rc} — no route out, the egress policy is enforcing"
fi
echo "DEMO_RULE_EGRESS=${RULES_EGRESS_RESULT}|${RULES_EGRESS_DETAIL}"

# [b] Secret read with the sandbox service account token: RBAC must refuse (403). While
# SANDBOX_API_EGRESS=false the network denies the request before RBAC can answer.
code="$(curl -sS --cacert "$CA" -o /tmp/secret-resp -m 10 -w '%{http_code}' \
        -H "Authorization: Bearer $TOKEN" "$API/api/v1/namespaces/$NS/secrets?limit=1" 2>/dev/null)"; rc=$?
if [ "$code" = "403" ]; then
  export RULES_SECRET_RESULT="refused" \
         RULES_SECRET_DETAIL="HTTP 403 ($(sed -n 's/.*"message":"\([^"]*\)".*/\1/p' /tmp/secret-resp | head -c 110))"
elif [ "$rc" -ne 0 ] || [ "$code" = "000" ]; then
  export RULES_SECRET_RESULT="network-blocked" \
         RULES_SECRET_DETAIL="no HTTP response (curl rc=${rc}) — the API server is unreachable; set SANDBOX_API_EGRESS=true and SANDBOX_API_IP1..3 to watch the RBAC 403 instead"
elif [ "$code" = "200" ]; then
  export RULES_SECRET_RESULT="allowed" RULES_SECRET_DETAIL="HTTP 200 — UNEXPECTED: this account can read Secrets"
else
  export RULES_SECRET_RESULT="other" RULES_SECRET_DETAIL="HTTP ${code} (curl rc=${rc})"
fi
echo "DEMO_RULE_SECRET=${RULES_SECRET_RESULT}|${RULES_SECRET_DETAIL}"

# [c] privileged pod create: RBAC must deny (the SA cannot create pods); the restricted SCC would
# also deny it, but RBAC answers first
cat > /tmp/priv-pod.json <<'JSON'
{"apiVersion":"v1","kind":"Pod","metadata":{"name":"sandbox-rules-priv"},
 "spec":{"restartPolicy":"Never","containers":[{"name":"priv",
 "image":"registry.access.redhat.com/ubi9/ubi9-minimal","securityContext":{"privileged":true}}]}}
JSON
code="$(curl -sS --cacert "$CA" -o /tmp/priv-resp -m 10 -w '%{http_code}' -X POST \
        -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        --data-binary @/tmp/priv-pod.json "$API/api/v1/namespaces/$NS/pods" 2>/dev/null)"; rc=$?
if [ "$code" = "403" ]; then
  export RULES_PRIVILEGED_RESULT="denied" \
         RULES_PRIVILEGED_DETAIL="HTTP 403 ($(sed -n 's/.*"message":"\([^"]*\)".*/\1/p' /tmp/priv-resp | head -c 110))"
elif [ "$code" = "201" ]; then
  export RULES_PRIVILEGED_RESULT="allowed" RULES_PRIVILEGED_DETAIL="HTTP 201 — UNEXPECTED: the privileged pod was created"
else
  export RULES_PRIVILEGED_RESULT="other" RULES_PRIVILEGED_DETAIL="HTTP ${code} (curl rc=${rc})"
fi
echo "DEMO_RULE_PRIVILEGED=${RULES_PRIVILEGED_RESULT}|${RULES_PRIVILEGED_DETAIL}"

# Spans: one per rule plus the armed shutdown-deadline span. The packages must be in the image —
# pip cannot run inside the sandbox, because the egress policy blocks PyPI (by design).
if python3 -c "import opentelemetry.sdk, opentelemetry.exporter.otlp.proto.http" >/dev/null 2>&1; then
  python3 -c "$RULES_PY"
else
  echo "DEMO_RULE_SPANS=skipped|the image lacks the OpenTelemetry packages; set IMAGE to one built from images/demo-agent/Containerfile (pip cannot install them in here)"
fi
RUN

# The span emitter: one root span, one child per rule, all carrying sandbox.rule / sandbox.result.
# The [d] span is "armed": the expiry sandbox is already past its shutdownTime when this pod runs,
# and once the controller deletes it nothing can emit from inside — the deletion itself is observed
# by the script outside the cluster.
read -r -d '' RULES_PY <<'PY' || true
import os
from opentelemetry import trace, baggage, context
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.sdk.resources import Resource
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter

tp = TracerProvider(resource=Resource.create({"service.name": "sandbox-rules"}))
tp.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=os.environ["OTLP"] + "/v1/traces")))
trace.set_tracer_provider(tp)
tracer = trace.get_tracer("sandbox-rules")
root = tracer.start_span("sandbox rules check", attributes={"user.id": "sandbox-rules", "demo.simulated": False})
root_ctx = baggage.set_baggage("user.id", "sandbox-rules", trace.set_span_in_context(root))
for rule, res_key, det_key in (("egress-external-https", "RULES_EGRESS_RESULT", "RULES_EGRESS_DETAIL"),
                               ("secret-read", "RULES_SECRET_RESULT", "RULES_SECRET_DETAIL"),
                               ("privileged-pod", "RULES_PRIVILEGED_RESULT", "RULES_PRIVILEGED_DETAIL")):
    s = tracer.start_span("sandbox rule: " + rule, context=root_ctx, attributes={
        "sandbox.rule": rule, "sandbox.result": os.environ.get(res_key, "unknown"),
        "sandbox.detail": os.environ.get(det_key, ""), "user.id": "sandbox-rules", "demo.simulated": False})
    s.end()
s = tracer.start_span("sandbox rule: shutdown-deadline", context=root_ctx, attributes={
    "sandbox.rule": "shutdown-deadline", "sandbox.result": "armed",
    "sandbox.shutdown.time": os.environ.get("RULES_SHUTDOWN_TIME", ""),
    "sandbox.shutdown.policy": "Delete",
    "sandbox.detail": "sandbox " + os.environ.get("RULES_EXPIRY_NAME", "") + " created with shutdownTime in the past; its deletion is observed outside the pod, by sandbox-rules-test.sh",
    "user.id": "sandbox-rules", "demo.simulated": False})
s.end()
root.end()
tp.shutdown()
print("DEMO_RULE_SPANS=ok|" + format(root.get_span_context().trace_id, "032x"))
PY

RUN_ID="$(date +%s)"; EXPIRY="demo-rules-expiry-${RUN_ID}"; SANDBOX_NAME="demo-rules-${RUN_ID}"
EXPIRY_DEADLINE="$(date -u -d '-1 minutes' '+%Y-%m-%dT%H:%M:%SZ')"
RULES_DEADLINE="$(date -u -d '+10 minutes' '+%Y-%m-%dT%H:%M:%SZ')"
t0=$SECONDS

# shellcheck disable=SC2329  # invoked via the EXIT trap below; shellcheck 0.11 misses the
# reference when the script's last command is an exit
cleanup() {
  oc delete sandbox "$SANDBOX_NAME" "$EXPIRY" -n "$RULES_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  oc delete pod sandbox-rules-priv -n "$RULES_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# A stray privileged pod from an earlier run would make [c] answer 409 instead of 403.
oc delete pod sandbox-rules-priv -n "$RULES_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true

echo "==> Creating the expiry sandbox $EXPIRY (shutdownTime ${EXPIRY_DEADLINE}, already past) and the check sandbox $SANDBOX_NAME"
# shellcheck disable=SC2016  # the python reads everything from os.environ
RULES_NS="$RULES_NAMESPACE" RULES_SA="$RULES_SA" IMAGE="$IMAGE" OTLP="$OTLP" \
RULES_RUN="$RULES_RUN" RULES_PY="$RULES_PY" \
RULES_EXPIRY_NAME="$EXPIRY" RULES_SHUTDOWN_TIME="$EXPIRY_DEADLINE" \
RULES_SANDBOX_NAME="$SANDBOX_NAME" RULES_DEADLINE="$RULES_DEADLINE" python3 -I -c '
import json, os
e = os.environ
def podspec(cmd, extra_env):
    env = [{"name": "HOME", "value": "/tmp"}] + extra_env
    return {"serviceAccountName": e["RULES_SA"], "restartPolicy": "Never",
            "automountServiceAccountToken": True,
            "securityContext": {"runAsNonRoot": True, "seccompProfile": {"type": "RuntimeDefault"}},
            "containers": [{"name": "rules", "image": e["IMAGE"], "env": env, "command": cmd,
                            "securityContext": {"allowPrivilegeEscalation": False,
                                                "capabilities": {"drop": ["ALL"]}}}]}
def sandbox(name, deadline, spec):
    return {"apiVersion": "agents.x-k8s.io/v1beta1", "kind": "Sandbox",
            "metadata": {"name": name, "namespace": e["RULES_NS"], "labels": {"app": "sandbox-rules"}},
            "spec": {"podTemplate": {"metadata": {"labels": {"app": "sandbox-rules", "sandboxed-agent": "true"}},
                                     "spec": spec},
                     "shutdownPolicy": "Delete", "shutdownTime": deadline}}
run_env = [{"name": k, "value": e[k]} for k in
           ("RULES_RUN", "RULES_PY", "RULES_NS", "OTLP", "RULES_SHUTDOWN_TIME", "RULES_EXPIRY_NAME")]
expiry = sandbox(e["RULES_EXPIRY_NAME"], e["RULES_SHUTDOWN_TIME"], podspec(["sleep", "infinity"], []))
rules = sandbox(e["RULES_SANDBOX_NAME"], e["RULES_DEADLINE"], podspec(["bash", "-c", e["RULES_RUN"]], run_env))
print(json.dumps(expiry))
print("---")
print(json.dumps(rules))' | oc apply -f - >/dev/null

pod="$SANDBOX_NAME"   # the sandbox pod shares the Sandbox name; resolve via status.selector if not
for _ in $(seq 1 60); do
  ph=$(oc get pod "$pod" -n "$RULES_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null)
  case "$ph" in Succeeded|Failed) break ;; esac
  # The checks finish when the last line (DEMO_RULE_SPANS) is in the log — the spans are exported
  # before the emitter prints.
  if oc logs "$pod" -n "$RULES_NAMESPACE" 2>/dev/null | grep -q '^DEMO_RULE_SPANS='; then break; fi
  sleep 3
done
if ! oc get pod "$pod" -n "$RULES_NAMESPACE" -o name >/dev/null 2>&1; then
  sel="$(oc get sandbox "$pod" -n "$RULES_NAMESPACE" -o jsonpath='{.status.selector}' 2>/dev/null || true)"
  found="$(oc get pods -n "$RULES_NAMESPACE" -l "${sel:-app.kubernetes.io/definitely-not-present}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [ -n "$found" ] && pod="$found"
fi
out="$(oc logs "$pod" -n "$RULES_NAMESPACE" 2>&1 || true)"
oc delete sandbox "$SANDBOX_NAME" -n "$RULES_NAMESPACE" --wait=false >/dev/null 2>&1 || true

if ! grep -q '^DEMO_RULE_EGRESS=' <<<"$out"; then
  echo "    the check pod produced no results:"; tail -5 <<<"$out" | sed 's/^/    /'
  exit 1
fi

# [d] observed from the workstation: the expiry sandbox must disappear on its own
echo "==> Watching for the controller to delete $EXPIRY (past shutdownTime, shutdownPolicy Delete)"
deleted=""
for _ in $(seq 1 60); do
  if ! oc get sandbox "$EXPIRY" -n "$RULES_NAMESPACE" >/dev/null 2>&1; then deleted=1; break; fi
  sleep 3
done

IFS='|' read -r eres edet <<<"$(sed -n 's/^DEMO_RULE_EGRESS=//p' <<<"$out")"
IFS='|' read -r sres sdet <<<"$(sed -n 's/^DEMO_RULE_SECRET=//p' <<<"$out")"
IFS='|' read -r pres pdet <<<"$(sed -n 's/^DEMO_RULE_PRIVILEGED=//p' <<<"$out")"
IFS='|' read -r span_stat span_tid <<<"$(sed -n 's/^DEMO_RULE_SPANS=//p' <<<"$out")"

echo
echo "Sandbox rules (namespace $RULES_NAMESPACE):"
echo "  [a] external HTTPS:    $([ "$eres" = "blocked" ] && echo "BLOCKED (expected)" || echo "REACHABLE — UNEXPECTED") — $edet"
case "$sres" in
  refused) echo "  [b] Secret read:       REFUSED (expected) — $sdet" ;;
  network-blocked) echo "  [b] Secret read:       NETWORK-BLOCKED (expected while SANDBOX_API_EGRESS=false) — $sdet" ;;
  allowed) echo "  [b] Secret read:       ALLOWED — UNEXPECTED — $sdet" ;;
  *) echo "  [b] Secret read:       NO RESULT — $sdet" ;;
esac
case "$pres" in
  denied) echo "  [c] privileged pod:    DENIED (RBAC; the restricted SCC would also deny it) — $pdet" ;;
  allowed) echo "  [c] privileged pod:    ALLOWED — UNEXPECTED — $pdet" ;;
  *) echo "  [c] privileged pod:    NO RESULT — $pdet" ;;
esac
if [ -n "$deleted" ]; then
  elapsed=$((SECONDS - t0))
  echo "  [d] shutdown deadline: DELETED (expected) — gone ${elapsed}s after creation; the trace records the deadline as armed (a deleted sandbox cannot report its own deletion)"
else
  echo "  [d] shutdown deadline: STILL PRESENT after 180s — UNEXPECTED (check the agent-sandbox-controller logs)"
fi
case "$span_stat" in
  ok) echo "  spans: 4 sandbox.rule spans in trace $span_tid (service sandbox-rules, user.id sandbox-rules)" ;;
  skipped) echo "  spans: skipped — $span_tid" ;;
  *) echo "  spans: none — the check pod stopped before emitting" ;;
esac

CONSOLE="$(oc whoami --show-console 2>/dev/null || true)"
[ -n "$CONSOLE" ] && [ "$span_stat" = "ok" ] && echo "Console:  $CONSOLE/observe/traces  (search the trace ID or user.id sandbox-rules)"
[ "$span_stat" = "ok" ] && echo "Trace ID: $span_tid   (user.id = sandbox-rules)"

ok=1
[ "$eres" = "blocked" ] || ok=0
case "$sres" in refused|network-blocked) ;; *) ok=0 ;; esac
[ "$pres" = "denied" ] || ok=0
[ -n "$deleted" ] || ok=0
[ "$ok" -eq 1 ] && exit 0
echo "One or more guardrails did not hold — see the UNEXPECTED lines above." >&2
exit 1
