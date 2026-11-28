#!/usr/bin/env bash
# forwarding-check.sh - one command for both teams to see they are in sync: what team A's trace
# forwarding looks like right now, and what team B should expect to receive (see FORWARDING.md).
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
#   5. What team B receives: the "Find fields by what you want to see" table, extracted from
#      TRACE-FIELDS.md next to this script, so the output and the doc never diverge.
#
# Exit code: 0 when traces are on and no export errors were found; 1 when traces are off or
# export errors were found; 2 on bad options. Read-only; needs oc on PATH and a cluster login.
set -euo pipefail
cd "$(dirname "$0")" || exit 1
SELF="$(basename "$0")"

usage() { sed -n '2,26p' "$SELF"; }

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
    print("    no external exporters (team B receives nothing yet; see FORWARDING.md)")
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

# ---- 5. What team B receives ------------------------------------------------------------
echo ""
echo "What team B receives"
# Extracted from TRACE-FIELDS.md next to this script, so the output can never drift from the doc.
if [ -f TRACE-FIELDS.md ]; then
  awk '/^## Find fields by what you want to see/{on=1} on && /^## / && $0 !~ /Find fields/{exit} on{print}' TRACE-FIELDS.md
else
  warn "TRACE-FIELDS.md not found next to the script"
fi
echo "Field reference: TRACE-FIELDS.md"

exit "$ERRORS"

