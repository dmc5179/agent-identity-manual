# Agent identity with an external Keycloak: deployment guide

Goal: every agent has a workload identity (SPIFFE, from ZTWIM), every person signs in with Keycloak,
and one trace shows **user → agent → agent → OGX/model** with both identities on each hop.

Assumes OpenShift 4.22 with **OpenShift AI 3.5 serving at least one model through the MaaS gateway**
(a model that answers a prompt and supports tool calling; no file here deploys a model), and these
operators installed: ZTWIM, Connectivity Link 1.5, Red Hat build of OpenTelemetry, Tempo, Cluster
Observability Operator, and (optional) Service Mesh 3. Details, doc links and known issues are in the comments of each YAML file.

## 0. Prepare (15 min)

```bash
cp vars.env.example vars.env && vi vars.env       # cluster, Keycloak, trust domain, namespaces
chmod +x render.sh verify.sh trace-query.sh
```

- **Keycloak**: fill the realm template with `./render.sh manifests/00-keycloak-realm-clients.json > realm-filled.json`,
  then import it with `./keycloak-realm-import.sh realm-filled.json <realm>` (see the script's
  header comment). Do not use a whole-file Partial import: on RHBK 26.6 it silently drops the
  `clientScopes` (partial import never imports clientScopes), so the script
  creates the two
  client scopes (and the two groups) with `kcadm` and partial-imports only the clients
  (`ifResourceExists: SKIP`; idempotent — existing clients keep their secrets). Each group
  carries an explicit `path`, so groups import fine even through a partial import (without the
  path, RHBK 26.6 throws a NullPointerException in GroupsPartialImport; fixed upstream on main,
  in no RHBK release). Log the admin in
  first with `kcadm.sh config credentials`, or set `KEYCLOAK_POD` and `KEYCLOAK_NAMESPACE` to run
  `kcadm` inside the RHBK pod, adding `--login` to read the admin user and password from the
  operator's Secret without printing them (inside the pod kcadm needs a config file under `/tmp`,
  because `HOME=/` is not writable; the script passes `--config` on every call and removes the
  file when the run ends). Console alternative: `./keycloak-realm-import.sh realm-filled.json
  <realm> --clients-only-file clients-only.json` writes a clients-only partial-import file —
  create the scopes (`groups`, `ogx-api`) by hand (partial import never imports clientScopes;
  the groups `maas-users` and `tracing-viewers` need no hand work, each carries an explicit
  `path` and imports fine), then Realm settings → Action → Partial import with that file. Then note
  the console and gateway client secrets.
- **Decide the trust domain now.** It cannot be changed later without rebuilding SPIRE.
- Every step: `./render.sh FILE --check` first, then `./render.sh FILE --apply`.

### On a FIPS cluster

Red Hat does not support ZTWIM on a FIPS cluster (KB 7144070). "Not supported" means no Red Hat
support there, not that it is blocked: our OpenShift 4.22 FIPS test cluster ran it anyway —
ZTWIM 1.1.3 installed and 01–03 applied (2026-11-29; README, "What was checked") — but it stays
unsupported (RFE-9293).
Raise it before you plan the demo around agent SPIFFE identities.

Without ZTWIM there is no SPIFFE. What still works (it authenticates people and service accounts,
never SPIFFE):

- Keycloak sign-in for the console, `oc` and the RHOAI dashboard (04, 05; RHBK in FIPS mode verified
  live: 26.6 with a custom FIPS image — see README, "What was checked"), MaaS (06) and the OGX hop
  with Keycloak tokens (10), and traces with `user.id` (07–09).
- The MCP gateway authenticating agents by their **service account token** through TokenReview, and
  the MCP server for Red Hat OpenShift applying each account's own RBAC (15): the allowed and
  refused contrast still works. This is the one check the platform itself enforces.
- Guardrails (16), dashboards (17), the playground's two-user demo (18), log forwarding (19, 20),
  and Lightspeed with RHOKP (21, 22).

What does not work:

- SPIFFE IDs and X.509/JWT SVIDs (01–03), the AuthPolicy that accepts a JWT-SVID (12), SPIRE as the
  mesh CA (14), and the CSI volume in 13 (a pod that mounts `csi.spiffe.io` without the driver does
  not start).
- `show-identity.sh`'s SPIFFE part, and `demo-trace.sh` and `demo-run.sh` as they are: every hop pod
  mounts the CSI volume and the hop script fetches an X.509 SVID, so the agent chain, the contrast
  and the OGX hop all fail.
- The "which agent" span label drops to the service account name, with no `spiffe.id` on spans.

## 1. Workload identity (no downtime, ~15 min)

```bash
./render.sh manifests/01-ztwim.yaml --apply                  # trust domain + cluster name: FIRST
oc get zerotrustworkloadidentitymanagers.operator.openshift.io cluster   # wait for it
./render.sh manifests/02-spire.yaml --apply                  # server, agents, CSI driver, OIDC discovery
oc get pods -n zero-trust-workload-identity-manager -w   # spire-server-0, one spire-agent per node
./render.sh manifests/03-agent-spiffe-ids.yaml --apply       # IDs for pods labelled agent-identity=true
```

Using SPIRE as the Service Mesh CA later? Set `CREATE_ONLY_MODE=true` on the ZTWIM Subscription
**before** `02` (see `manifests/14-service-mesh.yaml`).

## 2. Tracing (no downtime, ~20 min)

```bash
# 07: run the oc patch dsci command from the file header first, then apply it:
./render.sh manifests/07-observability.yaml --check && ./render.sh manifests/07-observability.yaml --apply
oc get tempomonolithics.tempo.grafana.com data-science-tempomonolithic -n redhat-ods-monitoring   # wait: READY True
# 08: Python auto-instrumentation for the agents (07 creates $TRACING_NAMESPACE):
./render.sh manifests/08-opentelemetry.yaml --check && ./render.sh manifests/08-opentelemetry.yaml --apply
oc get instrumentation agents -n "$TRACING_NAMESPACE"        # the Instrumentation is there
oc apply -f manifests/09-tracing-ui.yaml                     # console: Observe -> Traces
# trace readers: add them to the Keycloak group tracing-viewers (00 creates it; 07's
# ClusterRoleBinding binds that group). oc adm groups new cannot work: the cluster
# signs in against Keycloak once step 3 (04) has run.
```

Traces go to OpenShift AI's own observability stack, not a separate tracing install: the DSCInitialization
patch in 07 turns on `spec.monitoring.traces`, which deploys the collector `data-science-collector` and the
Tempo store `data-science-tempomonolithic` in `redhat-ods-monitoring`, and the agents (08) send OTLP to that
collector through the Instrumentation in `$TRACING_NAMESPACE`. Known issue RHAI-110509 (RHAI-110509): the
collector cannot write to its own Tempo until the `tempo-ods-traces-writer` ClusterRole from 07 is applied, so
apply 07 in full; without the workaround every span is dropped with `PermissionDenied`. Production storage
(s3 or gcs instead of the pv used here) and the doc links are in the 07 header.

## 3. Sign-in switch (CHANGE WINDOW, ~30 min)

This turns off OpenShift's built-in OAuth for everyone. Keep the installation program's kubeconfig (it keeps
working), and back up: `oc get authentications.config.openshift.io cluster -o yaml > auth-backup.yaml`.

```bash
oc create configmap keycloak-ca -n openshift-config --from-file=ca-bundle.crt=keycloak-ca.crt   # private CA only
oc create secret generic keycloak-console-client -n openshift-config --from-literal=clientSecret=<console-secret>
./render.sh manifests/04-openshift-external-oidc.yaml --apply
oc get co kube-apiserver -w                        # wait until Progressing=False (~20 min)
oc login https://api.<cluster>:6443 --exec-plugin=oc-oidc --issuer-url="$KEYCLOAK_ISSUER" \
  --client-id="$KEYCLOAK_CLI_CLIENT" --callback-port=8080 \
  --oidc-certificate-authority keycloak-ca.crt     # only if Keycloak uses a private CA
oc whoami                                          # your Keycloak user

oc create secret generic keycloak-gateway-client -n openshift-ingress --from-literal=clientSecret=<gateway-secret>
./render.sh manifests/05-rhoai-gateway-oidc.yaml --apply     # RHOAI dashboard via Keycloak
```

**Copy login command.** With the `cli` client set (04), the console's Copy login command shows an
`oc login ... --exec-plugin oc-oidc` command for users. It leaves out two flags users may need:
`--oidc-certificate-authority <file>` when Keycloak's certificate is from a private CA (otherwise the
plugin fails with `x509: certificate signed by unknown authority`, even if you accept the API server's
certificate as insecure), and `--callback-port <port>`, where the port must be one of the Keycloak CLI client's
redirect URIs (`http://localhost:<port>`); any other port fails at Keycloak with "invalid parameter:
redirect_url". Register a second port for users whose 8080 is already taken. A self-signed API server certificate also needs
`--certificate-authority <api-ca>`. Seen on OpenShift 4.22.18 (OCPBUGS-147680). Either share the full command with
users, or add the CAs to their system truststore.

If the dashboard login loops or uses an old secret: `oc delete secret kube-auth-proxy-creds -n
openshift-ingress`, wait for it to return, `oc rollout restart deploy/kube-auth-proxy -n openshift-ingress`.

**Groups and access.** After the switch there are no OpenShift `User` or `Group` objects: group
membership comes only from the token's `groups` claim, so `oc get groups` no longer tells you who is in
what. RoleBindings and ClusterRoleBindings whose subject is a Group keep working only when a Keycloak
group of exactly that name exists and holds the users (04 maps the claim with no prefix, and the realm's
group mapper has full path off, so `maas-users` stays `maas-users`). Before the change window, list every
binding to a Group and create those groups in Keycloak with their members:

```bash
oc get clusterrolebindings,rolebindings -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}: {.subjects[?(@.kind=="Group")].name}{"\n"}{end}' \
  | grep -v ': $' | grep -v 'system:'
```
Groups that came from an htpasswd provider or an LDAP group sync
stop applying the moment the switch completes. A user's own name keeps matching because 04 uses
`preferred_username` with no prefix.

**Other apps that sign in through OpenShift.** Anything that uses an OpenShift OAuth client or an
oauth-proxy sidecar stops at a login page after the switch, because there is no OAuth server to send it
to. List them before the window (`oc get oauthclients`, and Deployments with an `oauth-proxy`
container) and move each one to its own Keycloak client. Two common ones: Open WebUI has native OIDC
(`OPENID_PROVIDER_URL`, `OAUTH_CLIENT_ID`, a groups claim for roles), and OpenShift GitOps cannot use
Dex's OpenShift connector any more: set `spec.oidcConfig` on the ArgoCD CR against Keycloak and remove
`spec.sso` (the two together fail validation). Keep the Argo CD admin password until Keycloak sign-in is
proven. Dev Spaces follows.

The Argo CD client is a confidential client with standard flow on, direct access grants off, and no
PKCE requirement: Argo CD's server-side flow sends no `code_challenge_method`, so requiring PKCE fails
every sign-in. Argo CD requests the scope named `groups`, so the realm needs a client scope with that
name (include in token scope, one group membership mapper), assigned as a default client scope of the
client. Put the client secret in a Secret of its own in the instance namespace, labeled
`app.kubernetes.io/part-of: argocd`, and point `spec.oidcConfig.clientSecretRef` at it. Switching an
existing instance is a one-time `oc patch` that removes `spec.sso`, then a restart of the instance's
server Deployment before its sessions verify against the root CA.

**OpenShift Lightspeed** needs each user's uid to be a UUID (OCPBUGS-141930). Keycloak's `sub` claim
is one, so the default mapping works; do not map the uid to another claim.

### Dev Spaces (if installed)

Dev Spaces signs in through the OpenShift OAuth server by default, so after step 3 its login fails until
it uses Keycloak (Dev Spaces install guide, "Use an external identity provider for authentication"):
a confidential Keycloak client `devspaces` (redirect `<cheURL>/oauth/callback`, web origin `<cheURL>`),
`devspaces` added to the audiences in 04 (another ~20 min API rollout), a Secret `oauth-secret` (key
`oAuthSecret`) and, for a private CA, a `keycloak-certs` ConfigMap labeled
`app.kubernetes.io/component=ca-bundle` in `openshift-devspaces`, then on the CheCluster:
`spec.networking.auth.oAuthClientName: devspaces`, `oAuthSecret: oauth-secret`,
`identityProviderURL: <issuer>`, `gateway.oAuthProxy.cookieExpireSeconds: 300`, and the oauth-proxy
env `OAUTH2_PROXY_CODE_CHALLENGE_METHOD=S256`. Dev Spaces, the DevWorkspace Operator and Web Terminal
must be installed in one namespace. A workspace gets a kubeconfig with the user's own token, which
is not refreshed: `oc` in the workspace works for about 5 minutes after it starts (CRW-14511).

## 4. Models, OGX, agents (~30 min)

```bash
vi manifests/06-maas-access.yaml                             # set <model> and <model-ns>
./render.sh manifests/06-maas-access.yaml --apply            # Keycloak group + agent service accounts
```

OGX needs its database, its MaaS key and the ingress CA before manifests/10-ogx.yaml applies. The
pod went Ready about 1 minute after apply on the live run of 2026-11-27, once the database worked.

**Before 10: OGX's database.** OGX's default `rh` distribution keeps its metadata in PostgreSQL 15
or later, reachable from the cluster: a login role `ogx` that owns a database `ogx` (OGX runs its
own schema migrations in it on first start). Any PostgreSQL server works; the rebuild used the MaaS
RDS instance. Run this SQL once, as a PostgreSQL administrator (it is idempotent):

```sql
DO $do$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'ogx') THEN
        CREATE ROLE ogx LOGIN;
    END IF;
END $do$;
ALTER ROLE ogx LOGIN PASSWORD '<ogx-password>';
-- PostgreSQL 16 (RDS): CREATE DATABASE ... OWNER needs the creator to SET ROLE to the owner, and
-- the master user is not a true superuser. Membership gives it:
GRANT ogx TO CURRENT_USER;
SELECT 'CREATE DATABASE ogx OWNER ogx' WHERE NOT EXISTS
  (SELECT FROM pg_catalog.pg_database WHERE datname = 'ogx')\gexec
```

Choose `<ogx-password>` with no quotes or backslashes (it is inlined in single-quoted SQL). Then
create the Secret `ogx-postgres` that 10 reads (key `password`), from a prompt so the password is
never a literal on the command line:

```bash
read -rsp 'Password for the ogx role: ' OGX_DB_PW; echo
printf '%s' "$OGX_DB_PW" | oc create secret generic ogx-postgres -n "$OGX_NAMESPACE" --from-file=password=/dev/stdin
unset OGX_DB_PW
```

If your workstation cannot reach the database server (the MaaS RDS instance is private), run the
SQL from a short-lived pod in the cluster instead. The one-shot `oc run ... --rm -i` form timed out
attaching on the live cluster: the pod started, the attach failed, and `--rm` deleted it before psql
ran anything. Start a sleeping pod, wait for it to go Ready, `oc exec` the SQL in, then delete
everything: the admin password travels in a temporary Secret that psql reads as `PGPASSWORD`, the
SQL goes to the pod on stdin, and the pod, the Secret and the SQL file are removed afterwards.

```bash
SQL=$(mktemp)               # private temp file (mode 600), outside any repository
vi "$SQL"                   # the SQL above, with the ogx password on the ALTER ROLE line
read -rp 'PostgreSQL admin user: ' ADMIN_USER
read -rsp 'PostgreSQL admin password: ' ADMIN_PW; echo
printf '%s' "$ADMIN_PW" | oc create secret generic ogx-db-bootstrap -n "$OGX_NAMESPACE" --from-file=PGPASSWORD=/dev/stdin
unset ADMIN_PW
POD="ogx-db-bootstrap-$RANDOM"
oc apply -n "$OGX_NAMESPACE" -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
spec:
  restartPolicy: Never
  containers:
  - name: psql
    # Digest pin: a digest pull is what the IDMS mirror serves; a floating tag needs an ITMS entry.
    # Tag 1-1795335911, read 2026-11-30. For a newer build, read the digest on the connected mirror host:
    #   skopeo inspect docker://registry.redhat.io/rhel9/postgresql-16:1-1795335911 | jq -r .Digest
    image: registry.redhat.io/rhel9/postgresql-16@sha256:96c837685c0f33d895a20a7b5a2922092bf7c1bb2b79359687c90401f4886557
    command: ["sleep", "600"]              # 10 minutes to run the psql calls, then it exits itself
    envFrom:
    - secretRef:
        name: ogx-db-bootstrap             # PGPASSWORD for psql
    securityContext:
      runAsNonRoot: true
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]
      seccompProfile:
        type: RuntimeDefault
EOF
CONNINFO="sslmode=require host=${OGX_DB_HOST} user=${ADMIN_USER} dbname=postgres"
oc wait -n "$OGX_NAMESPACE" --for=condition=Ready "pod/${POD}" --timeout=120s
oc exec -i -n "$OGX_NAMESPACE" "$POD" -- psql "$CONNINFO" -v ON_ERROR_STOP=1 -X < "$SQL"
# verify: the role and database names only - expect "ogx" twice, and nothing if it did not apply
oc exec -n "$OGX_NAMESPACE" "$POD" -- psql "$CONNINFO" -X -tA \
  -c "SELECT rolname FROM pg_roles WHERE rolname = 'ogx'" \
  -c "SELECT datname FROM pg_database WHERE datname = 'ogx'"
oc delete pod -n "$OGX_NAMESPACE" "$POD"
oc delete secret ogx-db-bootstrap -n "$OGX_NAMESPACE"
rm -f "$SQL"
```

If the `oc wait` times out, remove the leftovers before rerunning (`oc delete pod -n
"$OGX_NAMESPACE" "$POD"; oc delete secret ogx-db-bootstrap -n "$OGX_NAMESPACE"`); the pod also
exits by itself once the 600 s sleep ends. The temp file carries the ogx password; the last line
removes it.

**Before 10: the OGX MaaS key.** Mint it as a MaaS user (a member of the `maas-users` group) and
store it straight into Secret `ogx-maas-key`, key `apikey`. `<model>` is the MaaS model OGX calls
(06's subscription). `expiresIn` 2160h = 90 days, the MaaS maximum on 3.5.2: note the renewal date
in your runbook. `jq -j` keeps the newline out of the key.

```bash
curl -sS -X POST "https://maas.$APPS_DOMAIN/maas-api/v1/api-keys" \
  -H "Authorization: Bearer $(./ogx-token.sh --for api)" -H 'Content-Type: application/json' \
  -d '{"name":"ogx","expiresIn":"2160h","subscription":"<model>-default"}' | jq -j .key \
  | oc create secret generic ogx-maas-key -n "$OGX_NAMESPACE" --from-file=apikey=/dev/stdin
```

The API server authorizes that call, and it accepts only tokens whose `aud` is one of its
configured OIDC client audiences (04: openshift-console, oc-cli, rhoai-gateway). `./ogx-token.sh
--for api` returns the ID token from the same device/refresh/password flow — its `aud` is the CLI
client (`KEYCLOAK_CLI_CLIENT`), with a `preferred_username` the API server maps to a user, so the
key is created as that user. The OGX token (plain `./ogx-token.sh`, `aud` `ogx-api`) is refused
here, and so is `oc whoami -t` when `oc` logs in through the oc-oidc exec plugin; a token from an
`oc login --token=<token>` session works too.

```bash
oc get configmap default-ingress-cert -n openshift-config-managed \
  -o jsonpath='{.data.ca-bundle\.crt}' > ingress-ca.pem   # the cluster ingress CA covers the MaaS
                                                  # and Keycloak routes (manifests/10-ogx.yaml trusts it)
oc create configmap ingress-ca -n "$OGX_NAMESPACE" --from-file=ca.crt=ingress-ca.pem
oc label configmap ingress-ca -n "$OGX_NAMESPACE" ogx.io/watch=true   # without the label the
                                                # operator never reads the ConfigMap
vi vars.env                                        # OGX_DB_HOST: the database endpoint from before
./render.sh manifests/10-ogx.yaml --check
./render.sh manifests/10-ogx.yaml --apply                    # wait for the OGXServer to go Ready (~1 min)
./render.sh manifests/13-example-agent.yaml --apply          # replace the image with your agent
```

When auth is on, OGX (manifests/10-ogx.yaml) accepts only Keycloak tokens whose `aud` claim includes the
`ogx-api` audience; how to mint one for the demo is in section 7.

Optional: `manifests/12-authpolicy-agent-or-user.yaml` (gateway accepts a Keycloak user OR a SPIRE agent: either
one is enough, so it cannot require a person and an agent on the same request; the file header says why) and
`manifests/14-service-mesh.yaml` (read it fully first: it can break OpenShift's Gateway API).

## 5. In your agent code

Each agent fetches its identity, tags its spans, and passes the user along:

```python
from opentelemetry import trace, baggage, context, propagate
from spiffe import WorkloadApiClient                     # pip install spiffe

spiffe_id = str(WorkloadApiClient().fetch_x509_svid().spiffe_id)
tracer = trace.get_tracer("agent-a")

def handle(user_id, call_next_agent):
    tok = context.attach(baggage.set_baggage("user.id", user_id))   # from the Keycloak token
    with tracer.start_as_current_span("agent-a.handle") as span:
        span.set_attribute("user.id", user_id)
        span.set_attribute("spiffe.id", spiffe_id)
        headers = {}; propagate.inject(headers)              # traceparent + baggage
        call_next_agent(headers)
    context.detach(tok)

# Receiving side: lowercase header names before extracting (urllib sends "Traceparent").
# ctx = propagate.extract({k.lower(): v for k, v in request_headers.items()})
# user = baggage.get_baggage("user.id", ctx)
```

For calls to another service, get a JWT-SVID with `fetch_jwt_svid(audience={"<audience>"})` and send it
as `Authorization: Bearer`. The receiver verifies it against `$SPIRE_JWT_ISSUER` (file 12 does this in
Connectivity Link).

**What the agent process may hold.** The agent's own short-lived identity: its X.509 or JWT-SVID from
the SPIFFE socket (X.509 1 hour, JWT 5 minutes, file 02), and its projected ServiceAccount token, which
section 8 sends to the MCP gateway. It does not hold:

- a user's password, or a user's refresh token;
- a model API key or a MaaS key;
- any Secret mounted as a file or set as an environment variable.

User identity reaches the agent as the `user.id` baggage value, not as a credential. Two exceptions in
this guide are demo-only:

- the section 7 demo passes a minted user token (`DEMO_OGX_TOKEN`) to the OGX hop;
- the section 8 playground keeps the token the person pastes and sends it to the MCP gateway, so that
  OpenShift RBAC runs as that person.

**Per-agent Keycloak clients.** Each agent can have a confidential Keycloak client that authenticates
without a stored secret. Set `AGENT_CLIENT_AUTH=kubernetes` when Keycloak runs in the cluster, or set it
to `spiffe` when Keycloak runs outside the cluster. The SPIFFE mode is Technology Preview in RHBK 26.6
and requires the `spiffe` feature, which restarts Keycloak. Copy `agents.json.example` to the ignored
`agents.json`, list each namespace and ServiceAccount, and preview the changes:

```bash
./keycloak-agent-clients.sh agents --dry-run
./keycloak-agent-clients.sh agents
```

The script changes the sign-in realm and can replace its client authentication flow. Take a Keycloak
snapshot first, and test console and dashboard sign-in afterward. The script stops before any change
when a client of the same name was made by hand, is bound to another ServiceAccount, or has role scope
mappings or default client scopes it did not set; fix those by hand. Set `AGENT_KEYCLOAK_TOKEN=true` to
mount a Keycloak-audience token in agents A and B (step 13 and `examples/agent-b-trace-test.yaml`).
Without a broker these clients establish the agent's identity only, and token exchange stays off.

To check one, send the mounted token as a client assertion from inside the agent pod. Leave out
`client_id`: Keycloak finds the client from the token's subject, and rejects a `client_id` that differs
from it.

```bash
curl -s "$KEYCLOAK_ISSUER/protocol/openid-connect/token" -d grant_type=client_credentials \
  --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
  --data-urlencode client_assertion@/var/run/secrets/keycloak/keycloak-token
```

Expected: `unauthorized_client` with `Client not enabled to retrieve service account`. The client
authenticated, and the grant is off. `invalid_client` means it did not authenticate; a token without the
`KEYCLOAK_ISSUER` audience gives `Invalid token audience`. Add `--cacert` with the router CA if the image does
not trust it.

**Acting for a person (delegation).** Add a `broker` entry to `agents.json` (see `agents.json.example`) and
rerun the script. The broker is a ServiceAccount for the service that receives the person's request; create
it first (`oc create sa agent-broker -n "$AGENT_NAMESPACE"`). The script then adds:

- a broker client, which may exchange a person's token for one addressed to a single agent;
- token exchange on each agent client, with `AGENT_EXCHANGE_AUDIENCE` (default `oc-cli`) as the only
  audience it can ask for;
- a client scope `agent-delegation`, offered as an optional scope on `DELEGATION_USER_CLIENTS`. Only a token
  requested with `scope=agent-delegation` names the broker, so ordinary sign-ins are unchanged. The
  application that signs the person in chooses this scope; Keycloak shows no consent screen for it.

The chain has two exchanges, each authenticated by a ServiceAccount token and no secret:

1. The person signs in with `scope=openid agent-delegation`. The broker exchanges that token with
   `audience=agent-<namespace>-<sa>` and gets an intermediate token that only that agent can use.
2. The agent exchanges the intermediate token with `audience=oc-cli`. The final token names the person
   (`sub`, `preferred_username`) and the agent (`azp`), and the API server and the MCP gateway accept it.
   `oc-cli` does not narrow where the token works: anything that accepts the person's own CLI token accepts
   this one. A narrower audience needs its own client in the cluster's OIDC audiences.

`./delegation-check.sh --negative` runs both exchanges, a TokenReview of the final token, and the
cases that must fail. Expected, with claims only:

```text
intermediate token: {"preferred_username":"<person>","azp":"broker-<ns>-<sa>","aud":"agent-<ns>-agent-a",...}
final token:        {"preferred_username":"<person>","azp":"agent-<ns>-agent-a","aud":"oc-cli",...}
TokenReview:        {"authenticated":true,"username":"<person>","groups":["system:authenticated"],...}
another agent exchanges the intermediate:  HTTP 403 ... Client is not within the token audience
broker exchanges a token without agent-delegation:  HTTP 403 ... Client is not within the token audience
broker asks for the final audience directly:  HTTP 400 ... Requested audience not available: oc-cli
agent exchanges the person's token itself:  HTTP 403 ... Client is not within the token audience
agent asks for another agent's audience:  HTTP 400 ... Requested audience not available: agent-...
agent asks for a refresh token:  HTTP 400 ... requested_token_type unsupported
```

Two more lines show what Keycloak allows: the broker can address one intermediate token to several agents
by repeating `audience`, and an agent can exchange its own final token again. Neither outlives the
person's token. The intermediate token is limited to one agent only because the broker asks for one.

The final token carries the person's username but no `groups` claim: RBAC bound to the person's user still
applies, and RBAC granted through a group does not. Each
token lasts no longer than the one it was exchanged from (5 minutes on a default realm). In this pattern
the agent holds the intermediate and final tokens for one request. It never holds the person's own
token, and no other client can use the intermediate token.

To turn delegation off, remove `broker` from `agents.json` and rerun the script: the agents lose token
exchange and their `aud-oc-cli` mappers. The script then warns about the broker client, which it no longer
manages; delete that client and the `agent-delegation` client scope by hand (deleting the scope also
removes it from the sign-in clients).

To check a running agent, list names only, never values:

```bash
P=$(oc get pods -n "$AGENT_NAMESPACE" -l agent-identity=true -o name | head -1)
oc get "$P" -n "$AGENT_NAMESPACE" -o json \
  | jq -r '.spec.containers[] | .name as $c | ((.env // [])[] | "\($c) env \(.name) \(if .valueFrom.secretKeyRef then "FROM-SECRET" else "" end)"), ((.envFrom // [])[] | "\($c) envFrom \(.secretRef.name // .configMapRef.name)")'
oc get "$P" -n "$AGENT_NAMESPACE" -o json | jq -r '.spec.volumes[] | "\(.name) \(keys - ["name"] | join(","))"'
```

Expected: no `FROM-SECRET` env, no `envFrom` Secret, and volumes limited to the SPIFFE CSI volume, the
projected ServiceAccount token (`kube-api-access-*`), the OpenTelemetry operator's injected
`opentelemetry-auto-instrumentation-python` emptyDir, and `keycloak-token` when `AGENT_KEYCLOAK_TOKEN` is on.

## 6. Verify

```bash
./verify.sh                                        # one line per component
./trace-query.sh <trace-id>                        # user and SPIFFE ID on every hop
```

In the console instead: **Observe → Traces**, pick the tempo `data-science-tempomonolithic`, tenant
`redhat-ods-monitoring`, and filter on `user.id` or `spiffe.id`.

## 7. Demo: a fresh trace at any time

`demo-trace.sh` makes a "user → agent → agent" trace for any agents, without touching their code. For
each agent, in order, it runs a short-lived pod **as that agent's service account**, so each step
carries the agent's real SPIFFE ID. The work is a stand-in: each agent's span shows a few steps (think,
tool lookup, call the next agent, write answer) on a staged timeline of a few seconds per agent, so the
console's timeline view reads like a real request. Those steps carry `demo.simulated=true`; set
`DEMO_PACE=2` to double the timing.

`demo-run.sh` runs the whole demo in one command, in presentation order: pre-flight (`verify.sh`,
then a `demo-trace.sh --dry-run`), the chain, the contrast run when `DEMO_MCP_CONTRAST` is set, the
OGX hop when `DEMO_OGX_URL` is set, and a summary table with every trace ID. Settings come from
`demo.env`; the summary also prints the console hint with the tempo and tenant to open, and the
TraceQL tips below. `--pause` waits for Enter between steps while presenting, `--step N` runs one
step while rehearsing one part, and `--dry-run` prints the plan of every step without creating pods.

```bash
cp demo.env.example demo.env && vi demo.env       # DEMO_USER and DEMO_AGENTS (namespace/serviceaccount=Name)
./demo-trace.sh --dry-run                          # shows the hops; checks the service accounts exist
./demo-trace.sh                                    # prints the trace ID, console link and the chain
./demo-trace.sh --user bob agents/planner=Planner agents/researcher=Researcher   # or on the command line
```

In the console, open **Observe → Traces**, choose the tempo `data-science-tempomonolithic` and tenant
`redhat-ods-monitoring`, and widen the time range if the trace is not listed: the default window can miss
a trace made a few minutes earlier, and a trace from an earlier run only shows with a range that covers
it (for example "Last 24 hours").

**Optional MCP step.** With an MCP gateway on the cluster, the last agent can make one real MCP
tool call through it, authenticated with its own service account token:

```bash
./demo-trace.sh --user alice --mcp-tool openshift_pods_list_in_namespace --mcp-args '{"namespace":"$NS"}' \
  agents/planner=Planner agents/researcher=Researcher
```

The trace then shows a `tools/call <tool>` span with the real duration and result
(`demo.simulated=false`, `mcp.tool.is_error`, `gen_ai.tool.name`). The MCP server for Red Hat
OpenShift runs the tool with the caller's token, so what the agent may see is decided by its own
RBAC: the one identity check in the demo the platform itself enforces. Leave `DEMO_MCP_TOOL` unset
and the step is skipped. `$NS` in the arguments becomes the agent's namespace.

**Contrast step.** `--mcp-contrast namespace/serviceaccount=Name` (or `DEMO_MCP_CONTRAST`) adds one
more hop after the last agent, run as that service account, which makes the same tool call with the
same arguments. The contrast account is part of the manifest: `manifests/13-example-agent.yaml`
creates ServiceAccount `demo-no-rbac` in `${AGENT_NAMESPACE}`, deliberately with no RoleBindings, so
the refusal is the point:

```bash
oc get sa demo-no-rbac -n "$AGENT_NAMESPACE"      # from manifests/13-example-agent.yaml
```

The MCP server runs each tool with the caller's own token, so the account without RBAC is refused
(`forbidden`). The trace then shows two `tools/call` spans in the same waterfall: one `ok`
(`mcp.tool.is_error=false`) from the agent with rights, and one error from the contrast account
(`mcp.tool.is_error=true`, the refusal text truncated in the span status, `demo.simulated=false`).
The script prints the refusal as an expected result and exits 0. If the contrast account is NOT
refused, the script says so: check that the account has no RoleBindings in its namespace. The flag
requires `--mcp-tool`.

For agents that are already instrumented and expose HTTP, `./demo-trace.sh --user alice --entry-url
https://<agent>` sends one request with a new trace and the user in baggage, and the real agents carry
it on.

**OGX hop.** `--ogx-url <server>` (or `DEMO_OGX_URL`) makes the last agent end its run with one real
request to OGX, `POST <url>/v1/responses` with model `DEMO_OGX_MODEL` (default
`vllm-inference/publishers/llm/models/qwen3-8b`: OGX lists a model under its provider id plus the
MaaS name, and answers 404 to the bare MaaS name). The request carries the agent's traceparent and `user.id` in
baggage, so OGX's spans continue the same trace under a `POST /v1/responses` client span recorded by
the agent (`demo.simulated=false`, the real HTTP status). In the live run of 2026-11-27 a request
without tools took about 4.7 s, and one with a single MCP tool call 15-17 s (two model rounds on
one NVIDIA L4, qwen3-8b): `DEMO_OGX_PROMPT` (or `--ogx-prompt`) sets the question OGX gets; with `--ogx-mcp`, ask something the tool can answer.

```bash
DEMO_OGX_TOKEN="$(./ogx-token.sh alice)" ./demo-trace.sh --user alice \
  --ogx-url http://ogx-service.<ns>.svc.cluster.local:8321 \
  --ogx-mcp agents/planner=Planner agents/researcher=Researcher
```

The token must be one OGX accepts: with `AUTH_ISSUER` and `AUTH_AUDIENCE` set (manifests/10-ogx.yaml), OGX
accepts only Keycloak tokens whose `aud` claim includes the `ogx-api` audience — the agent's
service account token will not work. The realm template (manifests/00-keycloak-realm-clients.json) provides
that audience through an optional client scope named `ogx-api`: the scope adds `ogx-api` to `aud`
when, and only when, the client asks for scope `openid ogx-api`, so ordinary sign-in tokens stay
unchanged. `ogx-token.sh` in this repository mints it: `export DEMO_OGX_TOKEN="$(./ogx-token.sh <keycloak-user>)"`
sends the password grant to the realm's token endpoint (discovered from `KEYCLOAK_ISSUER`, with the
client from `KEYCLOAK_CLI_CLIENT`; both come from the environment or `vars.env`, which the script
reads with sed and never sources), with scope `openid ogx-api`. It prompts for the password without
echo, or reads one line from stdin, and hands the password to curl on stdin, never as an argument.
It decodes the returned token and fails when `aud` does not include `ogx-api`, which means the
`ogx-api` optional client scope is missing from the realm or from the client. With `KEYCLOAK_CA`
set, curl verifies the Keycloak certificate against that bundle; with it unset, curl falls back to
`-k`, acceptable only against a lab. Only the token is printed, on stdout. `scripts/lib-oc-token.sh`
(cluster repository) makes the same request for a plain `openid` token, which does not carry the
audience. Pass the token through `DEMO_OGX_TOKEN`; it is never printed. Without it, an OGX with auth on refuses
the request with 401 and the span shows the refusal, which is a useful negative case. `--ogx-mcp`
(`DEMO_OGX_MCP=1`) hands OGX the MCP gateway as a tool server, so OGX produces `list_mcp_tools` and
`invoke_mcp_tool` spans in the same trace — a prompt that needs no tool produces `list_mcp_tools`
only; OGX's service account then needs the gateway RBAC the agents have (the `ogx-mcp-view`
RoleBinding in 13 grants it to `OGX_SERVICE_ACCOUNT`, the OGX operator's ServiceAccount —
`ogx-sa` on our cluster, confirmed live). The tools entry the
script builds follows what OGX accepts: the gateway credentials go in `authorization` (the bare
token), an `Authorization` key under `headers` is rejected with 400, and without credentials the
gateway answers 401 and OGX passes the refusal on. `server_url` must be the gateway's public https
route: the in-cluster service URL needs a Host header OGX does not send. `allowed_tools` limits
the tool list; leaving every tool available costs about 3900 prompt tokens. `ogx-trace-check.sh
[--ogx-mcp] <trace id>` checks the trace against every expectation in TRACE-FORMAT.md's OGX
section and prints PASS or FAIL per field.

Timing note for device mode: the one-time approval is cached as a refresh token, so the live run
refreshes silently — but Keycloak caps that token with the realm's SSO Session Idle setting (30
minutes by default; client sessions inherit it), and an idle night invalidates it: the next device
grant needs a fresh approval. Run `./demo-run.sh --dry-run` (the pre-flight approval) shortly
before presenting, not the evening before. If the run of show needs a token that survives longer,
request `offline_access` for the client, or raise the realm's SSO Session Idle / client session
settings in Keycloak (Red Hat build of Keycloak 26.6, *Server Administration Guide*, "Session and
token timeouts").

What to say in the demo: each step shows *which agent* (its SPIFFE identity) acted for *which user*.
Those two labels are written by the agents (here, by the probe) and are not yet verified by the platform.
Platform-verified identity on every step is a request to Red Hat.

The probe pods install `opentelemetry-sdk`, `opentelemetry-exporter-otlp-proto-http` and `spiffe`
with pip. On a disconnected cluster, set `IMAGE` in `demo.env` to an image that has them.

### Finding the trace in the console

On the console's **Observe → Traces** page (Cluster Observability Operator distributed tracing UI
plugin), pick the tempo instance `redhat-ods-monitoring`/`data-science-tempomonolithic` (tenant
`redhat-ods-monitoring`), then paste a TraceQL query into the search box. If the page
shows nothing, widen the time range first: the default window misses a trace made a few minutes
earlier. The list also shows only a limited number of traces, so in a busy tenant a trace can be
missing even inside the right window: raise the trace limit, or sort the list by span count, which
brings a full OGX run (agents, OGX, model and MCP spans) to the top. The attribute names are the ones TRACE-FORMAT.md documents; mind the scope, `service.name`
is a resource attribute, `user.id`, `spiffe.id`, `mcp.tool.is_error` and the `gen_ai.*` counts are
span attributes.

| Look for | TraceQL | What it shows |
|---|---|---|
| One user | `{ span.user.id = "alice" }` | Every span the agents recorded for that user. OGX adds no user identity to its own spans, so the OGX hop appears when you open one of these traces. |
| One agent | `{ span.spiffe.id = "spiffe://<trust-domain>/ns/agents/sa/researcher" }` | All spans of one agent; substitute its namespace and service account, which `demo-trace.sh` prints. |
| The OGX hop | `{ resource.service.name = "ogx" }` | Every span OGX produced in the window: the `POST /v1/responses` SERVER span, the model rounds, the MCP exchange. |
| MCP tool calls | `{ resource.service.name = "ogx" && name = "invoke_mcp_tool" }` | The tool call OGX made through the gateway, with `tool_name` and `server_label`. The agents' own calls match `{ name =~ "^tools/call" }`. |
| Model rounds | `{ name =~ "^chat" }` | One span per model round, two when the request used a tool; add `&& span.gen_ai.usage.output_tokens > 500` to find the token-heavy ones. |
| The refused call | `{ span.mcp.tool.is_error = true }` | The contrast account's tool call, refused for lack of RBAC; the one span that must show an error. |
| Slow spans | `{ duration > 5s }` | Spans longer than five seconds. Without tools an OGX request takes about 4.7 s, so with a tool call (15-17 s) its SERVER span is the match. |

### Dashboards for the demo

`manifests/17-console-dashboards.yaml` adds two dashboards for the numbers behind the traces. Run its five
commented patches (DSCInitialization, OdhDashboardConfig, Kuadrant, MaaSTenantConfig, the Perses
UIPlugin), then `./render.sh manifests/17-console-dashboards.yaml --apply`. The DSCInitialization patch adds a
Prometheus to `redhat-ods-monitoring`: check worker CPU first; `replicas: 1` halves the cost.

| Where the audience looks | What it shows |
|---|---|
| RHOAI dashboard, Observe & monitor → Dashboard → Usage | MaaS usage (Technology Preview): active users, success rate, token consumption, total and rate-limited requests per model |
| Console, Observe → Dashboards (Perses) | The `agent-gateways` dashboard: MCP gateway and MaaS requests by response code, Authorino results (OK, UNAUTHENTICATED, PERMISSION_DENIED), Kuadrant allowed and denied |

With none of it, paste the file's four queries into **Observe → Metrics**. File 16 lists them.

### Agent pod identity (console)

In the web console, go to **Workloads → Pods**, namespace `$AGENT_NAMESPACE`, and open the **agent-a**
pod. The **YAML** tab shows what its identity is built from: `serviceAccountName: agent-a`, the pod
label `agent-identity: "true"` that the ClusterSPIFFEID named `agents` selects, and the CSI volume
with driver `csi.spiffe.io` mounted read-only at `/spiffe-workload-api` (`SPIFFE_ENDPOINT_SOCKET`).
The **Terminal** tab shows the projected service account token under
`/var/run/secrets/kubernetes.io/serviceaccount`, which the kubelet replaces about hourly (its claims
show a one-year `exp`: Kubernetes extends the stated expiry for older clients, so do not present that
token as the short-lived credential). The agent's identity is a
SPIFFE ID derived from its namespace and service account,
`spiffe://<trust-domain>/ns/<agent-namespace>/sa/agent-a`; SPIRE issues it to this pod only, with a
5-minute JWT-SVID TTL, so nothing is a shared static secret. One honest limit: the platform issues
and checks these identities at the gateway and the MCP server, but the agent itself writes the
`spiffe.id` attribute onto its own trace spans. `./show-identity.sh <agent-namespace>/agent-a` prints
the same facts from a terminal: the service account, the token's claims and real replacement time,
the socket check, the SPIFFE ID fetched from SPIRE, and a JWT-SVID expiring in 5 minutes (only its
claims; no token is printed).

### Agents in sandboxes (optional, file 24)

With `manifests/24-agent-sandbox.yaml` applied (`AGENT_SANDBOX_ENABLED=true` in `vars.env`, then the
InstallPlan approval), `DEMO_SANDBOX=true` in `demo.env` (or `demo-trace.sh --sandbox`) runs each hop
of the chain as a Red Hat build of Agent Sandbox custom resource instead of a plain pod. The sandbox
uses the SAME service account, so the SPIFFE ID, the MCP call's RBAC and the spans are unchanged —
what changes is the wrapper: the controller creates and watches the pod, and every demo Sandbox
carries `spec.shutdownTime` with `spec.shutdownPolicy: Delete` (15 minutes by default,
`DEMO_SANDBOX_TTL`), so a sandbox outlives its hop at most that long even if the script dies
mid-run. Say plainly in the demo what Agent Sandbox enforces: the sandbox LIFECYCLE (create, warm,
expire, route — Technology Preview). It is not a policy engine. The fences shown around the sandbox
are ours: the `sandboxed-agent-egress` NetworkPolicy (public internet denied; only DNS, the MCP
gateway, OGX and the trace collector allowed), the service accounts' existing RBAC (13's
namespace-scoped view RoleBinding grants no Secrets), the cluster's SCC/PodSecurity, and the
shutdown deadline. `demo-run.sh` step 5 (`./sandbox-rules-test.sh`) checks all four inside a real
sandbox and records each result as a span with `sandbox.rule` and `sandbox.result` attributes —
find them with `{ span.sandbox.rule =~ "egress|secret|privileged|shutdown" }`; the checks run under
`user.id` = `sandbox-rules`, in their own trace.

Notes for the demo: the sandbox hops need an image that already has the OpenTelemetry packages
(`IMAGE` in `demo.env`) — pip cannot reach PyPI from inside the sandbox, which is the egress policy
working as designed (seen live: the hops hung, then failed with an empty error). `demo-trace.sh
--sandbox` and `demo-run.sh`'s pre-flight therefore stop while `IMAGE` is unset or the default:
build `images/demo-agent` first (its README has the podman build and the in-cluster build).
The Secret-read check shows the RBAC 403 only when `SANDBOX_API_EGRESS=true` and `SANDBOX_API_IP1..3`
are set in `vars.env` (the kubernetes Service is NATed to the control-plane nodes' own IPs, so the
egress rule needs one /32 ipBlock per node, TCP 6443 only — Red Hat solution 7137798); with the
egress off, the check reports the network block instead, which is also a correct posture. In the
rules test the privileged-pod create is DENIED by RBAC (the demo service account cannot create
pods; the restricted SCC would also deny it) — RBAC answers before any SCC check. The sandbox
router ships unauthenticated by
design (`ALLOW_UNAUTHENTICATED_ROUTER=true`, Technology Preview; authentication requested in RFE-10265); file 24 adds a NetworkPolicy that
limits it to the agent namespace — do not expose a Route to the router without narrowing that
policy first. On a FIPS cluster, the operator's CSV declares `fips-compliant: false` (read from the
v0.9.0 bundle): like ZTWIM, it runs unsupported (see "On a FIPS cluster" in section 0). runc only:
no `runtimeClassName` is set anywhere, so sandbox pods use the default container runtime; Kata or
peer pods via OpenShift sandboxed containers stay a later isolation upgrade (kata-remote is not
FIPS-tested and has no documented SPIFFE CSI path). The RHOAI dashboard can list sandboxes under AI
hub > Agents once the Developer Preview flag `agentOps` is on, but only sandboxes that OpenShell
manages; the Sandbox CRs this step creates do not appear. See the end of
`manifests/25-openshell.yaml` for the patch.

## 8. MCP tools through the MCP gateway

**Connectivity Link 1.5.** One `rhcl-operator` subscription installs everything: a cluster-scoped
KuadrantControlPlane named `default` deploys the Authorino, Limitador and DNS operators and the
MCP gateway controller, which have no Subscription or CSV of their own. Do not install Authorino,
Limitador, DNS or MCP gateway operators separately, and skip the 1.5 doc step that installs a
separate `mcp-gateway` Subscription. A Kuadrant CR is required (optional
`spec.observability.enable: true` adds metrics monitors only): `manifests/11-kuadrant.yaml` creates
the `kuadrant-system` namespace and applies it (QUICKSTART step 11).

Red Hat Connectivity Link 1.5 ships the MCP gateway: agents call MCP servers through the cluster
ingress instead of reaching each server directly, and every call is authenticated with the identity
work in this guide. `manifests/15-mcp-gateway.yaml` holds tested manifests for all of this as plain objects
(no AutoShift), taken from a working lab cluster on OpenShift 4.22, Connectivity Link 1.5 and RHOAI
3.5.2. Apply it with `./render.sh manifests/15-mcp-gateway.yaml --check`, then `./render.sh manifests/15-mcp-gateway.yaml
--apply`; the MCP server for Red Hat OpenShift installs by Helm first, with the command in that
file's header.

Register each server with an HTTPRoute plus an MCPServerRegistration, following the Connectivity
Link 1.5 guide "Register MCP servers and create policies". Two details that guide does not
underline:

- The gateway's public listener and the internal `*.mcp.local` listener that the server routes
  attach to must use the same port. The controller matches registrations to the
  MCPGatewayExtension by listener port, and a mismatch leaves every registration NotReady.
- A listener without a hostname needs `spec.publicHost` on the MCPGatewayExtension, or the
  gateway cannot advertise the server's public URL.

With OpenShift AI on the cluster, give the gateway TLS to Authorino with an EnvoyFilter like
`maas-default-gateway-authn-ssl`; without it, every authenticated request returns 500
(troubleshooting has the row). A Kuadrant AuthPolicy with `kubernetesTokenReview` on the gateway
then accepts both kinds of caller this guide creates: agent ServiceAccount tokens and Keycloak
user tokens under OpenShift direct authentication.

The MCP server for Red Hat OpenShift is a worked example (OpenShift 4.22 "AI applications";
Technology Preview, Helm chart `redhat-openshift-mcp-server`). Install it read-only, denying
Secrets, with no public Route. It runs each tool with the caller's own token, so OpenShift RBAC
decides per user and per agent: an admin listed pods, a user without rights got `forbidden`. The
demo's `--mcp-tool` option shows this in a trace (7).

The gateway lists each server's tools only to clients whose MCP protocol version that server
supports, and it reads a server's versions from its handshake. A server that answers the handshake
in only one version (for example the Red Hat Offline Knowledge Portal MCP server) disappears from the
tool list of clients on the other version. Set `spec.supportedProtocolVersions` on its
MCPServerRegistration to the versions it really serves.

### Guardrails on tool calls (NeMo)

`manifests/16-nemo-mcp-guardrails.yaml` puts NeMo Guardrails in front of this gateway: it checks every tool
call's arguments before the gateway proxies the call, and every tool result before it returns to
the client. Arguments that trip a rail come back as HTTP 403 "blocked by guardrails"; a result
that trips a rail returns as an MCP error result. The file uses the built-in rails only (email
addresses and US Social Security numbers; person names are left out because they flagged pod and
namespace names in an ordinary pod list), so no judge LLM is involved. The integration
is Technology Preview on RHOAI 3.5. Apply the file, wait for the NeMo server to run in
`mcp-gateway`, then set the annotation from the file header. The demo can show the checks in one
trace: with `demo-trace.sh --mcp-args-guarded '{"namespace":"$NS","note":"contact alice@example.com"}'`
the last agent repeats its tool call, the normal call passes, and the guarded call, whose arguments
contain an email address, is refused with 403. A tool result that contains an email address comes
back as an error result the same way. NeMo's first check after it starts takes about 10 seconds;
send one tool call before presenting (later calls add well under a second). Verified on RHOAI
3.5.2 with Connectivity Link 1.5 (2026-11-28). To remove the checks, delete the annotation on the
MCPGatewayExtension first (the file header gives the order).

When you test the SSN rail by hand, use a realistic number such as `536-22-8726`. The detector
deliberately ignores well-known sample numbers, so `078-05-1120` passes the rail (seen on RHOAI
3.5.2, 2026-12-01). An email address in the arguments is the simplest test.

The gen AI playground has its own guardrails (Technology Preview): a Guardrails tab that blocks
prompts and answers with a guardrail model you pick there. It is separate from this file. Enable it
with `oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type=merge -p
'{"spec":{"dashboardConfig":{"guardrails":true}}}'` (TrustyAI must be `Managed`). The dashboard
creates the playground's `NemoGuardrails` only when it creates a playground, so a playground
that existed before you set the flag shows "No guardrail configuration found": delete the
playground and create it again, then add the model and `mcp-gateway` to it again (GUIDE 8,
playground). Verified on RHOAI 3.5.2 (2026-12-01): with input guardrails on, a prompt with an SSN
was blocked and an ordinary prompt was answered.

### Playground: one question, two users

Apply `manifests/18-playground-mcp.yaml` and the commands in its header: the gateway as a ConfigMap key (its
in-cluster HTTP address, because the dashboard does not trust the route's ingress certificate) and
edit on the playground's project for the second user. Then, in the RHOAI dashboard, open the playground and ask one question as two users:

1. Gen AI studio, **AI asset endpoints** (the playground's project): select **Add to playground** for
   the model and for the `mcp-gateway` MCP server, and wait for "Adding to playground" to finish. Ticking
   the server in the MCP tab alone does not attach its tools to questions: the model then answers from
   memory ("run oc get pods ..."). Re-adding also repairs a playground left on an old model or key.
2. Mint one API token per user and copy it, for example `./ogx-token.sh --for api alice | xclip -selection clipboard`
   (or `wl-copy` on Wayland); the gateway accepts these tokens. Use `--for api`: the gateway authenticates callers
   with Kubernetes TokenReview, and the API server only accepts tokens whose `aud` includes one of the OIDC clients
   (04: the console client, `oc-cli`, the gateway client). The default OGX token (plain `./ogx-token.sh alice`,
   `aud` `ogx-api`) gets HTTP 401 from the gateway. Tokens last minutes, and the playground keeps one only for the
   browser session.
3. In the Configure panel's MCP tab, tick `mcp-gateway`, open the auth icon, paste alice's token,
   and select **Authorize**. The wrench icon lists the server's tools.
4. Ask: Use the openshift_pods_list_in_namespace tool to list the pods in the namespace `<ns>` (a
   namespace alice can read and bob has no role in; naming the tool helps a small model). Alice gets
   the pod list.
5. Mint bob's token the same way (`./ogx-token.sh --for api bob`), select **Authorize** again with it, and ask the
   same question: the answer reports that bob lacks permission to list pods there. The MCP server runs each tool
   with the caller's own token; OpenShift RBAC decided. In device mode, do bob's approval in a private browser
   window: Keycloak's existing session (alice's) would otherwise approve it as the first user. Verified on RHOAI
   3.5.2 (2026-11-27).

Three likely failures: HTTP 401 or "authorization failed" right after you paste a token minted without `--for api`
— that is the OGX token (`aud` `ogx-api`), which the gateway's TokenReview does not accept; mint it again with
`--for api`. "authorization failed" with a valid `--for api` token means the entry points at the public route (the
dashboard rejects its certificate; use the in-cluster address), and a server missing from the MCP tab means the
ConfigMap key is missing or the playground needs reopening.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Pod has no `/spiffe-workload-api/spire-agent.sock` | No spire-agent on that node: keep `tolerations: [{operator: Exists}]` (02) |
| ClusterSPIFFEID selects 0 pods | Missing `className: zero-trust-workload-identity-manager-spire`, or the pod lacks `agent-identity: "true"` |
| SPIRE resource rejected: "must be of type string" | `managedRoute`, `k8sPSATEnabled` etc. are strings: quote `"true"` |
| `oc` login works, console shows no Copy login command | Needs the `cli` client in 04; known issue OCPBUGS-54761 (not seen on self-managed 4.22.18) |
| Copied login command fails: `x509: certificate signed by unknown authority` from `oidc discovery` | Add `--oidc-certificate-authority <keycloak-ca>` (and `--callback-port 8080`); the console omits them (OCPBUGS-147680) |
| Keycloak says "invalid parameter: redirect_url" after `oc login` | The `--callback-port` is not a redirect URI on the CLI client: add `http://localhost:<port>` and `http://localhost:<port>/*` |
| A second DevWorkspace Operator shows Failed (`InterOperatorGroupOwnerConflict`) | Web Terminal and Dev Spaces were installed in different namespaces. Both depend on the DevWorkspace Operator, so all three must share one namespace (Dev Spaces install guide; KB 6994906). Reinstall Web Terminal in Dev Spaces' namespace (Subscription name must stay `web-terminal`) |
| Web Terminal stops working after 5 minutes | Its token is not refreshed under external OIDC; reopen it (no fix yet, WTO-660) |
| MaaS key creation returns 500 | Authorino serving cert (RHAI-135893): annotate its Service after Kuadrant reconciles, restart Authorino |
| Dashboard cannot create MaaS keys for Keycloak users | With OpenShift direct authentication (step 3), Gen AI studio → API keys works: tested on RHOAI 3.5.2, 2026-11-25. RHAIRFE-3346 reports it unsupported for external OIDC users; if you hit that, create keys with the MaaS API. An empty 503 from the MaaS gateway shows up here as "unexpected end of JSON input" (see the 503 row) |
| Every MaaS request returns an empty 503 (`wasm_fail_stream` in the gateway log) | The gateway's Envoy never loaded the Kuadrant Wasm plugin (it fails closed), seen after a restart and on a newly created gateway: `oc rollout restart deployments.apps/maas-default-gateway-openshift-default -n openshift-ingress` |
| Requests through a Gateway other than MaaS (for example an MCP gateway) with a Kuadrant AuthPolicy all return 500; the Wasm log says "gRPC status code is not OK" | RHOAI turns on TLS for Authorino's gRPC port and patches only the MaaS gateway for it. Add an EnvoyFilter for your Gateway like `maas-default-gateway-authn-ssl` in `openshift-ingress` (RHAI-135894) |
| MCP server registrations NotReady: `no matching mcpgatewayextensions for attached listener` | The public listener and the internal `*.mcp.local` listener do not share the same port; the controller matches registrations to the MCPGatewayExtension by listener port (8) |
| `tools/call` fails with: `Kagenti MCP Broker does not forward tool calls` | The extension's router EnvoyFilter is missing (the extension is not Ready) or stale after a listener port change: delete it so the controller recreates it (8) |
| A registered MCP server's tools are missing from `tools/list` for some clients | The gateway partitions tools by MCP protocol version; set `spec.supportedProtocolVersions` on the server's MCPServerRegistration (8) |
| `oc delete mcpserverregistration` never returns; the object keeps `mcp.kuadrant.io/finalizer` | The operator cannot finish while the HTTPRoute the registration targets still exists (MCP Gateway 0.7.1). Delete the HTTPRoute first; the finalizer clears in seconds. The broker is not the cause |
| An `MCPServer` stays `Ready=False`, `MCPEndpointUnavailable`, but agents can call its tools | The RHOAI MCP lifecycle operator probes `initialize` from its own pod, and a NetworkPolicy that admits only the gateway (8) blocks it. Judge health by the Deployment, the registration's `Ready` and `discoveredTools`, and a call through the gateway, not by waiting on `MCPServer` Ready |
| Every request through a gateway fails right after an AuthPolicy change; the Wasm log says `Unsupported field in OkHttpResponse` | The policy's `response.success` uses a field the Kuadrant Wasm shim does not support, and it fails closed. Use only `response.success.headers` (12) |
| Gateway or MCP server spans are not in the agent's trace | The MCP gateway broker forwards no trace context on its internal hop; only the agent's own `tools/call` span joins (TRACE-FORMAT.md) |
| Users lose access they had through a Group after the switch | Group membership now comes only from the token's `groups` claim: create the Keycloak group with the same name and add the users (3) |
| An app shows a login page that never completes after the switch | It uses an OpenShift OAuth client or oauth-proxy; give it its own Keycloak client (3) |
| Dashboard sign-in says access denied after a Keycloak realm (re)import; Keycloak logs `CODE_TO_TOKEN_ERROR invalid_client_credentials` for the gateway client | The dashboard's auth proxy Secret `kube-auth-proxy-creds` (namespace `openshift-ingress`, key `OAUTH2_PROXY_CLIENT_SECRET`) still holds the old client secret: the operator did not resync it from the Secret named in `GatewayConfig spec.oidc.clientSecretRef` (`keycloak-gateway-client`, 5). Copy the current value in without printing it, then restart the proxy: `v=$(oc get secret keycloak-gateway-client -n openshift-ingress -o jsonpath='{.data.clientSecret}'); oc patch secret kube-auth-proxy-creds -n openshift-ingress --type=merge -p "{\"data\":{\"OAUTH2_PROXY_CLIENT_SECRET\":\"$v\"}}"; unset v; oc rollout restart deploy/kube-auth-proxy -n openshift-ingress` |
| Every panel of the dashboard's Observe & monitor dashboards shows "r is not a function" | The browser cached the dashboard's plugin code from before the dashboard restarted: hard refresh (Ctrl+Shift+R) |
| OGX pod crash-loops with `storage.backends.*_postgres` errors | The default distribution needs PostgreSQL env (10) |
| OGX log shows `no pg_hba.conf entry for host ..., no encryption` | RDS sets `rds.force_ssl` and OGX connected in plain text: no env maps to its ssl_mode, so set `PGSSLMODE=require` (10) |
| `password authentication failed for user ogx` | Can mean the role does not exist (PostgreSQL sends the same message): the §4 bootstrap SQL never ran (or failed silently); run it again and re-create the ogx-postgres Secret from the prompt (4) |
| The §4 bootstrap SQL fails at `CREATE DATABASE ... OWNER ogx` | On PostgreSQL 16, RDS wants the admin user to be a member of role ogx first: keep `GRANT ogx TO CURRENT_USER` above the CREATE DATABASE line (4) |
| OGX refuses the MaaS or Keycloak TLS certificate | The ingress CA ConfigMap is missing or unlabeled: create it in the OGX namespace and label it `ogx.io/watch: "true"` (4) |
| OGX answers 404 "Model '...' not found" for a MaaS model | OGX lists the model as `vllm-inference/<MaaS model id>`: send that full id, not the bare MaaS name (7) |
| OGX answers 401 "Invalid JWT token" to a Keycloak token | The token lacks the `ogx-api` audience: request it with scope `openid ogx-api` (7) |
| OGX returns 400 for the `--ogx-mcp` tools entry | The gateway credentials were under `headers`: put the bare token in `authorization`, and set `server_url` to the gateway's public https route (7) |
| The MCP gateway answers 401 during the OGX hop | The tools entry carried no credentials: add `authorization` with a token the gateway accepts (7) |
| Agent logs "Failed to export metrics/logs ... 404" | Collector takes traces only; 08 sets `OTEL_METRICS_EXPORTER`/`OTEL_LOGS_EXPORTER=none` |
| Trace query to Tempo times out | Query through the gateway or the console; NetworkPolicies block direct access |
| Agent B's span starts a new trace | Header names not lowercased before `propagate.extract` |

## Roll back the sign-in switch

```bash
oc replace -f auth-backup.yaml                     # with the installer kubeconfig; ~20 min rollout
oc patch gatewayconfigs.services.platform.opendatahub.io default-gateway --type=json -p '[{"op":"remove","path":"/spec/oidc"}]'
```
