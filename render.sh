#!/usr/bin/env bash
# render.sh - fill a YAML file from vars.env and hand it to oc.
#   ./render.sh manifests/01-ztwim.yaml            print the rendered YAML
#   ./render.sh manifests/01-ztwim.yaml --check    server-side dry run (changes nothing)
#   ./render.sh manifests/01-ztwim.yaml --apply    apply
#   "# @if VAR" ... "# @endif" blocks in the file are kept only when VAR is true in vars.env;
#   "# @if A|B" keeps the block when any of A, B is true
# Only variables defined in vars.env are replaced; other ${...} text is left as is.
set -euo pipefail
cd "$(dirname "$0")"
[ -f vars.env ] || { echo "copy vars.env.example to vars.env and fill it in" >&2; exit 1; }
f="${1:?usage: render.sh FILE [--check|--apply]}"; mode="${2:-}"
# The numbered manifests live in manifests/; a bare name such as 01-ztwim.yaml also works.
[ -f "$f" ] || { [ -f "manifests/$f" ] && f="manifests/$f"; }
[ -f "$f" ] || { echo "no such file: $f (the numbered files are in manifests/)" >&2; exit 1; }
set -a; . ./vars.env; set +a
vars="$(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/${\1}/p' vars.env | tr '\n' ' ')"
# Flag blocks (before envsubst): the "# @if VAR" and "# @endif" marker lines are dropped, and the
# lines between them are kept only when VAR is exactly "true" in vars.env; unknown or unset counts
# as false. "# @if A|B|C" keeps the block when at least one of them is "true". Blocks may be nested (20-log-forwarder.yaml needs one level): an inner block is kept
# only when every block around it is kept too.
out="$(awk '
  BEGIN { depth = 0; nfalse = 0 }   # numeric from the start: falseat[""] != falseat[0] in awk
  /^[[:space:]]*#[[:space:]]*@if[[:space:]]+[A-Za-z_][A-Za-z0-9_]*(\|[A-Za-z_][A-Za-z0-9_]*)*[[:space:]]*$/ {
    v = $0
    sub(/^[[:space:]]*#[[:space:]]*@if[[:space:]]+/, "", v)
    sub(/[[:space:]]+$/, "", v)
    n = split(v, names, "|"); on = 0
    for (i = 1; i <= n; i++) if (ENVIRON[names[i]] == "true") on = 1
    falseat[depth] = !on
    if (falseat[depth]) nfalse++
    depth++
    next
  }
  /^[[:space:]]*#[[:space:]]*@endif[[:space:]]*$/ {
    if (depth > 0) {
      depth--
      if (falseat[depth]) nfalse--
      delete falseat[depth]
    }
    next
  }
  nfalse == 0 { print }
' "$f" | envsubst "$vars")"
ph="$(grep -v '^[[:space:]]*#' <<<"$out" | grep -o '<[a-z-]*>' | sort -u | tr '\n' ' ' || true)"
[ -n "$ph" ] && echo "note: $f still has <placeholders> to edit: $ph" >&2
case "$mode" in
  "")       printf '%s\n' "$out" ;;
  --check)  printf '%s\n' "$out" | oc apply --dry-run=server -f - ;;
  --apply)  printf '%s\n' "$out" | oc apply -f - ;;
  *)        echo "unknown option $mode" >&2; exit 2 ;;
esac
