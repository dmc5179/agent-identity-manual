#!/usr/bin/env bash
# demo-trace.sh - produce a fresh "user -> agent -> agent" trace for the demo.
#
#   ./demo-trace.sh [--user alice] [--dry-run] AGENT [AGENT ...]
#   ./demo-trace.sh [--user alice] --entry-url URL [--entry-method M] [--entry-body JSON] [--entry-namespace NS]
#   ./demo-trace.sh [--dry-run]              use DEMO_USER and DEMO_AGENTS from demo.env
#
# AGENT is namespace/serviceaccount[=display-name], for example:
#   ./demo-trace.sh --user alice agents/planner=Planner agents/researcher=Researcher tools/mcp-client
#
# Probe mode (default): for each AGENT, in order, a short-lived pod runs in that namespace AS that
# service account. It fetches the agent's real SPIFFE ID from SPIRE, records its span tagged with
# user.id and spiffe.id, and hands the trace context (W3C traceparent + baggage) to the next hop.
# The identities are the agents' real ones; the work is a stand-in. Each agent's span holds a few
# steps ("think", "tool lookup", "call <next agent>", "write answer") so the console's timeline reads
# like a real request: each agent's "call" step contains the next agent's whole span. The pods run
# one after another, so the timing is planned up front and recorded with explicit timestamps; those
# steps carry demo.simulated=true. DEMO_PACE scales the timing (default 1.0: about 3-5 s per agent).
#
# Entry mode (--entry-url): sends one request to a real, instrumented agent with a new trace context
# and user.id in W3C baggage, so the trace continues through the real agents. --entry-method
# (DEMO_ENTRY_METHOD, default GET) and --entry-body (DEMO_ENTRY_BODY, a JSON string; "$NS" inside it
# becomes --entry-namespace's value) shape the request; --entry-namespace (DEMO_ENTRY_NAMESPACE) runs
# it from a short-lived pod in that namespace instead of the workstation, so cluster-internal Service
# URLs such as http://agent-b.agents.svc.cluster.local:8080/ resolve.
#
# Optional MCP step (--mcp-tool, or DEMO_MCP_TOOL in demo.env): the LAST agent makes one real MCP
# tools/call through the MCP gateway, authenticated with its own service account token, and records
# it as a "tools/call <tool>" span with the real duration and result (demo.simulated=false). Leave
# it unset and the demo runs without MCP. --mcp-args (DEMO_MCP_ARGS) is the tool's JSON arguments;
# "$NS" in it becomes the agent's namespace. DEMO_MCP_URL and DEMO_MCP_HOST point at the gateway
# (defaults: the in-cluster gateway Service, Host mcp.<apps domain>).
# --mcp-list prints the tools the MCP gateway offers (one DEMO_TOOL=<name> line each) as the FIRST
# agent's service account, in one short-lived pod, and exits without tracing.
#
# Contrast step (--mcp-contrast SPEC, or DEMO_MCP_CONTRAST in demo.env): one extra hop after the
# last agent, run as that service account, making the SAME --mcp-tool call with the same
# --mcp-args. The account must have no RBAC (create it with "oc create sa NAME -n NS" and no
# RoleBindings), so the MCP server refuses the call (forbidden); the span records
# mcp.tool.is_error=true and the script prints the refusal as an expected result, not a failure.
# Requires --mcp-tool; see GUIDE.md section 7.
#
# Guardrail step (--mcp-args-guarded JSON, or DEMO_MCP_ARGS_GUARDED in demo.env): after the normal
# MCP step, the LAST agent makes one more tools/call for the SAME tool with THESE arguments ("$NS"
# becomes the agent's namespace, as in --mcp-args). With manifests/16-nemo-mcp-guardrails.yaml applied and
# the guardrails annotation set on the MCPGatewayExtension, the gateway sends the arguments to NeMo
# first: arguments containing an email address are refused with HTTP 403 "blocked by guardrails".
# The span records mcp.tool.is_error and the HTTP status, and the script prints "BLOCKED BY
# GUARDRAILS (expected)" on a 403 or a blocked tool result, or a warning otherwise.
# Requires --mcp-tool.
#
# OGX hop (--ogx-url URL, or DEMO_OGX_URL in demo.env): after its steps, the LAST agent makes one
# real OpenAI Responses request to OGX (POST <url>/v1/responses, model OGX_MODEL), authenticated
# with DEMO_OGX_TOKEN, and records it as a "POST /v1/responses" client span with the real duration
# and HTTP status (demo.simulated=false). The request carries the agent's W3C traceparent and
# baggage user.id, so OGX's spans continue the same trace under this span. --ogx-model overrides
# the model (default vllm-inference/publishers/llm/models/qwen3-8b: OGX prefixes the provider id).
# --ogx-prompt (DEMO_OGX_PROMPT) sets the question; "$NS" in it becomes the agent's namespace.
# --ogx-mcp adds a tools entry of type mcp pointing at the MCP gateway's public route, with the
# agent's own token, so OGX produces list_mcp_tools and invoke_mcp_tool spans and the MCP server
# applies the agent's RBAC. With --ogx-mcp, ask something the tool can answer. The token: OGX with AUTH_ISSUER set (manifests/10-ogx.yaml) accepts only Keycloak tokens
# carrying the ogx-api audience — the agent's service account token will NOT work. Supply one
# through DEMO_OGX_TOKEN (./ogx-token.sh in this repository, or your Keycloak token
# endpoint); it is passed to the pod and never printed. Without DEMO_OGX_TOKEN the request goes
# unauthenticated, which an OGX with auth on refuses with 401 — the span then shows the refusal.
#
# Sandbox mode (--sandbox, or DEMO_SANDBOX=true in demo.env): instead of plain probe pods, each hop
# runs as a Red Hat build of Agent Sandbox custom resource (agents.x-k8s.io/v1beta1, step 24) in the
# agent's namespace, with the SAME service account — the SPIFFE IDs, the MCP call and the spans are
# unchanged. Each Sandbox is created with spec.shutdownPolicy Delete and spec.shutdownTime
# DEMO_SANDBOX_TTL minutes (default 15) after its creation, and is deleted as soon as its hop's
# output is in, so nothing outlives the demo even if the script dies mid-way. Needs
# manifests/24-agent-sandbox.yaml (AGENT_SANDBOX_ENABLED) and its egress policy: a sandbox hop
# reaches the same destinations as the plain pods (MCP gateway, OGX, collector) and nothing else.
# The fence blocks pip/PyPI, so sandbox mode needs IMAGE pointing at an image that already has the
# packages (images/demo-agent): the script stops while IMAGE is unset or the default.
# The entry request (--entry-url) and --mcp-list keep plain pods.
#
# demo.env (optional, see demo.env.example): DEMO_USER, DEMO_AGENTS, DEMO_MCP_*, DEMO_OGX_*,
# DEMO_ENTRY_*, DEMO_SANDBOX*, IMAGE, OTLP_ENDPOINT, PIP_INDEX_URL, PIP_TRUSTED_HOST. Command-line
# values win over demo.env.
# --dry-run prints the hops and the pods it would create, and changes nothing.
#
# Prints the trace ID, a console link, and (if trace-query.sh works) the chain.
# Needs: oc logged in with rights to create pods in the agents' namespaces; the tracing stack (07-09);
# pods able to reach the collector. Each probe pod first tries to import the three packages and
# runs pip only when they are missing: set IMAGE to one that has them pre-installed
# (images/demo-agent/Containerfile builds one), or point PIP_INDEX_URL at an internal PyPI mirror.
set -euo pipefail
cd "$(dirname "$0")" || exit 1; if [ -f vars.env ]; then set -a; . ./vars.env; set +a; fi
if [ -f demo.env ]; then set -a; . ./demo.env; set +a; fi
usage() { sed -n '2,88p' "$0"; }

USER_ID="${DEMO_USER:-demo-user}"; ENTRY_URL=""; DRY=0; AGENTS=()
ENTRY_METHOD="${DEMO_ENTRY_METHOD:-GET}"; ENTRY_BODY="${DEMO_ENTRY_BODY:-}"; ENTRY_NAMESPACE="${DEMO_ENTRY_NAMESPACE:-}"
MCP_TOOL="${DEMO_MCP_TOOL:-}"; MCP_ARGS="${DEMO_MCP_ARGS:-{\}}"; MCP_LIST=""
MCP_CONTRAST="${DEMO_MCP_CONTRAST:-}"; CONTRAST_STEP=0; CONTRAST_FLAG=0
MCP_ARGS_GUARDED="${DEMO_MCP_ARGS_GUARDED:-}"; GUARDED_FLAG=0
OGX_URL="${DEMO_OGX_URL:-}"; OGX_MODEL="${DEMO_OGX_MODEL:-vllm-inference/publishers/llm/models/qwen3-8b}"; OGX_FLAG=0
OGX_PROMPT="${DEMO_OGX_PROMPT:-}"; OGX_MCP="${DEMO_OGX_MCP:-0}"; OGX_MCP_FLAG=0; OGX_TOKEN="${DEMO_OGX_TOKEN:-}"
SANDBOX="${DEMO_SANDBOX:-0}"; SANDBOX_TTL="${DEMO_SANDBOX_TTL:-15}"; SANDBOX_FLAG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --user) USER_ID="$2"; shift 2 ;;
    --mcp-tool) MCP_TOOL="$2"; shift 2 ;;
    --mcp-list) MCP_LIST=1; shift ;;
    --mcp-args) MCP_ARGS="$2"; shift 2 ;;
    --mcp-args-guarded) MCP_ARGS_GUARDED="$2"; GUARDED_FLAG=1; shift 2 ;;
    --mcp-contrast) MCP_CONTRAST="$2"; CONTRAST_FLAG=1; shift 2 ;;
    --entry-url) ENTRY_URL="$2"; shift 2 ;;
    --entry-method) ENTRY_METHOD="$2"; shift 2 ;;
    --entry-body) ENTRY_BODY="$2"; shift 2 ;;
    --entry-namespace) ENTRY_NAMESPACE="$2"; shift 2 ;;
    --ogx-url) OGX_URL="$2"; OGX_FLAG=1; shift 2 ;;
    --ogx-model) OGX_MODEL="$2"; shift 2 ;;
    --ogx-prompt) OGX_PROMPT="$2"; shift 2 ;;
    --ogx-mcp) OGX_MCP=1; OGX_MCP_FLAG=1; shift ;;
    --sandbox) SANDBOX=1; SANDBOX_FLAG=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) AGENTS+=("$1"); shift ;;
  esac
done
if [ -n "$ENTRY_URL" ]; then
  # The OGX, contrast and guarded hops run from the probe pods; an entry request has none. A value
  # that came from demo.env is set aside with a note; an explicit flag stays an error.
  [ "$OGX_FLAG" -eq 1 ] && { echo "--ogx-url does not apply with --entry-url" >&2; exit 2; }
  [ "$CONTRAST_FLAG" -eq 1 ] && { echo "--mcp-contrast does not apply with --entry-url" >&2; exit 2; }
  [ "$GUARDED_FLAG" -eq 1 ] && { echo "--mcp-args-guarded does not apply with --entry-url" >&2; exit 2; }
  [ "$SANDBOX_FLAG" -eq 1 ] && { echo "--sandbox does not apply with --entry-url (there are no probe hops)" >&2; exit 2; }
  [ -n "$OGX_URL" ] && echo "entry mode: ignoring DEMO_OGX_URL (that hop runs from the probe pods)" >&2
  [ -n "$MCP_CONTRAST" ] && echo "entry mode: ignoring DEMO_MCP_CONTRAST (that hop runs from the probe pods)" >&2
  [ -n "$MCP_ARGS_GUARDED" ] && echo "entry mode: ignoring DEMO_MCP_ARGS_GUARDED (that hop runs from the probe pods)" >&2
  [ "$SANDBOX" -eq 1 ] && echo "entry mode: ignoring DEMO_SANDBOX (there are no probe hops)" >&2
  OGX_URL=""; MCP_CONTRAST=""; MCP_ARGS_GUARDED=""; SANDBOX=0
fi
# DEMO_SANDBOX from demo.env accepts true/1 like the other demo.env booleans; anything else is a typo.
case "$SANDBOX" in
  1|true|TRUE|True|yes|YES) SANDBOX=1 ;;
  0|false|FALSE|False|no|NO|"") SANDBOX=0 ;;
  *) echo "DEMO_SANDBOX='$SANDBOX' is not a boolean (use true or 1)" >&2; exit 2 ;;
esac
if [ "$SANDBOX" -eq 1 ] && ! [[ "$SANDBOX_TTL" =~ ^[1-9][0-9]*$ ]]; then
  echo "DEMO_SANDBOX_TTL='$SANDBOX_TTL' is not a positive number of minutes" >&2
  exit 2
fi
if [ -n "$MCP_LIST" ] && [ "$SANDBOX" -eq 1 ]; then
  echo "--mcp-list: the tool listing stays a plain pod (it exits without tracing)" >&2
  SANDBOX=0
fi
IMAGE="${IMAGE:-registry.access.redhat.com/ubi9/python-312}"
# Sandbox hops cannot pip install: the egress fence blocks PyPI (by design; seen live, the hop hung
# and then failed with an empty error), so sandbox mode needs an image that already has the
# packages. Stop before creating anything while IMAGE is unset or still the plain default.
if [ "$SANDBOX" -eq 1 ] && [ "$IMAGE" = "registry.access.redhat.com/ubi9/python-312" ]; then
  echo "DEMO_SANDBOX/--sandbox needs an image that already has the demo's Python packages: inside a sandbox the egress policy blocks pip/PyPI, so the default ubi9/python-312 image cannot install them at run time (the hop hangs, then fails with an empty error)." >&2
  echo "Build the agent image and set IMAGE=<registry>/demo-agent:<tag> in demo.env: podman build images/demo-agent, or the in-cluster build — images/demo-agent/README.md has both." >&2
  exit 2
fi
[ -n "$ENTRY_METHOD" ] || { echo "--entry-method must not be empty" >&2; exit 2; }
ENTRY_METHOD="${ENTRY_METHOD^^}"
# DEMO_OGX_MCP from demo.env only matters when there is an OGX hop; an explicit --ogx-mcp
# without an OGX URL is a mistake.
if [ "$OGX_MCP" -eq 1 ] && [ -z "$OGX_URL" ]; then
  [ "$OGX_MCP_FLAG" -eq 1 ] && { echo "--ogx-mcp requires --ogx-url" >&2; exit 2; }
  OGX_MCP=0
fi
if [ ${#AGENTS[@]} -eq 0 ] && [ -n "${DEMO_AGENTS:-}" ]; then read -r -a AGENTS <<<"$DEMO_AGENTS"; fi
[ -n "$ENTRY_URL" ] || [ ${#AGENTS[@]} -gt 0 ] || { usage; exit 2; }
if [ -n "$MCP_CONTRAST" ]; then
  [ -n "$MCP_TOOL" ] || { echo "--mcp-contrast requires --mcp-tool: the contrast hop makes the same call" >&2; exit 2; }
  [ -z "$ENTRY_URL" ] || { echo "--mcp-contrast adds its own hop and does not apply with --entry-url" >&2; exit 2; }
  spec="${MCP_CONTRAST%%=*}"
  case "$spec" in */*) [ "${spec#*/}" != "" ] || spec="" ;; *) spec="" ;; esac
  [ -n "$spec" ] || { echo "--mcp-contrast expects namespace/serviceaccount[=Name]: $MCP_CONTRAST" >&2; exit 2; }
  AGENTS+=("$MCP_CONTRAST"); CONTRAST_STEP=${#AGENTS[@]}
fi
if [ -n "$MCP_ARGS_GUARDED" ]; then
  [ -n "$MCP_TOOL" ] || { echo "--mcp-args-guarded requires --mcp-tool: the guarded call repeats the same tool" >&2; exit 2; }
  [ -z "$ENTRY_URL" ] || { echo "--mcp-args-guarded adds its own step and does not apply with --entry-url" >&2; exit 2; }
fi

# Traces go to OpenShift AI's collector (data-science-collector in redhat-ods-monitoring, the
# endpoint the Instrumentation in manifests/08-opentelemetry.yaml points at); OTLP_ENDPOINT
# overrides it.
OTLP="${OTLP_ENDPOINT:-http://data-science-collector-collector.redhat-ods-monitoring.svc.cluster.local:4318}"
PIP="${PIP_PACKAGES:-opentelemetry-sdk opentelemetry-exporter-otlp-proto-http spiffe}"
# Air-gapped clusters, two knobs (both optional, read from demo.env): the probe pod imports the
# packages first and skips pip when the image already has them; PIP_INDEX_URL (and
# PIP_TRUSTED_HOST when the mirror's cert is not trusted) points pip at an internal PyPI mirror.
PIP_INDEX_URL="${PIP_INDEX_URL:-}"; PIP_TRUSTED_HOST="${PIP_TRUSTED_HOST:-}"
# Every step below needs a working cluster login. An expired one (a Keycloak login lasts minutes)
# otherwise surfaces later as "service account not found" or an empty gateway host.
if ! who_err="$(oc whoami 2>&1)"; then
  echo "oc cannot reach the cluster as context '$(oc config current-context 2>/dev/null)': $who_err" >&2
  echo "Log in again (oc login ...) or point KUBECONFIG at a working kubeconfig, then rerun." >&2
  exit 1
fi
RUN_ID="$(date +%s)"
MCP_URL="${DEMO_MCP_URL:-http://mcp-gateway-openshift-default.openshift-ingress.svc.cluster.local:8080/mcp}"
MCP_HOST="${DEMO_MCP_HOST:-}"
if [ -z "$MCP_HOST" ] && { [ -n "$MCP_TOOL" ] || [ -n "$MCP_LIST" ] || [ "${OGX_MCP:-0}" = 1 ]; }; then
  MCP_HOST="mcp.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)"
fi
python3 -c 'import json,sys; json.loads(sys.argv[1])' "$MCP_ARGS" 2>/dev/null \
  || { echo "--mcp-args is not valid JSON: $MCP_ARGS" >&2; exit 2; }
if [ -n "$MCP_ARGS_GUARDED" ]; then
  python3 -c 'import json,sys; json.loads(sys.argv[1])' "$MCP_ARGS_GUARDED" 2>/dev/null \
    || { echo "--mcp-args-guarded is not valid JSON: $MCP_ARGS_GUARDED" >&2; exit 2; }
fi
if [ -n "$ENTRY_BODY" ]; then
  python3 -c 'import json,sys; json.loads(sys.argv[1])' "$ENTRY_BODY" 2>/dev/null \
    || { echo "--entry-body is not valid JSON: $ENTRY_BODY" >&2; exit 2; }
fi
# "$NS" in the entry body becomes the entry namespace, as in the MCP arguments.
if [ -n "$ENTRY_NAMESPACE" ]; then ENTRY_BODY="${ENTRY_BODY//\$NS/$ENTRY_NAMESPACE}"; fi
ENTRY_CT=""
[ -n "$ENTRY_BODY" ] && ENTRY_CT="application/json"
DEMO_T0="$(date +%s%N)"; DEMO_PACE="${DEMO_PACE:-1.0}"

# One hop: read context from env, open a span as this agent, print the context for the next hop.
read -r -d '' HOP_PY <<'PY' || true
import os
from opentelemetry import trace, baggage, context, propagate
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.sdk.resources import Resource
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from spiffe import WorkloadApiClient

import json, sys, urllib.request
from opentelemetry.trace import SpanKind
name, user, step = os.environ["AGENT_NAME"], os.environ["USER_ID"], os.environ["STEP"]
plan, t0 = json.loads(os.environ["DEMO_PLAN"]), int(os.environ["DEMO_T0"])
at = lambda sec: t0 + int(sec * 1e9)          # planned offset (s) -> epoch ns
import time
for _try in range(15):                         # SPIRE registers a new pod a few seconds after it starts
    try:
        sid = str(WorkloadApiClient().fetch_x509_svid().spiffe_id); break
    except Exception:
        if _try == 14: raise
        time.sleep(2)
tp = TracerProvider(resource=Resource.create({"service.name": name}))
tp.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=os.environ["OTLP"] + "/v1/traces")))
trace.set_tracer_provider(tp)
carrier = {k: v for k, v in (("traceparent", os.environ.get("TRACEPARENT", "")),
                             ("baggage", os.environ.get("BAGGAGE", ""))) if v}
ctx = propagate.extract(carrier) if carrier else context.get_current()
if not baggage.get_baggage("user.id", ctx):
    ctx = baggage.set_baggage("user.id", user, ctx)
tok = context.attach(ctx)
def mcp_rpc(body, tok, url, host, trace_headers=None, sid=None):
    """One POST to the MCP gateway; returns (http_status, parsed response or None)."""
    h = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
         "Authorization": "Bearer " + tok, "Host": host, **(trace_headers or {})}
    if sid and sid[0]: h["Mcp-Session-Id"] = sid[0]
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers=h, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            if sid is not None: sid[0] = sid[0] or r.headers.get("Mcp-Session-Id")
            raw, code = r.read().decode(), r.status
    except urllib.error.HTTPError as e:
        return e.code, None
    data = next((l[5:].strip() for l in raw.splitlines() if l.startswith("data:")), raw.strip())
    return code, (json.loads(data) if data else None)

def ogx_call(ctx_for_headers):
    """One real POST /v1/responses to OGX with a Keycloak user token (DEMO_OGX_TOKEN).
    Carries this span's traceparent and the baggage user.id, so OGX continues the trace.
    Returns (http_status, summary, response_bytes)."""
    url, model = os.environ["OGX_URL"].rstrip("/"), os.environ["OGX_MODEL"]
    body = {"model": model, "input": "Reply with one short sentence that greets the user."}
    if os.environ.get("OGX_MCP") == "1":
        # A question only a tool can answer, so the model calls it and OGX records an
        # invoke_mcp_tool span. allowed_tools keeps the tool list (and the prompt) small.
        mcp_tool = os.environ.get("MCP_TOOL") or "openshift_pods_list_in_namespace"
        body["input"] = ("Use the %s tool to list the pods in the namespace %s, then answer in one "
                         "sentence with how many there are." % (mcp_tool, os.environ.get("NS", "default")))
        # OGX is the MCP client here. It reaches the gateway through its public route (the
        # in-cluster service URL needs a Host header OGX does not send; OGX trusts the ingress
        # CA through spec.tls.trust), and sends the token from "authorization" as a bearer token
        # (OGX rejects an Authorization key under "headers"), so the gateway's TokenReview sees
        # this agent's service account and the MCP server applies the agent's RBAC.
        satok = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
        body["tools"] = [{"type": "mcp", "server_label": "mcp-gateway",
                          "server_url": "https://%s/mcp" % os.environ["MCP_HOST"],
                          "authorization": satok,
                          "allowed_tools": [mcp_tool],
                          "require_approval": "never"}]
    # A question of the presenter's own (--ogx-prompt / DEMO_OGX_PROMPT) replaces the default;
    # $NS becomes the agent's namespace. With --ogx-mcp, ask something the tool can answer.
    custom = os.environ.get("OGX_PROMPT", "")
    if custom:
        body["input"] = custom.replace("$NS", os.environ.get("NS", ""))
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    tok = os.environ.get("OGX_TOKEN", "")
    if tok:
        headers["Authorization"] = "Bearer " + tok
    propagate.inject(headers, context=ctx_for_headers)
    req = urllib.request.Request(url + "/v1/responses", data=json.dumps(body).encode(),
                                 headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            raw, code = r.read().decode(), r.status
    except urllib.error.HTTPError as e:
        return e.code, "refused: HTTP %s" % e.code, 0
    try:
        text = json.loads(raw).get("output_text", "")
    except ValueError:
        text = raw[:120]
    return code, (text or raw)[:160].replace("\n", " "), len(raw)

def mcp_call(ctx_for_headers, args_env="MCP_ARGS"):
    """One real tools/call through the MCP gateway with this pod's service account token.
    args_env names the env var carrying the tool arguments, so the guarded call (below) reuses
    this code with MCP_ARGS_GUARDED. Returns (is_error, summary, result_bytes, http_status)."""
    url, host, tool = os.environ["MCP_URL"], os.environ["MCP_HOST"], os.environ["MCP_TOOL"]
    args = json.loads(os.environ.get(args_env) or "{}")
    args = json.loads(json.dumps(args).replace("$NS", os.environ.get("NS", "")))
    tok = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    trace_headers = {}; propagate.inject(trace_headers, context=ctx_for_headers)
    sid = [None]
    code, _ = mcp_rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "demo-trace", "version": "1"}}},
        tok, url, host, trace_headers, sid)
    if code != 200:
        return True, "initialize failed: HTTP %s" % code, 0, code
    mcp_rpc({"jsonrpc": "2.0", "method": "notifications/initialized"}, tok, url, host, trace_headers, sid)
    code, res = mcp_rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": tool, "arguments": args}},
                        tok, url, host, trace_headers, sid)
    if code != 200 or not res:
        return True, "tools/call failed: HTTP %s" % code, 0, code
    if "error" in res:
        return True, str(res["error"].get("message", res["error"]))[:200], 0, code
    r = res.get("result", {})
    text = " ".join(c.get("text", "") for c in r.get("content", []) if c.get("type") == "text")
    return bool(r.get("isError")), text[:200].replace("\n", " "), len(json.dumps(r)), code

def mcp_list():
    """initialize, then tools/list; print one DEMO_TOOL=<name> line per tool."""
    url, host = os.environ["MCP_URL"], os.environ["MCP_HOST"]
    tok = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
    sid = [None]
    code, _ = mcp_rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "demo-trace", "version": "1"}}},
        tok, url, host, sid=sid)
    if code != 200:
        sys.exit("initialize failed: HTTP %s" % code)
    mcp_rpc({"jsonrpc": "2.0", "method": "notifications/initialized"}, tok, url, host, sid=sid)
    code, res = mcp_rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, tok, url, host, sid=sid)
    if code != 200 or not res:
        sys.exit("tools/list failed: HTTP %s" % code)
    if "error" in res:
        sys.exit(str(res["error"].get("message", res["error"]))[:200])
    for t in res.get("result", {}).get("tools", []):
        print("DEMO_TOOL=" + t.get("name", ""))

if os.environ.get("MCP_LIST"):
    mcp_list(); raise SystemExit(0)

tracer = trace.get_tracer("demo-trace")
ids = {"user.id": baggage.get_baggage("user.id") or user, "spiffe.id": sid}
span = tracer.start_span(f"{name}.handle", kind=SpanKind.SERVER, start_time=at(plan["start"]),
                         attributes={**ids, "demo.step": int(step)})
sctx = trace.set_span_in_context(span)
out = {}
mcp_report = None
mcp_guarded_report = None
ogx_report = None
for w in plan["steps"]:
    if w.get("ogx") and os.environ.get("OGX_URL"):
        # A real call to OGX: a client span that OGX's SERVER span becomes a child of, because
        # the request carries this span's traceparent. Placed at the planned start, measured
        # duration kept as an attribute (the model may run longer than the planned slot).
        from opentelemetry.trace import Status, StatusCode
        child = tracer.start_span("POST /v1/responses", context=sctx, kind=SpanKind.CLIENT,
                                  start_time=at(w["start"]),
                                  attributes={**ids, "demo.simulated": False,
                                              "http.request.method": "POST",
                                              "server.address": os.environ["OGX_URL"].split("//")[-1],
                                              "gen_ai.request.model": os.environ["OGX_MODEL"]})
        t = time.time()
        code, summary, nbytes = ogx_call(trace.set_span_in_context(child, sctx))
        ms = (time.time() - t) * 1000
        child.set_attribute("http.response.status_code", int(code or 0))
        child.set_attribute("demo.measured_duration_ms", round(ms, 1))
        if nbytes:
            child.set_attribute("demo.response.bytes", nbytes)
        if int(code or 0) >= 400:
            child.set_status(Status(StatusCode.ERROR, summary[:120]))
        # OGX's spans continue from THIS client span: propagate from its context, so the
        # printed DEMO_TRACEPARENT is the parent OGX's SERVER span nests under.
        propagate.inject(out, context=trace.set_span_in_context(child, sctx))
        child.end(end_time=min(at(w["start"]) + int(ms * 1e6), at(w["end"])))
        ogx_report = (os.environ["OGX_MODEL"], code, round(ms), summary)
        continue
    if w.get("mcp") and os.environ.get("MCP_TOOL"):
        # A real call: placed at the planned start, with its measured duration (clamped to the
        # planned slot, so it stays inside its parent; the measured value is kept as an attribute).
        from opentelemetry.trace import Status, StatusCode
        tool = os.environ["MCP_TOOL"]
        child = tracer.start_span("tools/call " + tool, context=sctx, kind=SpanKind.CLIENT,
                                  start_time=at(w["start"]),
                                  attributes={**ids, "demo.simulated": False, "mcp.method.name": "tools/call",
                                              "gen_ai.tool.name": tool, "server.address": os.environ["MCP_HOST"]})
        t = time.time()
        is_err, summary, nbytes, code = mcp_call(trace.set_span_in_context(child, sctx))
        ms = (time.time() - t) * 1000
        child.set_attribute("mcp.tool.is_error", is_err)
        child.set_attribute("mcp.result.bytes", nbytes)
        child.set_attribute("http.response.status_code", int(code or 0))
        child.set_attribute("demo.measured_duration_ms", round(ms, 1))
        if is_err:
            child.set_status(Status(StatusCode.ERROR, summary[:120]))
        child.end(end_time=min(at(w["start"]) + int(ms * 1e6), at(w["end"])))
        mcp_report = (tool, is_err, round(ms), summary)
        continue
    if w.get("mcp_guarded") and os.environ.get("MCP_ARGS_GUARDED"):
        # The guardrail test (16): the same tool again with arguments that should trip a rail.
        # Same span shape as the mcp step; the bash side labels the outcome from the report.
        from opentelemetry.trace import Status, StatusCode
        tool = os.environ["MCP_TOOL"]
        child = tracer.start_span("tools/call " + tool + " (guarded)", context=sctx, kind=SpanKind.CLIENT,
                                  start_time=at(w["start"]),
                                  attributes={**ids, "demo.simulated": False, "mcp.method.name": "tools/call",
                                              "gen_ai.tool.name": tool, "server.address": os.environ["MCP_HOST"]})
        t = time.time()
        is_err, summary, nbytes, code = mcp_call(trace.set_span_in_context(child, sctx), "MCP_ARGS_GUARDED")
        ms = (time.time() - t) * 1000
        child.set_attribute("mcp.tool.is_error", is_err)
        child.set_attribute("mcp.result.bytes", nbytes)
        child.set_attribute("http.response.status_code", int(code or 0))
        child.set_attribute("demo.measured_duration_ms", round(ms, 1))
        if is_err:
            child.set_status(Status(StatusCode.ERROR, summary[:120]))
        child.end(end_time=min(at(w["start"]) + int(ms * 1e6), at(w["end"])))
        mcp_guarded_report = (code, is_err, round(ms), summary)
        continue
    kind = SpanKind.CLIENT if w.get("call") else SpanKind.INTERNAL
    child = tracer.start_span(w["name"], context=sctx, kind=kind, start_time=at(w["start"]),
                              attributes={**ids, "demo.simulated": True})
    if w.get("call"):                          # the next agent's span nests under this step
        propagate.inject(out, context=trace.set_span_in_context(child, sctx))
    child.end(end_time=at(w["end"]))
if not out:
    propagate.inject(out, context=sctx)
tid = format(span.get_span_context().trace_id, "032x")
span.end(end_time=at(plan["end"]))
context.detach(tok); tp.shutdown()
print("DEMO_TRACEPARENT=" + out.get("traceparent", ""))
print("DEMO_BAGGAGE=" + out.get("baggage", ""))
print("DEMO_TRACE_ID=" + tid)
print("DEMO_SPIFFE_ID=" + sid)
if mcp_report:
    print("DEMO_MCP=%s|%s|%s|%s" % mcp_report)
if mcp_guarded_report:
    print("DEMO_MCP_GUARDED=%s|%s|%s|%s" % mcp_guarded_report)
if ogx_report:
    print("DEMO_OGX=%s|%s|%s|%s" % ogx_report)
PY

TRACEPARENT=""; BAGGAGE=""; TRACE_ID=""

# Entry mode with a namespace: the shell the entry pod runs (headers and body arrive as env, never
# on a command line; the body goes through a file so nothing but the URL is an argument).
read -r -d '' ENTRY_RUN <<'RUN' || true
set -u
[ -n "${ENTRY_BODY:-}" ] && printf %s "$ENTRY_BODY" > /tmp/entry-req
args=(-X "$ENTRY_METHOD" -H "traceparent: $TRACEPARENT" -H "baggage: $BAGGAGE")
[ -n "${ENTRY_CT:-}" ] && args+=(-H "content-type: $ENTRY_CT")
[ -n "${ENTRY_BODY:-}" ] && args+=(--data-binary @/tmp/entry-req)
code="$(curl -sk -o /tmp/entry-resp -w '%{http_code}' "${args[@]}" "$ENTRY_URL")"; rc=$?
echo "DEMO_HTTP_CODE=$code"
echo "DEMO_CURL_RC=$rc"
[ -s /tmp/entry-resp ] && cat /tmp/entry-resp
exit "$rc"
RUN

# The timeline: one JSON plan per hop (offsets in seconds from DEMO_T0). Built from the last agent
# back, because each agent's "call" step has to last as long as the next agent's whole span.
plan_hops() {
  DEMO_PACE="$DEMO_PACE" MCP_TOOL="$MCP_TOOL" OGX_URL="$OGX_URL" CONTRAST="$([ -n "$MCP_CONTRAST" ] && echo 1)" MCP_ARGS_GUARDED="$MCP_ARGS_GUARDED" python3 -I -c '
import json, os, random, sys
names, pace = sys.argv[1:], float(os.environ["DEMO_PACE"])
use_mcp = bool(os.environ.get("MCP_TOOL"))
use_guarded = bool(os.environ.get("MCP_ARGS_GUARDED"))
use_ogx = bool(os.environ.get("OGX_URL"))
# With --mcp-contrast the contrast account is an extra hop after the last real agent: the real
# agent still makes the allowed call (and the OGX call), and the contrast hop makes the same call.
contrast = bool(os.environ.get("CONTRAST"))
real_last = len(names) - (2 if contrast else 1)
r = lambda a, b: round(random.uniform(a, b) * pace, 3)
def build(i):
    # plan for hop i starting at offset 0, and its duration
    t, steps = 0.05, []
    last = i == real_last
    mcp_here = use_mcp and (last or (contrast and i + 1 == len(names)))
    for n, a, b in (("think", 1.2, 2.4), ("tool lookup", 0.6, 1.4)):
        if n == "tool lookup" and mcp_here:
            n, a, b = "mcp", 1.5, 2.0       # the real tools/call; its slot, not its duration
        d = r(a, b); steps.append({"name": n, "start": t, "end": t + d, "mcp": n == "mcp"}); t += d + 0.05
    if last and use_guarded:
        d = r(1.0, 1.5)                    # the guarded tools/call; its slot, not its duration
        steps.append({"name": "mcp-guarded", "start": t, "end": t + d, "mcp_guarded": True}); t += d + 0.05
    if last and use_ogx:
        d = r(6.0, 12.0)                   # the real POST /v1/responses; model time may exceed the slot
        steps.append({"name": "ogx", "start": t, "end": t + d, "ogx": True}); t += d + 0.05
    if i + 1 < len(names):
        sub, sd = build(i + 1)
        steps.append({"name": "call " + names[i + 1], "start": t, "end": t + sd + 0.2, "call": True,
                      "sub": sub, "sub_start": t + 0.1})
        t += sd + 0.25
    d = r(0.4, 1.0); steps.append({"name": "write answer", "start": t, "end": t + d}); t += d + 0.05
    return {"start": 0, "steps": steps, "end": t}, t
def shift(p, off):
    return {"start": p["start"] + off, "end": p["end"] + off,
            "steps": [{k: (v + off if k in ("start", "end") else v) for k, v in s.items()
                       if k not in ("sub", "sub_start")} for s in p["steps"]]}
plans, off = [], 0.0
p = build(0)[0]
while p:
    plans.append(shift(p, off))
    call = next((s for s in p["steps"] if s.get("call")), None)
    p, off = (call["sub"], off + call["sub_start"]) if call else (None, off)
for x in plans:
    print(json.dumps(x, separators=(",", ":")))' "$@"
}

if [ $DRY -eq 1 ]; then
  echo "Dry run: user.id=$USER_ID  collector=$OTLP  image=$IMAGE"
  [ -n "$PIP_INDEX_URL" ] && echo "  pip: --index-url $PIP_INDEX_URL${PIP_TRUSTED_HOST:+ --trusted-host $PIP_TRUSTED_HOST} (pip is skipped when the image already has the packages)"
  if [ "$SANDBOX" -eq 1 ]; then
    echo "  sandbox: the hops run as Sandbox CRs (Agent Sandbox, step 24); each lives at most ${SANDBOX_TTL} min (spec.shutdownTime, spec.shutdownPolicy Delete)"
    if ! oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then
      echo "  WARNING: the Agent Sandbox CRD sandboxes.agents.x-k8s.io was not found — apply manifests/24-agent-sandbox.yaml (AGENT_SANDBOX_ENABLED=true) first"
    fi
  fi
  [ -z "$ENTRY_URL" ] && [ -n "$MCP_TOOL" ] && echo "  MCP: the last agent calls $MCP_TOOL $MCP_ARGS via $MCP_URL (Host $MCP_HOST)"
  [ -z "$ENTRY_URL" ] && [ -n "$MCP_ARGS_GUARDED" ] && echo "  MCP guarded: the last agent calls $MCP_TOOL $MCP_ARGS_GUARDED again — HTTP 403 (blocked by guardrails) is the expected result"
  [ -n "$OGX_URL" ] && [ -n "$OGX_PROMPT" ] && echo "  OGX prompt: $OGX_PROMPT"
  [ -n "$OGX_URL" ] && echo "  OGX: the last agent POSTs $OGX_URL/v1/responses (model $OGX_MODEL$([ "$OGX_MCP" -eq 1 ] && echo ", MCP tool server https://$MCP_HOST/mcp"), token $([ -n "$OGX_TOKEN" ] && echo present || echo "MISSING — an OGX with AUTH_ISSUER set will refuse with 401"))"
  [ -n "$MCP_LIST" ] && { echo "  would list the MCP gateway's tools as the first agent's service account via $MCP_URL (Host $MCP_HOST)"; exit 0; }
  if [ -n "$ENTRY_URL" ]; then
    etrace="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"; espan="$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
    echo "  would send $ENTRY_METHOD $ENTRY_URL"
    echo "  from: $([ -n "$ENTRY_NAMESPACE" ] && echo "short-lived pod demo-entry-${RUN_ID} in namespace $ENTRY_NAMESPACE" || echo "the workstation")"
    echo "  headers: traceparent: 00-${etrace}-${espan}-01"
    echo "           baggage: user.id=${USER_ID}"
    [ -n "$ENTRY_CT" ] && echo "           content-type: ${ENTRY_CT}"
    [ -n "$ENTRY_BODY" ] && echo "  body: ${ENTRY_BODY}"
    exit 0
  fi
  step=0
  for a in "${AGENTS[@]}"; do
    step=$((step + 1)); spec="${a%%=*}"; disp="${a#*=}"; [ "$disp" = "$a" ] && disp="${spec#*/}"
    ns="${spec%%/*}"; sa="${spec#*/}"
    if oc get sa "$sa" -n "$ns" >/dev/null 2>&1; then ok="exists"; else ok="NOT FOUND"; fi
    if [ "$SANDBOX" -eq 1 ]; then kind_word="Sandbox CR"; else kind_word="pod"; fi
    echo "  hop $step: $disp -> $kind_word demo-hop-${RUN_ID}-${step} in $ns as serviceaccount $sa ($ok)"
    echo "          expected spiffe.id: spiffe://<trust-domain>/ns/$ns/sa/$sa"
    [ "$step" = "$CONTRAST_STEP" ] && echo "          contrast: the same tool call, no RBAC — a refusal is expected"
  done
  exit 0
fi

if [ -n "$ENTRY_URL" ]; then
  TRACE_ID="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"; SPAN_ID="$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
  if [ -n "$ENTRY_NAMESPACE" ]; then
    echo "==> Calling $ENTRY_URL as user $USER_ID from a short-lived pod in namespace $ENTRY_NAMESPACE"
    pod="demo-entry-${RUN_ID}"
    ENTRY_URL="$ENTRY_URL" ENTRY_METHOD="$ENTRY_METHOD" ENTRY_CT="$ENTRY_CT" ENTRY_BODY="$ENTRY_BODY" \
    TRACEPARENT="00-${TRACE_ID}-${SPAN_ID}-01" BAGGAGE="user.id=${USER_ID}" \
    POD="$pod" NS="$ENTRY_NAMESPACE" IMAGE="$IMAGE" ENTRY_RUN="$ENTRY_RUN" python3 -I -c '
import json, os
e = os.environ
env = [{"name": k, "value": e[k]} for k in ("ENTRY_URL", "ENTRY_METHOD", "ENTRY_CT", "ENTRY_BODY", "TRACEPARENT", "BAGGAGE")]
env += [{"name": "HOME", "value": "/tmp"}]
print(json.dumps({"apiVersion": "v1", "kind": "Pod",
  "metadata": {"name": e["POD"], "namespace": e["NS"], "labels": {"agent-identity": "true", "app": "demo-trace"}},
  "spec": {"restartPolicy": "Never", "automountServiceAccountToken": False,
    "securityContext": {"runAsNonRoot": True, "seccompProfile": {"type": "RuntimeDefault"}},
    "containers": [{"name": "entry", "image": e["IMAGE"], "env": env, "command": ["bash", "-c", e["ENTRY_RUN"]],
      "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}}]}}))' | oc apply -f - >/dev/null
    for _ in $(seq 1 60); do
      ph=$(oc get pod "$pod" -n "$ENTRY_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null)
      case "$ph" in Succeeded|Failed) break ;; esac; sleep 3
    done
    out=$(oc logs "$pod" -n "$ENTRY_NAMESPACE" 2>&1 || true)
    oc delete pod "$pod" -n "$ENTRY_NAMESPACE" --wait=false >/dev/null 2>&1 || true
    code="$(sed -n 's/^DEMO_HTTP_CODE=//p' <<<"$out" | head -n 1)"
    if [ -z "$code" ]; then
      echo "    entry request failed:"; tail -5 <<<"$out" | sed 's/^/    /'; exit 1
    fi
    body="$(grep -v '^DEMO_HTTP_CODE=' <<<"$out" | grep -v '^DEMO_CURL_RC=' | head -c 300)"
    cur_rc="$(sed -n 's/^DEMO_CURL_RC=//p' <<<"$out" | head -n 1)"
  else
    echo "==> Calling $ENTRY_URL as user $USER_ID from the workstation"
    tmpbody="$(mktemp)"
    curl_args=(-sk -o "$tmpbody" -w '%{http_code}' -X "$ENTRY_METHOD"
               -H "traceparent: 00-${TRACE_ID}-${SPAN_ID}-01" -H "baggage: user.id=${USER_ID}")
    [ -n "$ENTRY_CT" ] && curl_args+=(-H "content-type: ${ENTRY_CT}")
    [ -n "$ENTRY_BODY" ] && curl_args+=(--data-binary "$ENTRY_BODY")
    cur_rc=0
    code="$(curl "${curl_args[@]}" "$ENTRY_URL")" || { cur_rc=$?; code="000"; }
    body="$(head -c 300 "$tmpbody")"; rm -f "$tmpbody"
  fi
  echo "    HTTP ${code}"
  [ -n "$body" ] && { printf '%s' "$body" | sed 's/^/    /'; echo; }
  if [ "${cur_rc:-1}" != "0" ]; then
    echo "    the request never got an HTTP response (curl exit ${cur_rc:-?}); the agent is unreachable from" >&2
    [ -n "$ENTRY_NAMESPACE" ] && echo "    the pod in $ENTRY_NAMESPACE" >&2 || echo "    the workstation" >&2
    echo "Trace ID: $TRACE_ID   (user.id = $USER_ID)"
    exit 1
  fi
else
  names=(); for a in "${AGENTS[@]}"; do spec="${a%%=*}"; d="${a#*=}"; [ "$d" = "$a" ] && d="${spec#*/}"; names+=("$d"); done
  mapfile -t PLANS < <(plan_hops "${names[@]}")
  if [ "$SANDBOX" -eq 1 ] && ! oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then
    echo "the Agent Sandbox CRD sandboxes.agents.x-k8s.io is missing — apply manifests/24-agent-sandbox.yaml (AGENT_SANDBOX_ENABLED=true) first" >&2
    exit 1
  fi
  step=0
  for a in "${AGENTS[@]}"; do
    step=$((step + 1)); spec="${a%%=*}"; disp="${a#*=}"; [ "$disp" = "$a" ] && disp="${spec#*/}"
    ns="${spec%%/*}"; sa="${spec#*/}"
    if ! err="$(oc get sa "$sa" -n "$ns" 2>&1 >/dev/null)"; then
      case "$err" in
        *NotFound*|*"not found"*) echo "service account $ns/$sa not found" >&2 ;;
        *) echo "could not check service account $ns/$sa: $err" >&2
           echo "  oc is using context '$(oc config current-context 2>/dev/null)'; a Keycloak login expires after a few minutes. Log in again or set KUBECONFIG." >&2 ;;
      esac
      exit 1
    fi
    echo "==> Hop $step: $disp (namespace $ns, service account $sa)"
    [ "$step" = "$CONTRAST_STEP" ] && echo "    contrast account: no RBAC — the refusal is the point"
    if [ "$SANDBOX" -eq 1 ]; then
      echo "    as a Sandbox CR (Agent Sandbox), expiry in ${SANDBOX_TTL} min"
      SANDBOX_SHUTDOWN_TIME="$(date -u -d "+${SANDBOX_TTL} minutes" '+%Y-%m-%dT%H:%M:%SZ')"
    fi
    pod="demo-hop-${RUN_ID}-${step}"
    # shellcheck disable=SC2016  # the single quotes are intentional: the python code reads these from os.environ
    AGENT_NAME="$disp" STEP="$step" NS="$ns" SA="$sa" POD="$pod" IMAGE="$IMAGE" PIP="$PIP" OTLP="$OTLP" \
    PIP_INDEX_URL="$PIP_INDEX_URL" PIP_TRUSTED_HOST="$PIP_TRUSTED_HOST" \
    USER_ID="$USER_ID" TRACEPARENT="$TRACEPARENT" BAGGAGE="$BAGGAGE" HOP_PY="$HOP_PY" \
    DEMO_T0="$DEMO_T0" DEMO_PLAN="${PLANS[$((step - 1))]}" \
    MCP_TOOL="$MCP_TOOL" MCP_ARGS="$MCP_ARGS" MCP_URL="$MCP_URL" MCP_HOST="$MCP_HOST" MCP_LIST="$MCP_LIST" \
    MCP_ARGS_GUARDED="$MCP_ARGS_GUARDED" \
    OGX_URL="$OGX_URL" OGX_MODEL="$OGX_MODEL" OGX_MCP="$OGX_MCP" OGX_TOKEN="$OGX_TOKEN" OGX_PROMPT="$OGX_PROMPT" \
    SANDBOX="$SANDBOX" SANDBOX_SHUTDOWN_TIME="${SANDBOX_SHUTDOWN_TIME:-}" python3 -I -c '
import json, os, shlex
e = os.environ
env = [{"name": k, "value": e[k]} for k in ("AGENT_NAME", "USER_ID", "STEP", "OTLP", "TRACEPARENT", "BAGGAGE", "HOP_PY", "DEMO_T0", "DEMO_PLAN",
                                      "MCP_TOOL", "MCP_ARGS", "MCP_ARGS_GUARDED", "MCP_URL", "MCP_HOST", "NS", "MCP_LIST",
                                      "OGX_URL", "OGX_MODEL", "OGX_MCP", "OGX_TOKEN", "OGX_PROMPT")]
env += [{"name": "SPIFFE_ENDPOINT_SOCKET", "value": "unix:///spiffe-workload-api/spire-agent.sock"},
        {"name": "HOME", "value": "/tmp"}]
env += [{"name": k, "value": e[k]} for k in ("PIP_INDEX_URL", "PIP_TRUSTED_HOST") if e.get(k)]
# Air-gapped: skip pip entirely when the image already has the packages; otherwise pip runs
# against PyPI or, when set, the internal mirror (PIP_INDEX_URL, PIP_TRUSTED_HOST).
pip_flags = " --index-url " + shlex.quote(e["PIP_INDEX_URL"]) if e.get("PIP_INDEX_URL") else ""
if e.get("PIP_TRUSTED_HOST"):
    pip_flags += " --trusted-host " + shlex.quote(e["PIP_TRUSTED_HOST"])
pod_cmd = ("python3 -c \"import opentelemetry.sdk, opentelemetry.exporter.otlp.proto.http, spiffe\" >/dev/null 2>&1"
           " || pip install -q --disable-pip-version-check --target /tmp/py" + pip_flags + " " + e["PIP"]
           + " >/dev/null 2>&1; PYTHONPATH=/tmp/py python3 -c \"$HOP_PY\"")
pod_spec = {"serviceAccountName": e["SA"], "restartPolicy": "Never",
  "securityContext": {"runAsNonRoot": True, "seccompProfile": {"type": "RuntimeDefault"}},
  "containers": [{"name": "hop", "image": e["IMAGE"], "env": env,
    "command": ["bash", "-c", pod_cmd],
    "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
    "volumeMounts": [{"name": "spiffe", "mountPath": "/spiffe-workload-api", "readOnly": True}]}],
  "volumes": [{"name": "spiffe", "csi": {"driver": "csi.spiffe.io", "readOnly": True}}]}
if e.get("SANDBOX") == "1":
    # Sandbox mode: the SAME pod spec wrapped in a Sandbox CR (agents.x-k8s.io/v1beta1, step 24).
    # The pod labels carry the ClusterSPIFFEID selector from 03 and the egress policy selector
    # (sandboxed-agent); the controller stamps its own sandbox-name-hash on top. The pod shares
    # the Sandbox name. The CR is deleted when the hop output is in — and even if this script
    # dies first, the controller expires it at spec.shutdownTime (shutdownPolicy Delete).
    print(json.dumps({"apiVersion": "agents.x-k8s.io/v1beta1", "kind": "Sandbox",
      "metadata": {"name": e["POD"], "namespace": e["NS"],
                   "labels": {"app": "demo-trace", "sandboxed-agent": "true"}},
      "spec": {"podTemplate": {"metadata": {"labels": {"app": "demo-trace", "agent-identity": "true",
                                                       "sandboxed-agent": "true"}},
                               "spec": pod_spec},
               "shutdownPolicy": "Delete", "shutdownTime": e["SANDBOX_SHUTDOWN_TIME"]}}))
else:
    print(json.dumps({"apiVersion": "v1", "kind": "Pod",
      "metadata": {"name": e["POD"], "namespace": e["NS"], "labels": {"agent-identity": "true", "app": "demo-trace"}},
      "spec": pod_spec}))' | oc apply -f - >/dev/null
    for _ in $(seq 1 60); do
      ph=$(oc get pod "$pod" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)
      case "$ph" in Succeeded|Failed) break ;; esac
      # Sandbox pods may be restarted by the controller, so their phase can stay Running after the
      # hop finished; the python exports its spans (tp.shutdown()) before printing, so the report
      # lines in the log mean the hop is complete.
      if [ "$SANDBOX" -eq 1 ] && oc logs "$pod" -n "$ns" 2>/dev/null | grep -q '^DEMO_TRACE_ID='; then break; fi
      sleep 3
    done
    if [ "$SANDBOX" -eq 1 ]; then
      # The sandbox's pod normally shares the Sandbox's name; if it is not there yet, resolve the
      # pod through the Sandbox's status selector.
      if ! oc get pod "$pod" -n "$ns" -o name >/dev/null 2>&1; then
        sel="$(oc get sandbox "$pod" -n "$ns" -o jsonpath='{.status.selector}' 2>/dev/null || true)"
        found="$(oc get pods -n "$ns" -l "${sel:-app.kubernetes.io/definitely-not-present}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        [ -n "$found" ] && pod="$found"
      fi
      out=$(oc logs "$pod" -n "$ns" 2>&1 || true)
      oc delete sandbox "$pod" -n "$ns" --wait=false >/dev/null 2>&1 || true
    else
      out=$(oc logs "$pod" -n "$ns" 2>&1 || true)
      oc delete pod "$pod" -n "$ns" --wait=false >/dev/null 2>&1 || true
    fi
    if [ -n "$MCP_LIST" ]; then
      grep -q '^DEMO_TOOL=' <<<"$out" || { echo "    tools/list failed:"; tail -5 <<<"$out" | sed 's/^/    /'; exit 1; }
      sed -n 's/^DEMO_TOOL=/    /p' <<<"$out"
      exit 0
    fi
    TRACEPARENT=$(sed -n 's/^DEMO_TRACEPARENT=//p' <<<"$out"); BAGGAGE=$(sed -n 's/^DEMO_BAGGAGE=//p' <<<"$out")
    TRACE_ID=$(sed -n 's/^DEMO_TRACE_ID=//p' <<<"$out"); sid=$(sed -n 's/^DEMO_SPIFFE_ID=//p' <<<"$out")
    [ -n "$TRACEPARENT" ] || { echo "    hop failed:"; tail -5 <<<"$out" | sed 's/^/    /'; exit 1; }
    echo "    spiffe.id: $sid"
    mcp=$(sed -n 's/^DEMO_MCP=//p' <<<"$out")
    if [ -n "$mcp" ]; then
      IFS='|' read -r mtool merr mms msum <<<"$mcp"
      if [ "$step" = "$CONTRAST_STEP" ]; then
        if [ "$merr" = True ]; then
          echo "    MCP tools/call $mtool as $sa: REFUSED AS EXPECTED in ${mms} ms: ${msum:0:110}"
        else
          echo "    UNEXPECTED: the contrast account was NOT refused; it called $mtool ok in ${mms} ms." >&2
          echo "    Check that $ns/$sa has no RoleBindings, or pick an account with none." >&2
        fi
      else
        echo "    MCP tools/call $mtool via $MCP_HOST: $([ "$merr" = True ] && echo ERROR || echo ok) in ${mms} ms: ${msum:0:110}"
      fi
    fi
    mg=$(sed -n 's/^DEMO_MCP_GUARDED=//p' <<<"$out")
    if [ -n "$mg" ]; then
      IFS='|' read -r gcode gerr gms gsum <<<"$mg"
      if [ "$gcode" = "403" ] || [[ "${gsum,,}" == *"blocked by guardrails"* ]]; then
        echo "    BLOCKED BY GUARDRAILS (expected): tools/call $MCP_TOOL with the guarded arguments: HTTP $gcode in ${gms} ms: ${gsum:0:110}"
      else
        echo "    WARNING: the guarded call was NOT blocked (HTTP $gcode, mcp.tool.is_error=$gerr, ${gms} ms): ${gsum:0:110}" >&2
        echo "    Is manifests/16-nemo-mcp-guardrails.yaml applied and mcp.kuadrant.io/guardrails-ref set on the extension?" >&2
      fi
    fi
    ogx=$(sed -n 's/^DEMO_OGX=//p' <<<"$out")
    if [ -n "$ogx" ]; then
      IFS='|' read -r omodel ocode oms osum <<<"$ogx"
      echo "    OGX POST /v1/responses ($omodel): HTTP $ocode in ${oms} ms: ${osum:0:110}"
    fi
  done
fi

echo
echo "Trace ID: $TRACE_ID   (user.id = $USER_ID)"
CONSOLE="$(oc whoami --show-console 2>/dev/null || true)"
[ -n "$CONSOLE" ] && echo "Console:  $CONSOLE/observe/traces  (OpenShift AI's Tempo, tenant redhat-ods-monitoring; search the trace ID or user.id)"
if [ -x ./trace-query.sh ] && [ -z "$ENTRY_URL" ]; then
  sleep 10; echo; ./trace-query.sh "$TRACE_ID" || true
fi
