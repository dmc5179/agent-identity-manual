#!/usr/bin/env bash
# ogx-token.sh - get a Keycloak user token that OGX accepts (aud includes ogx-api), in one of
# several modes. Prints ONLY the token on stdout; every message goes to stderr; no secret
# (token, password, refresh token) is ever printed or put on a command line.
#
#   ./ogx-token.sh                          # mode from OGX_TOKEN_MODE (default auto)
#   ./ogx-token.sh --mode device            # one-time approval: open the printed URL anywhere
#   ./ogx-token.sh alice                    # password mode: prompts for alice's password (no echo)
#   ./ogx-token.sh alice < pwfile           # password mode: one line of stdin is the password
#   ./ogx-token.sh --token-file tok.txt     # token mode: validate a token you already have
#   ./ogx-token.sh --for api                # the ID token instead (aud = the CLI client): the
#                                           # token the OpenShift API server accepts (oc login,
#                                           # the MaaS key curl). Default --for ogx: the OGX token.
#   export DEMO_OGX_TOKEN="$(./ogx-token.sh)"
#
# Modes (OGX_TOKEN_MODE from the environment, demo.env or vars.env; --mode wins):
#   token     take a token the user got any way their site allows: OGX_USER_TOKEN (env,
#             demo.env or vars.env), --token-file <path>, or --token-stdin. Nothing is
#             minted; the token is only validated.
#   device    OAuth 2.0 Device Authorization Grant (RFC 8628) with curl: prints the
#             verification URL to stderr, you approve once on any device, the script polls
#             the token endpoint. The device request carries a PKCE code_challenge (S256) and
#             the poll its code_verifier (RFC 7636): Keycloak enforces PKCE on the device grant
#             when the client sets pkce.code.challenge.method (00 does, verified live). The
#             refresh token is cached (mode 600) so later runs
#             refresh silently; --logout deletes the cache. Needs the device grant on the
#             client (manifests/00-keycloak-realm-clients.json sets it).
#   browser   oc get-token --issuer-url ... --client-id ... --extra-scopes ogx-api
#             --callback-address 127.0.0.1:<OGX_CALLBACK_PORT>: a real browser sign-in with
#             a localhost callback. oc get-token returns the ID TOKEN, so with --for api it is
#             exactly the right token; with --for ogx the realm's ogx-api audience mapper needs
#             "id.token.claim": true for this mode (00 sets it false). OCPBUGS-99757: oc's cache
#             once ignored --extra-scopes and returned a cached token without the new scope; on
#             a pre-fix oc, rm -rf ~/.kube/cache/oc.
#   password  the original behaviour: prompt (or one line of stdin) for the Keycloak password
#             and use the direct access grant. Needs direct access grants on the client.
#   auto      default: fetch discovery. device mode when it advertises
#             device_authorization_endpoint, else token mode when OGX_USER_TOKEN is set,
#             else stop and say what each mode needs.
#
# Every mode validates the token before printing it: the JWT payload is decoded (base64url
# plus jq on the workstation) and --for decides which aud must be in it: ogx (the default)
# needs ${KEYCLOAK_OGX_AUDIENCE:-ogx-api} (the audience OGX checks), api needs
# ${KEYCLOAK_CLI_CLIENT} plus a non-empty preferred_username (the claim the OpenShift API
# server maps to a username, 04); exp must be in the future either way. On failure nothing
# is printed and the exit is non-zero.
#
# The modes that mint a token (device, refresh, password) request scope "openid ogx-api" and
# carry both an access token and an ID token: --for picks which one is printed and checked.
# The refresh request repeats the same scope: a refresh can never widen the original grant's
# scopes (that is refused with invalid_scope), and openid keeps the ID token coming.
# --for api in token mode only changes which aud is checked, on the token you supply.
#
#   ./ogx-token.sh --check [args]  do everything, but print "mode=<mode> expires_min=<n>"
#                                  instead of the token (demo-run.sh's dry-run pre-flight uses
#                                  it; in device mode the one-time approval happens there, so
#                                  run --dry-run before presenting).
#   ./ogx-token.sh --logout [user] delete the cached device-mode refresh token(s), then exit.
#
# A positional <user> is only needed by password mode; device mode uses it to name the cache
# file (otherwise the token's sub claim does). The other modes ignore it.
#
# Configuration, the environment first, then vars.env, then demo.env (plain NAME=value lines,
# read with sed, never sourced, so no code in them runs):
#   KEYCLOAK_ISSUER         the realm issuer URL, equal to the token "iss" claim
#   KEYCLOAK_CLI_CLIENT     the public client the demo mints the token with
#   KEYCLOAK_OGX_AUDIENCE   the audience OGX checks (default ogx-api)
#   OGX_TOKEN_MODE          token|device|browser|password|auto (default auto)
#   OGX_TOKEN_FOR           which token --for returns when unset: ogx|api (default ogx)
#   OGX_USER_TOKEN          a token for token mode
#   OGX_CALLBACK_PORT       browser mode's localhost callback port (default 8080; the client's
#                           redirect URIs must include 127.0.0.1:<port>)
#   KEYCLOAK_CA             optional: a CA bundle. With it set, curl verifies the Keycloak
#                           certificate with --cacert "$KEYCLOAK_CA" (browser mode passes it to
#                           oc as --certificate-authority); with it unset, curl runs with -k,
#                           which is acceptable only against a lab whose certificate you would
#                           trust anyway.
# The password is never a command line argument: the prompt reads it with read -rs (no echo),
# or stdin supplies it, and curl receives it as password@- on stdin, out of the process list.
# The refresh token goes to curl the same way (refresh_token@-).
set -euo pipefail
cd "$(dirname "$0")"

usage() { sed -n '2,80p' "$0"; exit "${1:-0}"; }

MODE_FLAG=""; FOR_FLAG=""; TOKEN_FILE=""; TOKEN_STDIN=0; LOGOUT=0; CHECK=0; user=""
while [ $# -gt 0 ]; do
    case "$1" in
        --mode)         [ $# -ge 2 ] || { echo "Error: --mode needs a value (token|device|browser|password|auto)" >&2; exit 2; }
                        MODE_FLAG="$2"; shift 2 ;;
        --mode=*)       MODE_FLAG="${1#*=}"; shift ;;
        --for)          [ $# -ge 2 ] || { echo "Error: --for needs a value (ogx|api)" >&2; exit 2; }
                        FOR_FLAG="$2"; shift 2 ;;
        --for=*)        FOR_FLAG="${1#*=}"; shift ;;
        --token-file)   [ $# -ge 2 ] || { echo "Error: --token-file needs a path" >&2; exit 2; }
                        TOKEN_FILE="$2"; shift 2 ;;
        --token-file=*) TOKEN_FILE="${1#*=}"; shift ;;
        --token-stdin)  TOKEN_STDIN=1; shift ;;
        --logout)       LOGOUT=1; shift ;;
        --check)        CHECK=1; shift ;;
        -h|--help)      usage 0 ;;
        -*)             echo "Error: unknown option $1" >&2; usage 2 >&2 ;;
        *)              if [ -n "$user" ]; then
                            echo "Error: give at most one user ('$user' and '$1')" >&2
                            exit 2
                        fi
                        user="$1"; shift ;;
    esac
done

# cfg_var NAME: print the variable's value, the environment first, then vars.env, then
# demo.env (an inline comment and optional quotes stripped). sed only, never a source.
cfg_var() {
    local name="$1" f v
    v="${!name:-}"
    if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
    for f in vars.env demo.env; do
        [ -f "$f" ] || continue
        v="$(sed -n "s/^${name}=//p" "$f" | tail -1 \
            | sed -e 's/[[:space:]]*#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/")"
        if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
    done
    return 1
}

CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/agent-identity"
ID_TOKEN=""

if [ "$LOGOUT" -eq 1 ]; then
    # Device mode's cache only: delete it and exit. With a user given, that user's file;
    # without one, every ogx-refresh-* file in the directory.
    if [ -n "$user" ]; then
        if [ -f "$CACHE_DIR/ogx-refresh-$user" ]; then
            rm -f -- "$CACHE_DIR/ogx-refresh-$user"
            echo "Deleted $CACHE_DIR/ogx-refresh-$user" >&2
        else
            echo "No cached refresh token at $CACHE_DIR/ogx-refresh-$user" >&2
        fi
    else
        shopt -s nullglob
        cache_files=("$CACHE_DIR"/ogx-refresh-*)
        shopt -u nullglob
        if [ "${#cache_files[@]}" -eq 0 ]; then
            echo "No cached ogx-refresh-* files in $CACHE_DIR" >&2
        else
            rm -f -- "${cache_files[@]}"
            echo "Deleted ${#cache_files[@]} cached refresh token file(s) from $CACHE_DIR" >&2
        fi
    fi
    exit 0
fi

command -v jq >/dev/null 2>&1 || { echo "Error: jq is required on the workstation (JWT decode and JSON replies)" >&2; exit 2; }
command -v curl >/dev/null 2>&1 || { echo "Error: curl is required" >&2; exit 2; }

# curl options: verify against KEYCLOAK_CA when set, -k when it is unset (see header).
if [ -n "${KEYCLOAK_CA:-}" ]; then
    tls=(--cacert "$KEYCLOAK_CA")
else
    tls=(-k)
fi

aud_want="$(cfg_var KEYCLOAK_OGX_AUDIENCE || true)"
[ -n "$aud_want" ] || aud_want="ogx-api"

# need_issuer_client: the modes that talk to Keycloak need both settings.
need_issuer_client() {
    issuer="$(cfg_var KEYCLOAK_ISSUER)" \
        || { echo "Error: set KEYCLOAK_ISSUER in the environment or vars.env" >&2; exit 2; }
    client="$(cfg_var KEYCLOAK_CLI_CLIENT)" \
        || { echo "Error: set KEYCLOAK_CLI_CLIENT in the environment or vars.env" >&2; exit 2; }
    issuer="${issuer%/}"
}

# fetch_discovery: print the issuer's discovery document on stdout; fail with a clear
# message when it cannot be fetched or parsed.
fetch_discovery() {
    local disc
    disc="$(curl -sS "${tls[@]}" "${issuer}/.well-known/openid-configuration")" || {
        echo "Error: could not fetch ${issuer}/.well-known/openid-configuration (set KEYCLOAK_CA when the certificate is not public)" >&2
        exit 1
    }
    printf '%s' "$disc" | jq -e . >/dev/null 2>&1 || {
        echo "Error: no usable discovery document from ${issuer}" >&2
        exit 1
    }
    printf '%s' "$disc"
}

# jwt_claims TOKEN: print the decoded JWT payload (JSON) on stdout, or fail when the token
# is not a decodable JWT.
jwt_claims() {
    local payload len
    payload="$(printf '%s' "$1" | cut -d. -f2 | tr '_-' '/+')"
    len=${#payload}
    case $(( len % 4 )) in
        2) payload="${payload}==" ;;
        3) payload="${payload}=" ;;
    esac
    printf '%s' "$payload" | base64 -d 2>/dev/null | jq -ce . 2>/dev/null
}

# validate_token TOKEN MODE: decode the payload and check aud + exp before anything is
# printed. --for decides the audience: ogx wants ${KEYCLOAK_OGX_AUDIENCE:-ogx-api} (OGX's),
# api wants ${KEYCLOAK_CLI_CLIENT} (an OpenShift client audience, 04) plus a non-empty
# preferred_username. On failure, say exactly what is wrong, print no token, and exit 1. On
# success, set EXP_TS and NOW_TS (used by --check's expiry report).
validate_token() {
    local token="$1" mode="$2" want aud exp now u
    CLAIMS="$(jwt_claims "$token")" || CLAIMS=""
    if [ -z "$CLAIMS" ]; then
        echo "Error (mode $mode): the token is not a decodable JWT" >&2
        exit 1
    fi
    if [ "$FOR" = "api" ]; then
        want="${client:-}"
        [ -n "$want" ] || want="$(cfg_var KEYCLOAK_CLI_CLIENT || true)"
        if [ -z "$want" ]; then
            echo "Error (--for api): KEYCLOAK_CLI_CLIENT is not set (env, vars.env or demo.env): the OpenShift client audience to check the token against is unknown" >&2
            exit 2
        fi
    else
        want="$aud_want"
    fi
    if ! printf '%s' "$CLAIMS" | jq -e --arg a "$want" \
            'if (.aud|type)=="array" then (.aud|index($a)!=null) else .aud == $a end' >/dev/null; then
        aud="$(printf '%s' "$CLAIMS" | jq -r 'if (.aud|type)=="array" then (.aud|join(", ")) else (.aud // "") end')"
        if [ "$FOR" = "api" ]; then
            echo "Error (mode $mode): wrong audience: the token's aud does not include ${want}, so the OpenShift API server would refuse it (aud in the token: ${aud:-<none>})." >&2
            echo "       --for api needs the ID token of the ${want} client: mint it with ./ogx-token.sh --for api" >&2
            echo "       (device, refresh, password or browser mode; oc get-token already returns the ID token)." >&2
        else
            echo "Error (mode $mode): wrong audience: the token's aud does not include ${want}, so OGX would refuse it (aud in the token: ${aud:-<none>})." >&2
            if [ -n "${client:-}" ]; then
                echo "       The ${want} optional client scope must exist on the realm and be added to ${client}, and" >&2
                echo "       the token must be requested with it (manifests/00-keycloak-realm-clients.json defines it)." >&2
            fi
            if [ "$mode" = "browser" ]; then
                echo "       browser mode: oc get-token returns the ID TOKEN, so the ogx-api-audience mapper also needs" >&2
                echo "       \"id.token.claim\": true; and an oc older than the OCPBUGS-99757 fix returns cached tokens" >&2
                echo "       without --extra-scopes: rm -rf ~/.kube/cache/oc and retry." >&2
            fi
        fi
        exit 1
    fi
    if [ "$FOR" = "api" ]; then
        u="$(printf '%s' "$CLAIMS" | jq -r '.preferred_username // ""')"
        if [ -z "$u" ]; then
            echo "Error (mode $mode): the token carries no preferred_username, so the OpenShift API server would map no username from it." >&2
            echo "       --for api needs an ID token from a sign-in that got the profile scope (a realm default on" >&2
            echo "       the CLI client; manifests/00-keycloak-realm-clients.json sets defaultClientScopes for it)." >&2
            exit 1
        fi
    fi
    exp="$(printf '%s' "$CLAIMS" | jq -r '.exp // 0')"
    case "$exp" in
        ''|*[!0-9]*) echo "Error (mode $mode): the token has no usable exp claim" >&2; exit 1 ;;
    esac
    now="$(date +%s)"
    if [ "$exp" -le "$now" ]; then
        echo "Error (mode $mode): the token is expired (exp $exp, now $now); get a fresh one." >&2
        exit 1
    fi
    EXP_TS="$exp"; NOW_TS="$now"
}

# write_cache FILE REFRESH_TOKEN: store the refresh token, file mode 600, directory 700.
write_cache() {
    mkdir -p -- "$CACHE_DIR"
    chmod 700 -- "$CACHE_DIR"
    umask 077
    printf '%s\n' "$2" > "$1"
    chmod 600 -- "$1"
    echo "Cached the device refresh token in $1 (mode 600); later runs refresh silently. './ogx-token.sh --logout' deletes it." >&2
}

# cache_name_for_token: set CACHE_NAME from the token at hand (ID_TOKEN first, TOKEN second):
# preferred_username, with sub as the fallback. A positional <user> overrides both. The
# pre-W11b files were named from sub, or the literal "unknown" when even that was missing;
# persist_cache migrates those.
cache_name_for_token() {
    if [ -n "$user" ]; then
        CACHE_NAME="ogx-refresh-$user"
        return 0
    fi
    local claims u
    claims="$(jwt_claims "${ID_TOKEN:-$TOKEN}" 2>/dev/null || true)"
    u="$(printf '%s' "$claims" | jq -r '.preferred_username // .sub // ""' 2>/dev/null || true)"
    CACHE_NAME="ogx-refresh-${u:-unknown}"
}

# persist_cache REFRESH_TOKEN: name the cache file after the token (cache_name_for_token),
# migrate an old ogx-refresh-unknown file onto the new name when there is one, and store the
# rotated refresh token.
persist_cache() {
    local rt="$1" old="$CACHE_DIR/ogx-refresh-unknown"
    cache_name_for_token
    if [ "$CACHE_NAME" != "ogx-refresh-unknown" ] && [ -f "$old" ]; then
        if [ -f "$CACHE_DIR/$CACHE_NAME" ]; then
            rm -f -- "$old"
            echo "Deleted the stale ogx-refresh-unknown cache file ($CACHE_NAME exists)." >&2
        else
            mv -- "$old" "$CACHE_DIR/$CACHE_NAME"
            echo "Renamed the cached refresh token file ogx-refresh-unknown -> $CACHE_NAME." >&2
        fi
    fi
    if [ -n "$rt" ]; then
        write_cache "$CACHE_DIR/$CACHE_NAME" "$rt"
    fi
}

# token_mode: take a token the user already has. Exactly one of --token-file, --token-stdin
# or OGX_USER_TOKEN. Sets TOKEN.
token_mode() {
    local sources=0
    if [ -n "$TOKEN_FILE" ]; then sources=$(( sources + 1 )); fi
    if [ "$TOKEN_STDIN" -eq 1 ]; then sources=$(( sources + 1 )); fi
    if [ -n "$(cfg_var OGX_USER_TOKEN || true)" ]; then sources=$(( sources + 1 )); fi
    if [ "$sources" -gt 1 ]; then
        echo "Error: give only one of --token-file, --token-stdin or OGX_USER_TOKEN" >&2
        exit 2
    fi
    if [ -n "$TOKEN_FILE" ]; then
        if [ ! -r "$TOKEN_FILE" ]; then
            echo "Error: cannot read $TOKEN_FILE" >&2
            exit 2
        fi
        TOKEN="$(tr -d ' \t\r\n' < "$TOKEN_FILE")"
    elif [ "$TOKEN_STDIN" -eq 1 ]; then
        TOKEN="$(tr -d ' \t\r\n' < /dev/stdin)"
    else
        TOKEN="$(cfg_var OGX_USER_TOKEN || true)"
    fi
    if [ -z "$TOKEN" ]; then
        echo "Error: token mode needs a token: set OGX_USER_TOKEN (env, demo.env or vars.env)," >&2
        echo "       or pass --token-file <path>, or pipe one in with --token-stdin" >&2
        exit 2
    fi
    if [ -n "$user" ]; then
        echo "Note: the user argument is not used by token mode (the token itself carries the user)." >&2
    fi
}

# browser_mode: sign in through oc's exec plugin (a real browser, localhost callback). oc
# get-token prints an ExecCredential JSON on stdout and its instructions on stderr.
# NOTE: it returns the ID TOKEN, not the access token, so the realm's ogx-api audience mapper
# needs "id.token.claim": true for this mode (manifests/00 sets it false). On an oc older
# than the OCPBUGS-99757 fix the cache ignores --extra-scopes: rm -rf ~/.kube/cache/oc.
# Sets TOKEN.
browser_mode() {
    need_issuer_client
    local port
    port="$(cfg_var OGX_CALLBACK_PORT || true)"
    [ -n "$port" ] || port="8080"
    local -a cmd=(oc get-token
        --issuer-url "$issuer"
        --client-id "$client"
        --extra-scopes ogx-api
        --callback-address "127.0.0.1:${port}")
    if [ -n "${KEYCLOAK_CA:-}" ]; then
        cmd+=(--certificate-authority "$KEYCLOAK_CA")
    fi
    if ! command -v oc >/dev/null 2>&1; then
        echo "Error: browser mode needs oc on PATH (it drives the browser sign-in)" >&2
        exit 2
    fi
    echo "Browser sign-in for the demo user (oc get-token, callback 127.0.0.1:${port}): follow the URL oc prints." >&2
    local reply
    reply="$("${cmd[@]}")" || {
        echo "Error: oc get-token failed (see its output above). If oc is older than the" >&2
        echo "OCPBUGS-99757 fix, its cache may ignore --extra-scopes: rm -rf ~/.kube/cache/oc and retry." >&2
        exit 1
    }
    TOKEN="$(printf '%s' "$reply" | jq -r '.status.token // ""' 2>/dev/null || true)"
    if [ -z "$TOKEN" ]; then
        echo "Error: oc get-token returned no .status.token" >&2
        exit 1
    fi
    if [ -n "$user" ]; then
        echo "Note: the user argument is not used by browser mode (oc signs in as its own user)." >&2
    fi
}

# device_mode DISC: the OAuth 2.0 Device Authorization Grant (RFC 8628) with curl. DISC is
# the discovery document (empty: fetch it). On later runs a cached refresh token is tried
# first and only a failure falls back to a new device flow. Sets TOKEN (the access token, or
# the ID token with --for api) and ID_TOKEN; after a fresh mint, also REFRESH_TOKEN and
# CACHE_NAME (the caller persists the refresh token once the token has validated).
device_mode() {
    local disc="$1" dev_ep tok_ep reply dev_code user_code v_uri v_uri_complete
    local dev_exp interval err desc refresh f rt
    [ -n "$disc" ] || disc="$(fetch_discovery)"
    dev_ep="$(printf '%s' "$disc" | jq -r '.device_authorization_endpoint // ""')"
    tok_ep="$(printf '%s' "$disc" | jq -r '.token_endpoint // ""')"
    if [ -z "$dev_ep" ] || [ -z "$tok_ep" ]; then
        echo "Error: ${issuer} publishes no device_authorization_endpoint: enable the OAuth 2.0" >&2
        echo "       Device Authorization Grant on ${client} (manifests/00-keycloak-realm-clients.json" >&2
        echo "       sets it; it then appears in discovery)." >&2
        exit 1
    fi

    # A cached refresh token? Refresh silently; only a failure falls through to a new flow.
    local -a candidates=()
    if [ -n "$user" ]; then
        if [ -f "$CACHE_DIR/ogx-refresh-$user" ]; then
            candidates+=("$CACHE_DIR/ogx-refresh-$user")
        fi
    else
        shopt -s nullglob
        candidates=("$CACHE_DIR"/ogx-refresh-*)
        shopt -u nullglob
    fi
    for f in ${candidates[@]+"${candidates[@]}"}; do
        rt="$(head -n 1 "$f" 2>/dev/null || true)"
        [ -n "$rt" ] || continue
        # The scope repeats the original grant's "openid ogx-api": a refresh can never widen
        # the grant's scopes (Keycloak refuses that with invalid_scope), and openid keeps the
        # id_token coming for --for api.
        reply="$(printf '%s' "$rt" | curl -sS "${tls[@]}" -X POST "$tok_ep" \
            --data-urlencode grant_type=refresh_token \
            --data-urlencode client_id="$client" \
            --data-urlencode scope='openid ogx-api' \
            --data-urlencode refresh_token@-)" || reply=""
        TOKEN="$(printf '%s' "$reply" | jq -r '.access_token // ""' 2>/dev/null || true)"
        ID_TOKEN="$(printf '%s' "$reply" | jq -r '.id_token // ""' 2>/dev/null || true)"
        if [ "$FOR" = "api" ]; then
            if [ -n "$ID_TOKEN" ]; then
                TOKEN="$ID_TOKEN"
            else
                if [ -n "$TOKEN" ]; then
                    echo "The refresh reply carries no id_token (--for api needs it; the original grant must have included openid); falling back to a new device flow." >&2
                fi
                TOKEN=""
            fi
        fi
        if [ -n "$TOKEN" ]; then
            # Rotation: persist the new refresh token (the old one may already be invalid),
            # under the token's own name (preferred_username, sub as fallback). When the name
            # changed (the pre-W11b files ended in -unknown, or carried the sub), the old file
            # moves to the new name; --for ogx and --for api share one cache, since both flows
            # store the same refresh token.
            refresh="$(printf '%s' "$reply" | jq -r '.refresh_token // ""' 2>/dev/null || true)"
            cache_name_for_token
            if [ "$CACHE_NAME" != "$(basename "$f")" ]; then
                if [ -z "$refresh" ]; then
                    mv -- "$f" "$CACHE_DIR/$CACHE_NAME"
                fi
                rm -f -- "$f"
                echo "Renamed the cached refresh token file $(basename "$f") -> $CACHE_NAME." >&2
            fi
            if [ -n "$refresh" ]; then
                write_cache "$CACHE_DIR/$CACHE_NAME" "$refresh"
            fi
            echo "Refreshed the cached token ($CACHE_DIR/$CACHE_NAME)." >&2
            return 0
        fi
        err="$(printf '%s' "$reply" | jq -r '.error // ""' 2>/dev/null || true)"
        case "$err" in
            invalid_grant|expired_token|unauthorized_client|invalid_client)
                echo "The cached refresh token was refused (${err:-no reply}); deleting $f." >&2
                rm -f -- "$f" ;;
            *)
                echo "The refresh request failed (${err:-no reply}); falling back to a new device flow." >&2 ;;
        esac
    done

    # 1. ask for a device code
    # PKCE (RFC 7636, S256): Keycloak enforces it on the device grant when the client sets
    # pkce.code.challenge.method (00 does, as a public client should). The verifier never leaves
    # this process except in the token request body.
    local pkce_verifier pkce_challenge
    pkce_verifier="$(openssl rand -base64 48 | tr -d '=+/\n' | cut -c1-64)"
    pkce_challenge="$(printf '%s' "$pkce_verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
    reply="$(curl -sS "${tls[@]}" -X POST "$dev_ep" \
        --data-urlencode client_id="$client" \
        --data-urlencode scope='openid ogx-api' \
        --data-urlencode code_challenge="$pkce_challenge" \
        --data-urlencode code_challenge_method=S256)" || {
        echo "Error: the request to ${dev_ep} failed" >&2
        exit 1
    }
    err="$(printf '%s' "$reply" | jq -r '.error // ""' 2>/dev/null || true)"
    if [ -n "$err" ]; then
        desc="$(printf '%s' "$reply" | jq -r '.error_description // ""' 2>/dev/null || true)"
        echo "Error: the device authorization endpoint refused the request: ${err}${desc:+ ($desc)}" >&2
        exit 1
    fi
    dev_code="$(printf '%s' "$reply" | jq -r '.device_code // ""')"
    user_code="$(printf '%s' "$reply" | jq -r '.user_code // ""')"
    v_uri="$(printf '%s' "$reply" | jq -r '.verification_uri // ""')"
    v_uri_complete="$(printf '%s' "$reply" | jq -r '.verification_uri_complete // ""')"
    dev_exp="$(printf '%s' "$reply" | jq -r '.expires_in // 600')"
    interval="$(printf '%s' "$reply" | jq -r '.interval // 5')"
    if [ -z "$dev_code" ] || [ -z "$v_uri" ] || [ -z "$user_code" ]; then
        echo "Error: the device authorization reply carries no device_code/verification_uri/user_code" >&2
        exit 1
    fi
    case "$dev_exp" in ''|*[!0-9]*) dev_exp=600 ;; esac
    case "$interval" in ''|*[!0-9]*) interval=5 ;; esac

    # 2. the one-time approval, on any device (stderr only)
    if [ -n "$v_uri_complete" ]; then
        echo "Open ${v_uri_complete} (or ${v_uri} and enter code ${user_code}) on any device" >&2
    else
        echo "Open ${v_uri} and enter code ${user_code} on any device" >&2
    fi
    echo "Waiting for the approval (the device code expires in ${dev_exp}s) ..." >&2

    # 3. poll the token endpoint, honoring authorization_pending, slow_down and expires_in
    local deadline=$(( $(date +%s) + dev_exp ))
    while :; do
        reply="$(curl -sS "${tls[@]}" -X POST "$tok_ep" \
            --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:device_code \
            --data-urlencode device_code="$dev_code" \
            --data-urlencode client_id="$client" \
            --data-urlencode code_verifier="$pkce_verifier")" || reply=""
        TOKEN="$(printf '%s' "$reply" | jq -r '.access_token // ""' 2>/dev/null || true)"
        if [ -n "$TOKEN" ]; then
            ID_TOKEN="$(printf '%s' "$reply" | jq -r '.id_token // ""' 2>/dev/null || true)"
            if [ "$FOR" = "api" ]; then
                if [ -z "$ID_TOKEN" ]; then
                    echo "Error: the token endpoint returned no id_token (--for api needs it; the grant must include the openid scope)" >&2
                    exit 1
                fi
                TOKEN="$ID_TOKEN"
            fi
            break
        fi
        err="$(printf '%s' "$reply" | jq -r '.error // ""' 2>/dev/null || true)"
        case "$err" in
            authorization_pending) : ;;
            slow_down) interval=$(( interval + 5 )) ;;
            '')
                echo "The token endpoint gave no reply; retrying ..." >&2 ;;
            *)
                desc="$(printf '%s' "$reply" | jq -r '.error_description // ""' 2>/dev/null || true)"
                echo "Error: the device flow failed: ${err}${desc:+ ($desc)}" >&2
                exit 1 ;;
        esac
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "Error: the device code expired (expires_in ${dev_exp}s) before an approval" >&2
            exit 1
        fi
        sleep "$interval"
    done

    # 4. the caller caches the refresh token once the token has validated; the cache file is
    # named after the token (preferred_username, sub as the fallback) or the positional <user>
    REFRESH_TOKEN="$(printf '%s' "$reply" | jq -r '.refresh_token // ""')"
    cache_name_for_token
}

# password_mode: the original direct access grant, unchanged. Prompts for the password (no
# echo) or reads one line of stdin; curl receives it as password@- on stdin, out of the
# process list. Needs direct access grants on the client. Sets TOKEN.
password_mode() {
    local password reply disc endpoint
    if [ -z "$user" ]; then
        echo "Error: password mode needs the Keycloak user: ./ogx-token.sh <user>" >&2
        exit 2
    fi
    need_issuer_client
    if [ -t 0 ]; then
        printf 'Keycloak password for %s: ' "$user" >&2
        read -rs password || { printf '\n' >&2; echo "Error: no password entered" >&2; exit 2; }
        printf '\n' >&2
    else
        # read returns non-zero at end of input without a newline, even when it read the password
        read -r password || [ -n "$password" ] || { echo "Error: stdin gave no password: expected one line" >&2; exit 2; }
    fi
    if [ -z "$password" ]; then
        echo "Error: the password is empty" >&2
        exit 2
    fi

    disc="$(fetch_discovery)"
    endpoint="$(printf '%s' "$disc" | jq -r '.token_endpoint // ""')"
    if [ -z "$endpoint" ]; then
        echo "Error: ${issuer} publishes no token_endpoint" >&2
        exit 1
    fi

    # The password goes to curl on stdin (password@-), never on a command line where any
    # user on the host could read it from the process list.
    reply="$(printf '%s' "$password" | curl -sS "${tls[@]}" -X POST "$endpoint" \
        --data-urlencode grant_type=password \
        --data-urlencode client_id="$client" \
        --data-urlencode username="$user" \
        --data-urlencode password@- \
        --data-urlencode scope='openid ogx-api')" || {
        echo "Error: the request to the token endpoint failed" >&2
        exit 1
    }
    TOKEN="$(printf '%s' "$reply" | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.stderr.write("Error: the token endpoint did not answer with JSON\n")
    sys.exit(1)
if d.get("error"):
    m = "Error: the token endpoint refused the request: " + d["error"]
    if d.get("error_description"):
        m += " (" + d["error_description"] + ")"
    sys.stderr.write(m + "\n")
    sys.exit(1)
if not d.get("access_token"):
    sys.stderr.write("Error: the reply carries no access_token\n")
    sys.exit(1)
print(d["access_token"])')" || {
        echo "Error: no token for ${user} from ${endpoint}" >&2
        exit 1
    }
    ID_TOKEN="$(printf '%s' "$reply" | jq -r '.id_token // ""' 2>/dev/null || true)"
    if [ "$FOR" = "api" ]; then
        if [ -z "$ID_TOKEN" ]; then
            echo "Error: the token endpoint returned no id_token (--for api needs it; the request must carry the openid scope)" >&2
            exit 1
        fi
        TOKEN="$ID_TOKEN"
    fi
}

# ---- mode resolution --------------------------------------------------------

MODE="$MODE_FLAG"
[ -n "$MODE" ] || MODE="$(cfg_var OGX_TOKEN_MODE || true)"
[ -n "$MODE" ] || MODE="auto"
case "$MODE" in
    token|device|browser|password|auto) ;;
    *) echo "Error: OGX_TOKEN_MODE/--mode must be one of token|device|browser|password|auto (got '$MODE')" >&2; exit 2 ;;
esac

# --for ogx (default): the OGX access token. --for api: the ID token, whose aud is the CLI
# client - the token the OpenShift API server accepts (oc login, the MaaS key curl). In token
# mode nothing is minted, so --for only changes which aud is checked.
FOR="$FOR_FLAG"
[ -n "$FOR" ] || FOR="$(cfg_var OGX_TOKEN_FOR || true)"
[ -n "$FOR" ] || FOR="ogx"
case "$FOR" in
    ogx|api) ;;
    *) echo "Error: OGX_TOKEN_FOR/--for must be ogx|api (got '$FOR')" >&2; exit 2 ;;
esac

DISC=""
if [ "$MODE" = "auto" ]; then
    need_issuer_client
    DISC="$(fetch_discovery)"
    if [ -n "$(printf '%s' "$DISC" | jq -r '.device_authorization_endpoint // ""')" ]; then
        MODE="device"
    elif [ -n "$(cfg_var OGX_USER_TOKEN || true)" ]; then
        MODE="token"
    else
        echo "Error: no way to get a token automatically. Either:" >&2
        echo "  - enable the OAuth 2.0 Device Authorization Grant on client ${client} (attributes" >&2
        echo "    \"oauth2.device.authorization.grant.enabled\": \"true\" in manifests/00-keycloak-realm-clients.json)" >&2
        echo "    for device mode;" >&2
        echo "  - or set OGX_USER_TOKEN (a token your site already gave you) for token mode;" >&2
        echo "  - browser mode needs the standard flow with a 127.0.0.1:<port> redirect URI and oc;" >&2
        echo "  - password mode needs direct access grants on the client." >&2
        echo "  Pick one with OGX_TOKEN_MODE=token|device|browser|password (env, demo.env or vars.env)" >&2
        echo "  or --mode <mode>." >&2
        exit 2
    fi
    echo "Mode auto resolved to: $MODE" >&2
fi

case "$MODE" in
    token)    token_mode ;;
    browser)  browser_mode ;;
    device)   need_issuer_client; device_mode "$DISC" ;;
    password) password_mode ;;
esac

# ---- every mode: validate before printing -----------------------------------

validate_token "$TOKEN" "$MODE"

# device mode: persist the refresh token only after the token has validated
if [ -n "${REFRESH_TOKEN:-}" ]; then
    persist_cache "$REFRESH_TOKEN"
fi

# print_token: --check reports mode and expiry (no secret), otherwise only the token
if [ "$CHECK" -eq 1 ]; then
    mins=$(( (EXP_TS - NOW_TS + 59) / 60 ))
    if [ "$mins" -lt 1 ]; then mins=1; fi
    printf 'mode=%s expires_min=%s\n' "$MODE" "$mins"
else
    printf '%s\n' "$TOKEN"
fi
