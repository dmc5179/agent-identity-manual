#!/usr/bin/env bash
# render.sh - fill a YAML file from vars.env and hand it to oc.
#   ./render.sh manifests/01-ztwim.yaml            print the rendered YAML
#   ./render.sh manifests/01-ztwim.yaml --check    server-side dry run (changes nothing)
#   ./render.sh manifests/01-ztwim.yaml --apply    apply
#   ./render.sh manifests/01-ztwim.yaml --allow-missing   skip the missing-variable check
#   "# @if VAR" ... "# @endif" blocks in the file are kept only when VAR is true in vars.env;
#   "# @if A|B" keeps the block when any of A, B is true
# Only variables defined in vars.env are replaced; other ${...} text is left as is.
# A ${NAME} that vars.env.example defines but vars.env does not is a mistake: it renders
# literally (hit with KEYCLOAK_ARGOCD_CLIENT and ARGOCD_HOST missing from an older
# vars.env), so render.sh fails and names it; --allow-missing bypasses the check.
set -euo pipefail
cd "$(dirname "$0")"
[ -f vars.env ] || { echo "copy vars.env.example to vars.env and fill it in" >&2; exit 1; }
allow_missing=0
args=()
for a in "$@"; do
  case "$a" in
    --allow-missing) allow_missing=1 ;;
    *) args+=("$a") ;;
  esac
done
[ ${#args[@]} -ge 1 ] && [ ${#args[@]} -le 2 ] || { echo "usage: render.sh FILE [--check|--apply] [--allow-missing]" >&2; exit 1; }
f="${args[0]}"; mode="${args[1]:-}"
# The numbered manifests live in manifests/; a bare name such as 01-ztwim.yaml also works.
[ -f "$f" ] || { [ -f "manifests/$f" ] && f="manifests/$f"; }
[ -f "$f" ] || { echo "no such file: $f (the numbered files are in manifests/)" >&2; exit 1; }
set -a; . ./vars.env; set +a
# ZTWIM's managed Route uses the SPIRE issuer's host as its Route host, and a DNS label is at most
# 63 characters. A longer first label leaves RouteAvailable=False (ManagedRouteCreationFailed)
# while everything else looks healthy, so stop before applying a file that uses the issuer.
# shellcheck disable=SC2016  # literal ${SPIRE_JWT_ISSUER} on purpose
if grep -qF '${SPIRE_JWT_ISSUER}' "$f" && [ -n "${SPIRE_JWT_ISSUER:-}" ]; then
  spire_host="${SPIRE_JWT_ISSUER#*://}"; spire_host="${spire_host%%[/:]*}"
  spire_label="${spire_host%%.*}"
  if [ "${#spire_label}" -gt 63 ]; then
    echo "ERROR: SPIRE_JWT_ISSUER host label '$spire_label' is ${#spire_label} characters; DNS allows 63." >&2
    echo "       Use a short host such as https://spire-oidc.\${APPS_DOMAIN} (the same value in SpireServer and SpireOIDCDiscoveryProvider)." >&2
    exit 1
  fi
fi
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
# Fail when the output still carries a ${NAME} that vars.env.example defines but vars.env
# does not: envsubst only replaces names present in vars.env, so those render literally.
# ${...} that are not vars.env.example names (shell examples in comments) are not checked.
if [ "$allow_missing" -eq 0 ]; then
  missing="$(comm -23 \
    <(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' vars.env.example | sort -u) \
    <(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' vars.env | sort -u))"
  unset_in_output=""
  for v in $missing; do
    if grep -qF -- "\${$v}" <<<"$out"; then unset_in_output="$unset_in_output $v"; fi
  done
  if [ -n "$unset_in_output" ]; then
    echo "ERROR: $f still contains \${VAR} for variable(s) missing from vars.env:$unset_in_output" >&2
    echo "       add them to vars.env (names and examples in vars.env.example), or rerun with --allow-missing" >&2
    exit 1
  fi
fi
ph="$(grep -v '^[[:space:]]*#' <<<"$out" | grep -o '<[a-z-]*>' | sort -u | tr '\n' ' ' || true)"
[ -n "$ph" ] && echo "note: $f still has <placeholders> to edit: $ph" >&2
case "$mode" in
  "")       printf '%s\n' "$out" ;;
  --check)  printf '%s\n' "$out" | oc apply --dry-run=server -f - ;;
  --apply)  printf '%s\n' "$out" | oc apply -f - ;;
  *)        echo "unknown option $mode" >&2; exit 2 ;;
esac
