# Agent identity on OpenShift 4.22 with an external Keycloak: manual YAML

Bare YAML for a cluster with **OpenShift AI 3.5 serving at least one model through the MaaS gateway**
(a model that answers a prompt and supports tool calling; no file here deploys a model), and these
operators installed: ZTWIM, Connectivity Link 1.5, Red Hat build of OpenTelemetry, Tempo, the
Cluster Observability Operator and OpenShift Service Mesh 3. No AutoShift, one optional Helm step
(the MCP server for Red Hat OpenShift, in 15).

**Two teams:** the platform team starts at [PLATFORM-TEAM.md](PLATFORM-TEAM.md), the logging team at [LOGGING-TEAM.md](LOGGING-TEAM.md).

**Start with [QUICKSTART.md](QUICKSTART.md)**, a one-page path to build the environment and run the demo. [GUIDE.md](GUIDE.md) has the steps, commands, checks and troubleshooting. Helpers: `render.sh` (fills
`vars.env` into a file, then prints, dry-runs or applies it), `verify.sh` (one line per component), `trace-query.sh`
(prints one trace with the user and SPIFFE ID on each hop), `demo-trace.sh` (a fresh user → agent → agent trace
for any agents you name, optionally with a real MCP tool call), `show-identity.sh` (one agent pod's identity,
printed from inside the pod: the projected service account token's claims with the remaining lifetime, the
SPIFFE workload API socket, the SPIFFE ID, and the pod's service account), `ogx-token.sh` (the Keycloak user
token with the `ogx-api` audience OGX requires, for the demo's OGX hop), `sandbox-rules-test.sh`
(the four guardrail checks around Agent Sandbox, run inside a real sandbox and recorded as spans),
`demo-run.sh` (the
whole demo in one command: pre-flight, the agent chain, the contrast run, the OGX hop, the sandbox
rules check when `DEMO_SANDBOX=true`, and a summary
with the trace IDs), and `forwarding-check.sh` (what the platform team sends and the logging team should expect: where
traces are stored, the exporters to other teams, the collector's traces pipeline, and recent export
errors, ending with the field table from [TRACE-FIELDS.md](TRACE-FIELDS.md); see
[FORWARDING.md](FORWARDING.md)). [TRACE-FORMAT.md](TRACE-FORMAT.md) describes
the traces on the wire, for a team building alerts or dashboards on them. [TRACE-FIELDS.md](TRACE-FIELDS.md)
is the short field reference for a team receiving the traces into their own logging or observability
system. [FORWARDING.md](FORWARDING.md) tells the sending and receiving teams how to configure
each side to forward those traces, and which fields arrive. It also covers the optional log-line
forwarding (Red Hat OpenShift Logging 6.6, files 18–19): which containers each `LOG_FWD_*` flag
sends, which output each uses, and how the logging team joins a log line to its trace.

Not perfect, a starting point. Each file says what it does, links the Red Hat doc, and lists the known
issues that affect it.

## How the pieces fit

- **Keycloak** (outside the cluster) says who the *person* is. OpenShift, the RHOAI dashboard, MaaS
  and OGX all trust its tokens.
- **ZTWIM/SPIRE** says which *agent* (workload) is calling: `spiffe://<trust-domain>/ns/<ns>/sa/<sa>`,
  as short-lived X.509 and JWT SVIDs from a socket in the pod.
- The SPIFFE ID uses the same namespace and service account that MaaS authorizes
  (`system:serviceaccounts:<ns>`), so agents have one identity for both.
- **Tracing** (OpenTelemetry → Tempo → console Observe → Traces) shows the call chain, if each agent
  tags its spans with the user and its SPIFFE ID. No product dashboard does this for you.
- Linking "user X → agent A → agent B" so it can be *enforced* needs Keycloak token exchange: custom
  work, with no Red Hat pattern yet.

## Order

The numbered files are in [`manifests/`](manifests/), in apply order; the scripts and docs stay at the top level. `./render.sh manifests/NN-name.yaml` (or just `NN-name.yaml`) renders one. `yamllint manifests/` checks them with the repository's `.yamllint` (the defaults without line length).

| Step | File | Depends on | Disruptive? |
|---|---|---|---|
| 0 | `manifests/00-keycloak-realm-clients.json` (in Keycloak: clients, groups) | – | no |
| 1 | `manifests/01-ztwim.yaml` | ZTWIM operator | no |
| 2 | `manifests/02-spire.yaml` | 01 Ready (trust domain, cluster name) | no |
| 3 | `manifests/03-agent-spiffe-ids.yaml` | 02 pods Running | no |
| 4 | `manifests/04-openshift-external-oidc.yaml` | 0; CA ConfigMap and console Secret first | **YES**: OAuth server off, ~20 min API rollout |
| 5 | `manifests/05-rhoai-gateway-oidc.yaml` | 4 rolled out; gateway Secret first | dashboard sessions reset |
| 6 | `manifests/06-maas-access.yaml` | 4 | no |
| 7 | `manifests/07-observability.yaml` | Cluster Observability, Tempo, OpenTelemetry operators | no |
| 8 | `manifests/08-opentelemetry.yaml` | 7 | no |
| 9 | `manifests/09-tracing-ui.yaml` | 7, COO | no |
| 10 | `manifests/10-ogx.yaml` | 0, 8 | no |
| 11 | `manifests/11-kuadrant.yaml` | Connectivity Link 1.5 operator | no |
| 12 | `manifests/12-authpolicy-agent-or-user.yaml` (optional; a person OR an agent, not both) | 2, RHCL, an HTTPRoute | no |
| 13 | `manifests/13-example-agent.yaml` | 3, 8 | no |
| 14 | `manifests/14-service-mesh.yaml` (optional) | see the file: read before applying | can break Gateway API |
| 15 | `manifests/15-mcp-gateway.yaml` | Connectivity Link 1.5 (MCP gateway operator), a Kuadrant CR; the MCP server for Red Hat OpenShift installed by Helm; apply before 18 | no |
| 16 | `manifests/16-nemo-mcp-guardrails.yaml` (optional) | 15; the TrustyAI component Managed in the DataScienceCluster | no |
| 17 | `manifests/17-console-dashboards.yaml` (optional) | 9 (COO), RHOAI MaaS | no |
| 18 | `manifests/18-playground-mcp.yaml` (optional) | 15 (MCP gateway); a tool-calling model and a playground in one project | no |
| 19 | `manifests/19-logging-operator.yaml` (optional) | – (the step installs the Red Hat OpenShift Logging 6.6 operator; no LokiStack); InstallPlan approval (Manual, pinned to `cluster-logging.v6.6.2`) | no |
| 20 | `manifests/20-log-forwarder.yaml` (optional) | 19 Ready; the `LOG_FWD_*` flags and `LOG_RECEIVER_*` URLs in `vars.env` | no |
| 21 | `manifests/21-rhokp.yaml` (optional) | an RHOKP access key; apply **before 15** when `MCP_RHOKP=true` | no |
| 22 | `manifests/22-lightspeed.yaml` (optional) | 21 Ready (RAG client gives up otherwise); the MaaS key Secret and ingress CA ConfigMap from the header; InstallPlan approval | no |
| 23 | `manifests/23-mlflow.yaml` (optional, `MLFLOW_ENABLED`) | 7; the `mlflowoperator` DSC patch and the `genAiTracing` patch from the header (both typed by hand) | no |
| 24 | `manifests/24-agent-sandbox.yaml` (optional, `AGENT_SANDBOX_ENABLED`) | InstallPlan approval (Manual, pinned to `agent-sandbox-operator.v0.9.0`); the agents (13) for the SandboxTemplate's service account | no |
| 25 | `manifests/25-openshell.yaml` (note only, `OPENSHELL_ENABLED`; ships no objects) | – (OpenShell stays out until RHOAI 3.7 FIPS, RHAISTRAT-2717) | no |

ZTWIM first, then SPIRE, as SPIRE reads the trust domain and cluster name from the ZTWIM resource.
If you plan to use SPIRE as the Service Mesh CA (14), set `CREATE_ONLY_MODE=true` on the ZTWIM
Subscription **before step 2**, as OSSM 3.5 Installing 7.3.1 orders it (whether it can be added later is untested).
Tracing (7, 8, 9) should exist before agents and OGX start, or their first spans are lost.
Steps 1–3 and 7–9 do not depend on the sign-in switch, so they can be done before the change window
for step 4.

## Apply

```bash
cp vars.env.example vars.env && vi vars.env
set -a; . ./vars.env; set +a
VARS="$(sed -n 's/^\([A-Z_]*\)=.*/${\1}/p' vars.env | tr '\n' ' ')"
render() { envsubst "$VARS" < "$1"; }
render manifests/01-ztwim.yaml | oc apply --dry-run=server -f -   # check first
render manifests/01-ztwim.yaml | oc apply -f -
```

Files with `<placeholders>` (model names, route names) need editing by hand. Secrets are never in the
files: each file gives the `oc create secret` command.

## What was checked

| File | Checked how |
|---|---|
| FIPS retest | Verified live on our OpenShift 4.22 **FIPS** test cluster (2026-11-29; RHOAI 3.5.2, RHCL 1.5, ZTWIM 1.1.3, RHBK 26.6 with a custom FIPS image): 00 (via `keycloak-realm-import.sh`), 01–03, 04–05, 06, 07–09, 10, 11, 13, 15, 16, 19–20, 21, 22, 23, and the full `demo-run.sh` (chain, contrast refused, OGX hop HTTP 200). Not verified: 17, 18 |
| 01, 02, 03, 13 | Applied on our lab (OCP 4.22.18, ZTWIM 1.1.3), 2026-11-24. An agent pod received X.509 and a 5-minute JWT-SVID; the JWT issuer matched SPIRE's discovery endpoint. Test resources deleted afterwards |
| 04, 05 | **Applied on our lab 2026-11-24** (OCP 4.22.18, RHOAI 3.5.2) to switch it to an in-cluster Keycloak, permanently: API server rollout, `oc` and console login with Keycloak tokens, RHOAI dashboard through Keycloak (cookie refresh 4m), MaaS keys minted with Keycloak tokens. Found and fixed: the placeholder CA ConfigMap in 04. Seen: the console's Copy login command omits `--oidc-certificate-authority`/`--callback-port`; the Web Terminal token expires after 5 minutes (WTO-660) |
| Dev Spaces (GUIDE) | Applied on the lab 2026-11-25: `devspaces` client and audience, `networking.auth`; Keycloak login works. Workspaces get a kubeconfig with the user's token, not refreshed (works ~5 min) |
| 06, 10, 12 | Server-side dry-run on the lab (RHOAI 3.5.2, RHCL 1.5.0) |
| 07, 08, 09 | 07 applied on our lab 2026-11-28 (RHOAI 3.5.2): the DSCInitialization patch deployed OpenShift AI's collector and Tempo; with the RHAI-110509 workaround a span sent to data-science-collector was readable through the Tempo gateway. 08, 09 applied 2026-11-24 (OTel 0.158, COO 1.5.5): a trace showed user -> agent A -> agent B with both SPIFFE IDs and the user carried in baggage |
| 11 | Server-side dry run and the same spec Ready on our lab (RHCL 1.5.0, 2026-11-28) |
| 14 | From the Red Hat docs only; Service Mesh is not on our lab |
| 19, 20 | Verified on our lab 2026-11-28 (Logging 6.6.2): applied with all five flags on. Seen: 19's server-side dry run fails (it cannot create the `openshift-logging` objects the file itself creates), so apply it directly; the collector DaemonSet ran one pod per node (6), each requesting 500m CPU and 64Mi, which pushed an OGX pod off the existing workers and the autoscaler added a worker; in a few minutes the forwarder sent openshift-ingress gateway pods 2,915 records, `mcp-gateway` 726 (712 from `nemo-guardrails`), `kuadrant-system` 318 (Authorino), the agent namespace 10 and OGX 647, 16 of the OGX OTLP records with a structured TraceId (the demo run's trace ID among them); the router and istiod were dropped by the pod-name filter. 19's Subscription is now Manual (`startingCSV: cluster-logging.v6.6.2`): approve the InstallPlan |
| `demo-trace.sh` MCP step | Run on the lab 2026-11-25 with and without `--mcp-tool`: the last agent's `tools/call` through the Connectivity Link 1.5 MCP gateway to the MCP server for Red Hat OpenShift, authenticated as the agent's service account; the server applied the agent's own RBAC |
| `demo-run.sh` | Verified offline: `bash -n`, `shellcheck` with 0 warnings, `--help`, and the step flow (full run, `--dry-run`, `--skip-ogx`, `--step 3`, a failing step) against stub helpers. Run live end-to-end on the FIPS test cluster (2026-11-29): the chain, the contrast run refused, and the OGX hop HTTP 200 |
| `show-identity.sh` | Verified offline: `bash -n`, `shellcheck` with 0 warnings, and the inline Python against a fake JWT (claims, remaining lifetime, no token or signature printed) and a stub `oc` (default target from `demo.env`, `--help`, a failed login). The SPIFFE ID fallback path is exercised; a live py-spiffe fetch is not (needs a cluster) |
| TRACE-FORMAT.md | OTLP structure from a real trace read back from Tempo; OGX span names read from the OGX 3.5.2 server image and confirmed against live OGX traces (2026-11-27); metric names read from the image |
| 16 | Applied and tested on our lab (2026-11-28, OpenShift 4.22, RHOAI 3.5.2, RHCL 1.5): a normal tool call passes, one with an email address in its arguments is refused with 403 "blocked by guardrails". NeMo Service `nemo-guardrails` port 80, `enable-auth: false`; PERSON detection left out after it blocked an ordinary pod list. |
| 17 | Patch targets and fields from the RHOAI 3.5 docs and `oc explain` on 3.5.2; the four queries are metrics that carried data on the lab's user-workload monitoring (2026-11-27). Not applied: copy the datasource from `dashboard-3-maas-usage-admin` first (the file says how) |
| 18 | The ConfigMap entry format, the MCP tab flow, gateway acceptance of `ogx-token.sh --for api` tokens (the plain OGX token, `aud` `ogx-api`, gets HTTP 401 from the gateway), and the per-user RBAC result were checked on our lab (RHOAI 3.5.2, 2026-11-27; token audience re-checked 2026-11-30), from the RHOAI 3.5 playground docs. The OGXServer TLS patch is not verified: the dashboard creates and may rewrite that object (check: in the file) |
| 23 | Applied live on our FIPS test cluster (2026-11-29, RHOAI 3.5.2): the CRD rejected the docs' minimal body until `serveArtifacts: true` was added ("serveArtifacts must be enabled when artifactsDestination uses file-based storage (file:// prefix)"; it also wants `defaultArtifactRoot` when `serveArtifacts` is not true), contradicting the "Working with MLflow" ch. 2 note — the live CRD wins; with it the server pod ran 2/2. Playground traces re-checked 2026-11-30: they arrive in the MLflow UI (the playground's project as the workspace, its experiment, Traces tab); the per-answer View trace button did not appear on 3.5.2. Still docs-only: the supported-configs article, and the routing (agent and OGX traces stay on `data-science-collector` → Tempo; the documented agent path into MLflow is the SDK (GA), not OTLP) |
| 24 | Docs-verified against the OpenShift sandboxed containers 1.13 *Deploying Red Hat build of Agent Sandbox* guide (install §3.1, Sandbox fields §4.1–4.2, router §4.3–4.4, extensions §4.5) and against the `agent-sandbox-operator.v0.9.0` CSV/CRD read from the bundle in the local `redhat-operator-index:v4.22` catalog (package `agent-sandbox-operator`, channel `preview-0.9`, the controller and router deployments, the router pod label). **Verified live on our OpenShift 4.22 FIPS test cluster (2026-11-30)**: the operator installed as `agent-sandbox-operator.v0.9.0` (InstallPlan approved by hand) and file 24 applied. Still open: whether ZTWIM attests a controller-created sandbox pod through the CSI socket, and whether the OTel webhook injects into one |
| sandboxed demo (`DEMO_SANDBOX=true`, `demo-trace.sh --sandbox`) | **Verified live on the FIPS cluster (2026-11-30):** the agent chain ran as Sandbox CRs — the same SPIFFE IDs and the real MCP tool call as the plain pods, the contrast call refused, the OGX hop HTTP 200 — and `./sandbox-rules-test.sh` passed 4/4: external HTTPS blocked by the egress policy, Secret read 403, privileged pod create 403 (RBAC; the restricted SCC would also deny it), shutdown deadline deletion observed. Needs a pre-built `IMAGE` (the sandbox egress fence blocks pip/PyPI — on the default image the hops hung, then failed with an empty error) and, for the Secret/privileged checks, the API egress (`SANDBOX_API_EGRESS=true` with `SANDBOX_API_IP1..3`) |

## Sources

- OCP 4.22 *Security and compliance*, ch. 12 (ZTWIM)
- OCP 4.22 *Authentication and authorization*, ch. 8 (direct external OIDC)
- RHOAI 3.5 *Administer OpenShift AI*, ch. 10; *Govern LLM access with Models-as-a-Service*; *Build
  AI/Agentic Applications with OGX*
- RHOAI 3.5 *Working with MLflow*; *Experimenting with models in the gen AI playground* (tracing);
  *Configure user access, storage, and telemetry* (dashboard options; see 18, 23)
- Red Hat build of OpenTelemetry, Tempo, Cluster Observability Operator, OSSM 3 docs (see 07–09, 13, 16)
- OpenShift sandboxed containers 1.13, *Deploying Red Hat build of Agent Sandbox* (file 24, the
  demo's sandbox mode, and `sandbox-rules-test.sh`)
- Red Hat Jira, swept 2026-11-24 for known issues (cited in each file)
