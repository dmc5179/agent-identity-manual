#!/usr/bin/env bash
# forwarding-check.sh - one command for both teams to see they are in sync: what the platform team's trace
# forwarding looks like right now, and what the logging team should expect to receive (see FORWARDING.md).
#
#   ./forwarding-check.sh                            # redhat-ods-monitoring, last 15m
#   ./forwarding-check.sh --namespace-monitoring NS  # another monitoring namespace
#   ./forwarding-check.sh --since DURATION           # export-error log window (default 15m)
#   ./forwarding-check.sh -h|--help
#
# Sections printed in plain text:
#   1. Where traces are stored: the DSCInitialization's spec.monitoring.traces storage backend,
#      retention and sampleRatio ("unset" = all requests traced). Exits 1 with a clear message
#      when spec.monitoring.traces is absent ("traces are off: see QUICKSTART step 7").
#   2. Exporters to other teams: every spec.monitoring.traces.exporters key with its endpoint.
#      Header names are printed, never header values (they may carry tokens).
#   3. Collector pipeline: the exporters of the traces pipeline of OpenTelemetryCollector
#      data-science-collector, with a warning when a DSCI exporter is not reconciled into it yet.
#   4. Recent export errors: "Exporting failed" lines in the last --since window on every pod of
#      statefulset data-science-collector-collector, with the otelcol.component.id values seen
#      (no full log dump). A PermissionDenied for the Tempo exporter gets the
#      manifests/07-observability.yaml hint (RHAI-110509 workaround, RHAI-136625).
#   5. Log forwarder: the optional ClusterLogForwarder agent-logs in openshift-logging
#      (QUICKSTART steps 19-20): its Ready condition and message, each pipeline with its
#      inputRefs and outputRefs, each output's name, type and URL (header values and secrets are
#      never printed), each application input's includes/excludes namespaces and containers, the
#      collector pods in openshift-logging (ready/total), and which LOG_FWD_* flags are on (the
#      inputs named ogx, agents, gateways, kuadrant). Not set up is fine and does not change the
#      exit code; set up but not Ready exits 1.
#   6. What the logging team receives: the "Find fields by what you want to see" table, extracted from
#      TRACE-FIELDS.md next to this script, so the output and the doc never diverge.
#
# Exit code: 0 when traces are on, no export errors were found and the log forwarder (if any) is
# Ready; 1 when traces are off, export errors were found, or the log forwarder exists but is not
# Ready; 2 on bad options. Read-only; needs oc on PATH and a cluster login.
set -euo pipefail
cd "$(dirname "$0")" || exit 1
SELF="$(basename "$0")"

usage() { sed -n '2,34p' "$SELF"; }

NS_MON="redhat-ods-monitoring"
SINCE="15m"
while [ $# -gt 0 ]; do
  case "$1" in
    --namespace-monitoring)
      [ $# -ge 2 ] || { echo "Error: --namespace-monitoring needs a namespace" >&2; exit 2; }
      NS_MON="$2"; shift 2 ;;
    --since)
      [ $# -ge 2 ] || { echo "Error: --since needs a duration (for example 15m)" >&2; exit 2; }
      SINCE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Error: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
done

command -v oc >/dev/null 2>&1 || { echo "Error: oc is not on PATH" >&2; exit 2; }

warn() { printf '    ! %s\n' "$*"; }

# ---- 1. Where traces are stored ---------------------------------------------------------
echo "Where traces are stored"
if ! oc get dscinitializations.dscinitialization.opendatahub.io >/dev/null 2>&1; then
  echo "    no DSCInitialization found: is OpenShift AI installed on this cluster?" >&2
  exit 1
fi
traces_vals="$(oc get dscinitializations.dscinitialization.opendatahub.io -o jsonpath='{.items[0].spec.monitoring.traces.storage.backend}{"\n"}{.items[0].spec.monitoring.traces.storage.retention}{"\n"}{.items[0].spec.monitoring.traces.sampleRatio}')"
backend="$(sed -n '1p' <<<"$traces_vals")"
retention="$(sed -n '2p' <<<"$traces_vals")"
ratio="$(sed -n '3p' <<<"$traces_vals")"
# A traces stanza without storage is not a state the operator accepts (the patch in
# manifests/07-observability.yaml always sets it), so empty backend and retention together mean
# spec.monitoring.traces is absent: traces are off.
if [ -z "$backend" ] && [ -z "$retention" ]; then
  echo "    traces are off: see QUICKSTART step 7" >&2
  exit 1
fi
echo "    storage backend: ${backend:-?}"
echo "    retention: ${retention:-?}"
echo "    sampleRatio: ${ratio:-unset (all requests traced)}"

# ---- 2. Exporters to other teams --------------------------------------------------------
echo ""
echo "Exporters to other teams"
keys_file="$(mktemp "${TMPDIR:-/tmp}/forwarding-check-keys.XXXXXX")"
trap 'rm -f "$keys_file"' EXIT
exporter_lines="$(oc get dscinitializations.dscinitialization.opendatahub.io -o json \
  | EXPORTER_KEYS_FILE="$keys_file" python3 -c '
import json
import os
import sys

d = json.load(sys.stdin)
items = d.get("items") or []
traces = {}
if items:
    traces = ((items[0].get("spec") or {}).get("monitoring") or {}).get("traces") or {}
exporters = traces.get("exporters") or {}
keys = sorted(exporters)
with open(os.environ["EXPORTER_KEYS_FILE"], "w", encoding="utf-8") as f:
    for key in keys:
        f.write(key + "\n")
if not keys:
    print("    no external exporters (the logging team receives nothing yet; see FORWARDING.md)")
    raise SystemExit
for key in keys:
    cfg = exporters.get(key) or {}
    endpoint = cfg.get("endpoint") or "(endpoint not set)"
    line = "    %s: endpoint=%s" % (key, endpoint)
    headers = cfg.get("headers") or {}
    if headers:
        # Header values may carry tokens: print the names only, never the values.
        line += " (headers set: %s - names only)" % ", ".join(sorted(headers))
    print(line)
')"
printf '%s\n' "$exporter_lines"

# ---- 3. Collector pipeline --------------------------------------------------------------
echo ""
echo "Collector pipeline"
pipe="$(oc get opentelemetrycollectors.opentelemetry.io data-science-collector -n "$NS_MON" \
  -o jsonpath='{.spec.config.service.pipelines.traces.exporters}' 2>/dev/null || true)"
if [ -z "$pipe" ]; then
  warn "opentelemetrycollector data-science-collector (or its traces pipeline) not found in $NS_MON"
else
  pipe_list="${pipe#[}"; pipe_list="${pipe_list%]}"
  echo "    traces pipeline exporters: ${pipe_list:-(none)}"
  # A DSCI exporter counts as reconciled when a pipeline exporter equals its key or contains its
  # last path segment (the operator may rename or prefix exporters when compiling the pipeline).
  read -r -a pipe_toks <<<"$pipe_list"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    last="${key##*/}"
    hit=0
    for tok in "${pipe_toks[@]}"; do
      tok="${tok%,}"
      case "$tok" in "$key"|*"$last"*) hit=1; break ;; esac
    done
    if [ "$hit" -eq 0 ]; then
      warn "DSCI exporter '$key' is not in the traces pipeline (the operator has not reconciled yet)"
    fi
  done < "$keys_file"
fi

# ---- 4. Recent export errors ------------------------------------------------------------
echo ""
echo "Recent export errors (last $SINCE)"
# Counts "Exporting failed" lines and pulls out otelcol.component.id from JSON or console
# (logfmt) otelcol logs; PermissionDenied is tracked on every scanned line. Log lines themselves
# are never printed, so nothing from the logs can leak into the output.
LOG_FILTER_PY="$(cat <<'PYEOF'
import re
import sys

count = 0
components = []
denied = []
for line in sys.stdin:
    m = re.search(r'otelcol\.component\.id["\s:=]+([^\s"\',{}]+)', line)
    cid = m.group(1) if m else "?"
    if "PermissionDenied" in line and cid not in denied:
        denied.append(cid)
    if "Exporting failed" not in line:
        continue
    count += 1
    if cid not in components:
        components.append(cid)
print("count %d" % count)
for c in components:
    print("component %s" % c)
for c in denied:
    print("denied %s" % c)
PYEOF
)"
pods="$(oc get pods -n "$NS_MON" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
  | grep '^data-science-collector-collector-' || true)"
ERRORS=0
total=0
comps_str="|"
denied_str="|"
while IFS= read -r pod; do
  [ -n "$pod" ] || continue
  stats="$(oc logs "$pod" -n "$NS_MON" --since="$SINCE" 2>/dev/null \
    | python3 -c "$LOG_FILTER_PY" || true)"
  n="$(sed -n 's/^count //p' <<<"$stats")"
  n="${n:-0}"
  echo "    $pod: $n \"Exporting failed\" lines"
  total=$((total + n))
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    case "$comps_str" in *"|${c}|"*) ;; *) comps_str="${comps_str}${c}|" ;; esac
  done < <(sed -n 's/^component //p' <<<"$stats")
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    case "$denied_str" in *"|${c}|"*) ;; *) denied_str="${denied_str}${c}|" ;; esac
  done < <(sed -n 's/^denied //p' <<<"$stats")
done <<<"$pods"
if [ "$comps_str" != "|" ]; then
  echo "    otelcol.component.id values seen: ${comps_str#'|'}" | tr -s '|' ',' | sed 's/,$//'
fi
if [ "$denied_str" != "|" ]; then
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    case "$c" in
      *tempo*) warn "PermissionDenied for $c: apply manifests/07-observability.yaml (RHAI-110509 workaround, RHAI-136625)" ;;
      *) warn "PermissionDenied for $c" ;;
    esac
  done < <(tr '|' '\n' <<<"${denied_str#'|'}")
fi
if [ "$total" -gt 0 ] || [ "$denied_str" != "|" ]; then
  ERRORS=1
elif [ -n "$pods" ]; then
  echo "    no export errors in the last $SINCE"
fi

# ---- 5. Log forwarder --------------------------------------------------------------------
echo ""
echo "Log forwarder"
# The optional ClusterLogForwarder agent-logs (manifests/19-logging-operator.yaml plus
# manifests/20-log-forwarder.yaml; QUICKSTART steps 19-20). Not set up is fine and does not
# change the exit code; set up but not Ready does. Header values and secrets are never printed.
FWD_PY="$(cat <<'PYEOF'
import json
import os
import sys

# The four inputs map back to the vars.env flags by name (see manifests/20-log-forwarder.yaml).
FLAG_BY_INPUT = {
    "ogx": "LOG_FWD_OGX",
    "agents": "LOG_FWD_AGENTS",
    "ingress-gateways": "LOG_FWD_GATEWAYS",
    "mcp-gateway": "LOG_FWD_GATEWAYS",
    "guardrails": "LOG_FWD_GUARDRAILS",
    "kuadrant": "LOG_FWD_KUADRANT",
}

d = json.load(sys.stdin)

ready_cond = {}
for c in (d.get("status") or {}).get("conditions") or []:
    if c.get("type") == "Ready":
        ready_cond = c
        break
ready = (ready_cond.get("status") or "").strip()
print("    Ready: %s" % (ready if ready else "(no Ready condition yet)"))
print("    message: %s" % (ready_cond.get("message") or "(no message)"))
print("FWD_READY %s" % (ready if ready else "False"))

spec = d.get("spec") or {}

for p in spec.get("pipelines") or []:
    ins = ", ".join(p.get("inputRefs") or []) or "(none)"
    outs = ", ".join(p.get("outputRefs") or []) or "(none)"
    print("    pipeline %s: inputRefs [%s] outputRefs [%s]" % (p.get("name") or "?", ins, outs))

for o in spec.get("outputs") or []:
    cfg = o.get(o.get("type") or "") or {}
    notes = []
    headers = cfg.get("headers") or {}
    if headers:
        # Header values may carry tokens: print the names only, never the values.
        notes.append("headers set: %s - names only" % ", ".join(sorted(headers)))
    sec_names = sorted({s.get("name") for s in (o.get("secrets") or []) if s.get("name")})
    if sec_names:
        notes.append("secrets referenced: %s - names only" % ", ".join(sec_names))
    suffix = (" (%s)" % "; ".join(notes)) if notes else ""
    print("    output %s: type=%s url=%s%s"
          % (o.get("name") or "?", o.get("type") or "?", cfg.get("url") or "(no url)", suffix))

def entry_str(entry, label):
    bits = []
    if entry.get("namespace") is not None:
        bits.append("namespace=%s" % entry["namespace"])
    if entry.get("container") is not None:
        bits.append("container=%s" % entry["container"])
    if not bits:
        bits.append(json.dumps(entry, sort_keys=True))
    return "%s %s" % (label, " ".join(bits))

defined = []
for i in spec.get("inputs") or []:
    name = i.get("name") or "?"
    itype = i.get("type") or "application"
    if itype == "application":
        app = i.get("application") or {}
        parts = [entry_str(e, "include") for e in app.get("includes") or []]
        parts += [entry_str(e, "exclude") for e in app.get("excludes") or []]
        if parts:
            print("    input %s (application): %s" % (name, "; ".join(parts)))
        else:
            print("    input %s (application): all namespaces and containers" % name)
    else:
        print("    input %s (type %s)" % (name, itype))
    defined.append(name)

# The logging collector is a DaemonSet in openshift-logging; its pods are collector-xxxxx.
pods_total = 0
pods_ready = 0
try:
    with open(os.environ["FWD_PODS_FILE"], encoding="utf-8") as f:
        pod_items = json.load(f).get("items") or []
except Exception:
    pod_items = []
for p in pod_items:
    # Logging 6 names the collector DaemonSet, and so its pods, after the ClusterLogForwarder.
    if not (((p.get("metadata") or {}).get("name")) or "").startswith("agent-logs-"):
        continue
    pods_total += 1
    for c in (p.get("status") or {}).get("conditions") or []:
        if c.get("type") == "Ready" and c.get("status") == "True":
            pods_ready += 1
            break
print("    collector pods in openshift-logging: %d/%d ready" % (pods_ready, pods_total))
print("FWD_PODS %d %d" % (pods_ready, pods_total))

flags_on = [n for n in defined if n in FLAG_BY_INPUT]
if flags_on:
    for n in flags_on:
        print("    %s: on (input %s)" % (FLAG_BY_INPUT[n], n))
else:
    print("    (no inputs named ogx, agents, ingress-gateways, mcp-gateway, guardrails, kuadrant; LOG_FWD_* flags cannot be mapped)")
PYEOF
)"
if ! oc get customresourcedefinitions.apiextensions.k8s.io \
      clusterlogforwarders.observability.openshift.io >/dev/null 2>&1; then
  echo "    log forwarding is not set up (optional; QUICKSTART steps 19-20)"
else
  fwd_json="$(oc get clusterlogforwarders.observability.openshift.io agent-logs \
    -n openshift-logging -o json 2>/dev/null || true)"
  if [ -z "$fwd_json" ]; then
    echo "    log forwarding is not set up (optional; QUICKSTART steps 19-20)"
  else
    fwd_pods_file="$(mktemp "${TMPDIR:-/tmp}/forwarding-check-pods.XXXXXX")"
    trap 'rm -f "$keys_file" "$fwd_pods_file"' EXIT
    oc get pods -n openshift-logging -o json > "$fwd_pods_file" 2>/dev/null || true
    fwd_out="$(printf '%s\n' "$fwd_json" \
      | FWD_PODS_FILE="$fwd_pods_file" python3 -c "$FWD_PY")"
    fwd_ready="$(sed -n 's/^FWD_READY //p' <<<"$fwd_out")"
    fwd_pods="$(sed -n 's/^FWD_PODS //p' <<<"$fwd_out")"   # "<ready> <total>"
    printf '%s\n' "$fwd_out" | sed -e '/^FWD_READY /d' -e '/^FWD_PODS /d'
    if [ "$fwd_ready" != "True" ]; then
      warn "ClusterLogForwarder agent-logs is not Ready (see the condition above)"
      ERRORS=1
    fi
    if [ "${fwd_pods##* }" = "0" ]; then
      warn "no collector pods found in openshift-logging"
    fi
  fi
fi

# ---- 6. What the logging team receives ------------------------------------------------------------
echo ""
echo "What the logging team receives"
# Extracted from TRACE-FIELDS.md next to this script, so the output can never drift from the doc.
if [ -f TRACE-FIELDS.md ]; then
  awk '/^## Find fields by what you want to see/{on=1} on && /^## / && $0 !~ /Find fields/{exit} on{print}' TRACE-FIELDS.md
else
  warn "TRACE-FIELDS.md not found next to the script"
fi
echo "Field reference: TRACE-FIELDS.md"

exit "$ERRORS"

