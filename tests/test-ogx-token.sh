#!/usr/bin/env bash
# tests/test-ogx-token.sh - offline harness for ogx-token.sh's device mode, against a fake
# Keycloak that ENFORCES PKCE (RFC 7636, S256) on the device grant: Keycloak refuses the device
# request without a code_challenge and the token poll without the matching code_verifier when
# the client sets pkce.code.challenge.method (manifests/00-keycloak-realm-clients.json does;
# found live during the FIPS retest, 2026-11-29). The device request here must carry
# code_challenge + code_challenge_method=S256, the poll must carry code_verifier, and the
# harness checks the S256 math (sha256(verifier), base64url, no padding). If ogx-token.sh ever
# stops sending either half, this harness fails, so the live fix cannot regress.
#
#   ./tests/test-ogx-token.sh
#
# What it does:
#   1. starts the fake Keycloak on 127.0.0.1 (ephemeral port; embedded python3 - the request
#      state across endpoints and the SHA-256 verification are real logic, not a text
#      transform). It auto-approves the device code and answers the first token poll with
#      authorization_pending to exercise ogx-token.sh's poll loop;
#   2. negative controls, direct curl: the device endpoint refuses a request without
#      code_challenge, the token endpoint refuses a device-code grant without code_verifier,
#      and a wrong verifier fails the S256 check;
#   3. runs ./ogx-token.sh --mode device: expects exit 0 and a three-part JWT on stdout with
#      the ogx-api audience, then runs it again with --for api against the cached refresh
#      token (the refresh grant needs no PKCE; the ID token's aud must be the CLI client).
# No cluster, no network beyond localhost, no secrets: the tokens it mints are unsigned fakes
# that only ogx-token.sh's own validation decodes, and XDG_CACHE_HOME points at a temp
# directory so the real refresh-token cache is untouched.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d "${TMPDIR:-/tmp}/ogx-token-test.XXXXXX")"
SRV_PID=""
# Invoked indirectly by the trap below; shellcheck cannot always see that.
# shellcheck disable=SC2329
cleanup() {
    if [ -n "$SRV_PID" ]; then kill "$SRV_PID" 2>/dev/null || true; fi
    rm -rf -- "$TMP"
}
trap cleanup EXIT

FAILURES=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAILURES=$((FAILURES + 1)); }

# ---- the fake Keycloak -------------------------------------------------------
cat > "$TMP/fake-keycloak.py" <<'PY'
import base64, hashlib, json, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

PORT_FILE, CLIENT = sys.argv[1], "oc-cli"
ISSUER = ""  # filled in from the Host header per request
STATE = {"challenge": "", "method": "", "device_code": "dev-code-1",
         "polls": 0, "refresh": "refresh-1", "served": 0}

def b64url(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def mint(aud, user="alice"):
    now = int(time.time())
    head = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iss": ISSUER, "aud": aud, "sub": "fakesub",
                              "preferred_username": user,
                              "iat": now, "exp": now + 600}).encode())
    return f"{head}.{body}.not-a-signature"

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):  # keep the harness output clean (invoked by serve_forever)
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def form(self):
        n = int(self.headers.get("Content-Length", 0))
        return {k: v[0] for k, v in parse_qs(self.rfile.read(n).decode()).items()}

    def do_GET(self):
        if urlparse(self.path).path.endswith("/.well-known/openid-configuration"):
            base = f"http://{self.headers['Host']}"
            self.reply(200, {"issuer": ISSUER,
                             "device_authorization_endpoint": f"{base}/device",
                             "token_endpoint": f"{base}/token"})
        else:
            self.reply(404, {"error": "not_found"})

    def do_POST(self):
        p = urlparse(self.path).path
        f = self.form()
        if p == "/device":
            # Keycloak's behaviour with pkce.code.challenge.method set on the client
            if not f.get("code_challenge") or f.get("code_challenge_method") != "S256":
                self.reply(400, {"error": "invalid_request",
                                 "error_description": "PKCE required: code_challenge with "
                                                      "code_challenge_method=S256"})
                return
            STATE["challenge"], STATE["method"] = f["code_challenge"], "S256"
            base = f"http://{self.headers['Host']}"
            self.reply(200, {"device_code": STATE["device_code"], "user_code": "ABCD-EFGH",
                             "verification_uri": f"{base}/device-verify",
                             "expires_in": 60, "interval": 1})
        elif p == "/token":
            grant = f.get("grant_type", "")
            if grant == "urn:ietf:params:oauth:grant-type:device_code":
                if not f.get("code_verifier"):
                    self.reply(400, {"error": "invalid_request",
                                     "error_description": "PKCE required: code_verifier"})
                    return
                if f.get("device_code") != STATE["device_code"] or f.get("client_id") != CLIENT:
                    self.reply(400, {"error": "invalid_grant"})
                    return
                want = b64url(hashlib.sha256(f["code_verifier"].encode()).digest())
                if want != STATE["challenge"]:
                    self.reply(400, {"error": "invalid_grant",
                                     "error_description": "PKCE verification failed"})
                    return
                STATE["polls"] += 1
                if STATE["polls"] == 1:  # exercise the poll loop once
                    self.reply(400, {"error": "authorization_pending"})
                    return
                STATE["served"] += 1
                STATE["refresh"] = f"refresh-{STATE['served']}"
                self.reply(200, {"access_token": mint(["ogx-api", CLIENT]),
                                 "id_token": mint([CLIENT]),
                                 "refresh_token": STATE["refresh"],
                                 "token_type": "Bearer", "expires_in": 300})
            elif grant == "refresh_token":
                if f.get("refresh_token") != STATE["refresh"]:
                    self.reply(400, {"error": "invalid_grant"})
                    return
                STATE["served"] += 1
                STATE["refresh"] = f"refresh-{STATE['served']}"
                self.reply(200, {"access_token": mint(["ogx-api", CLIENT]),
                                 "id_token": mint([CLIENT]),
                                 "refresh_token": STATE["refresh"],
                                 "token_type": "Bearer", "expires_in": 300})
            else:
                self.reply(400, {"error": "unsupported_grant_type"})
        else:
            self.reply(404, {"error": "not_found"})

srv = HTTPServer(("127.0.0.1", 0), Handler)
ISSUER = f"http://127.0.0.1:{srv.server_address[1]}/realms/test"
with open(PORT_FILE, "w") as fh:
    fh.write(str(srv.server_address[1]))
srv.serve_forever()
PY

python3 "$TMP/fake-keycloak.py" "$TMP/port" >"$TMP/server.log" 2>&1 &
SRV_PID=$!
n=0
while [ ! -s "$TMP/port" ] && [ "$n" -lt 50 ]; do
    sleep 0.1; n=$((n + 1))
done
[ -s "$TMP/port" ] || { fail "the fake Keycloak did not start"; exit 1; }
PORT="$(cat "$TMP/port")"
BASE="http://127.0.0.1:${PORT}"

echo "Fake Keycloak on 127.0.0.1:$PORT (PKCE enforced on the device grant)"

# ---- negative controls: the harness must refuse what Keycloak refuses --------
code="$(curl -s -o "$TMP/n1.json" -w '%{http_code}' -X POST "$BASE/device" \
    --data-urlencode client_id=oc-cli --data-urlencode 'scope=openid ogx-api')"
if [ "$code" = "400" ] && grep -q code_challenge "$TMP/n1.json"; then
    ok "device endpoint refuses a request without code_challenge (HTTP 400)"
else
    fail "device endpoint accepted a request without code_challenge (HTTP $code)"
fi

code="$(curl -s -o "$TMP/n2.json" -w '%{http_code}' -X POST "$BASE/token" \
    --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:device_code \
    --data-urlencode device_code=dev-code-1 --data-urlencode client_id=oc-cli)"
if [ "$code" = "400" ] && grep -q code_verifier "$TMP/n2.json"; then
    ok "token endpoint refuses a device-code grant without code_verifier (HTTP 400)"
else
    fail "token endpoint accepted a grant without code_verifier (HTTP $code)"
fi

# ---- the real thing: ogx-token.sh device mode --------------------------------
run_ogx() {
    KEYCLOAK_ISSUER="$BASE/realms/test" KEYCLOAK_CLI_CLIENT=oc-cli \
    OGX_TOKEN_MODE=device XDG_CACHE_HOME="$TMP/cache" \
        ./ogx-token.sh "$@" >"$TMP/out" 2>"$TMP/err"
}
jwt_aud() { cut -d. -f2 "$1" | tr '_-' '/+' | awk '{l=length($0)%4; print $0 (l==2?"==":(l==3?"=":""))}' \
    | base64 -d 2>/dev/null | jq -r '.aud | if type=="array" then join(",") else . end'; }

if run_ogx alice; then
    if grep -qE '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' "$TMP/out" \
        && [ "$(jwt_aud "$TMP/out")" = "ogx-api,oc-cli" ]; then
        ok "ogx-token.sh device flow minted a token with aud ogx-api (PKCE accepted)"
    else
        fail "ogx-token.sh printed no usable ogx-api token"
    fi
    if grep -q "Open $BASE" "$TMP/err"; then
        ok "the verification URL went to stderr, the token alone to stdout"
    else
        fail "the verification URL is not on stderr"
    fi
else
    fail "ogx-token.sh device flow failed against the harness:"; sed 's/^/    /' "$TMP/err"
fi

# A wrong verifier must fail the S256 check even with everything else right.
code="$(curl -s -o "$TMP/n3.json" -w '%{http_code}' -X POST "$BASE/token" \
    --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:device_code \
    --data-urlencode device_code=dev-code-1 --data-urlencode client_id=oc-cli \
    --data-urlencode code_verifier=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA)"
if [ "$code" = "400" ] && grep -q "PKCE verification failed" "$TMP/n3.json"; then
    ok "a wrong code_verifier fails the S256 check (HTTP 400 invalid_grant)"
else
    fail "the S256 check did not reject a wrong verifier (HTTP $code)"
fi

# ---- again on the cached refresh token, --for api ----------------------------
if run_ogx --for api alice; then
    if grep -qE '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' "$TMP/out" \
        && [ "$(jwt_aud "$TMP/out")" = "oc-cli" ]; then
        ok "the cached refresh token minted an ID token with aud oc-cli (--for api)"
    else
        fail "--for api printed no ID token with the CLI audience"
    fi
else
    fail "the refresh path failed:"; sed 's/^/    /' "$TMP/err"
fi

# ---- verdict -----------------------------------------------------------------
if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: the device flow carries code_challenge (S256) and a matching code_verifier"
    exit 0
fi
echo "FAIL: $FAILURES check(s) failed"
exit 1
