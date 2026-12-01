# Quick start: build the environment and run the demo

One page for the customer team preparing the demo with this repository. Steps, commands and
troubleshooting are in [GUIDE.md](GUIDE.md); the trace field names are in
[TRACE-FIELDS.md](TRACE-FIELDS.md).

## What the demo shows

- One trace carries the full call chain: a signed-in user, two or three agents with workload
  identities (SPIFFE IDs), and the model call into OGX.
- A platform-enforced identity check: the last agent calls a real MCP tool through the MCP gateway,
  and the MCP server applies that agent's own OpenShift RBAC.
- The contrast: a service account without role bindings makes the same call and is refused, next to
  the allowed call in the same trace.

## What to have ready

Put every value in `demo.env`, a copy of `demo.env.example`.

| Value | Setting | Example | Notes |
|---|---|---|---|
| Keycloak issuer | `KEYCLOAK_ISSUER` | `https://keycloak.example.com/realms/agents` | Must equal the token `iss` claim exactly |
| Keycloak CLI client | `KEYCLOAK_CLI_CLIENT` | `oc-cli` | Public client, redirect `http://localhost:8080` |
| Demo user | `DEMO_USER` | `alice` | In the `tracing-viewers` group, so it can see traces in the console; the presenter needs this user's Keycloak password |
| Two or three agents | `DEMO_AGENTS` | `agents/planner=Planner agents/researcher=Researcher tools/mcp-client=MCP-Client` | `namespace/serviceaccount=Display name`, in call order. The service accounts exist (file `manifests/13-example-agent.yaml`); the SPIFFE ID rule selects their pods |
| One MCP tool and its arguments | `DEMO_MCP_TOOL`, `DEMO_MCP_ARGS` | `openshift_pods_list_in_namespace`, `{"namespace":"$NS"}` | Registered on the MCP gateway; the last agent's service account needs `view` in its namespace (the RoleBinding in `manifests/13-example-agent.yaml` grants it to agent-b, the example chain's last agent; add the same namespace-scoped binding for your own). `$NS` becomes the agent namespace |
| Contrast service account | `DEMO_MCP_CONTRAST` | `agents/demo-no-rbac=No-RBAC` | Created by `manifests/13-example-agent.yaml` with no role bindings, so the MCP server refuses its call |
| Guardrail test arguments | `DEMO_MCP_ARGS_GUARDED` | `{"namespace":"$NS","note":"contact alice@example.com"}` | With `manifests/16-nemo-mcp-guardrails.yaml` applied: the last agent repeats the tool call with these arguments and the gateway refuses them (403). Needs `DEMO_MCP_TOOL` |
| MaaS model | – (a baseline item) | `publishers/llm/models/qwen3-8b` | Served through the MaaS gateway before any step here: it answers a prompt and supports tool calling (vLLM needs `--enable-auto-tool-choice --tool-call-parser ...`). Needed by 10, 18 and the OGX hop. Minting its MaaS keys needs the Authorino serving-cert fix (RHAI-135893) from [GUIDE Troubleshooting](GUIDE.md#troubleshooting) first |
| OGX URL | `DEMO_OGX_URL` | `http://ogx-service.agents.svc.cluster.local:8321` | `<OGXServer>-service.<namespace>.svc.cluster.local:8321`; the operator names the Service after the OGXServer |
| OGX model id | `DEMO_OGX_MODEL` | `vllm-inference/publishers/llm/models/qwen3-8b` | OGX prefixes `vllm-inference/` to the MaaS model id |
| Question for OGX | `DEMO_OGX_PROMPT` | `How many pods are running in the namespace $NS? Use the tool.` | Ask something the MCP tool can answer, so OGX records an `invoke_mcp_tool` span |
| Agent image (disconnected clusters) | `IMAGE` | `registry.example.com/demo/otel-spiffe-python:1` | Must contain the Python OpenTelemetry and SPIFFE libraries |
| Air-gapped cluster | `IMAGE` (above) or `PIP_INDEX_URL` | `https://pypi.example.internal/simple` | An air-gapped site needs one of the two: the pre-built image mirrored (`images/demo-agent/`; the demo then skips pip), or an internal PyPI mirror for pip (`PIP_TRUSTED_HOST` adds `--trusted-host` for a mirror with an untrusted cert) |

## Build order

Work through this list top to bottom; the file numbers match the apply order (one exception: 21
goes before 15 when `MCP_RHOKP=true`). Fill `vars.env` first
(copy `vars.env.example`), because every `render.sh` command reads it.

### Before you start: install these operators

| Operator | Needed by (files) | Ready when |
|---|---|---|
| Zero Trust Workload Identity Manager | 01–03, 13 | the CSV shows Succeeded: `oc get csv -A \| grep zero-trust-workload-identity-manager` |
| Red Hat build of Keycloak, or an existing Keycloak | 00, 04, 05, 10, 18 | the CSV shows Succeeded: `oc get csv -A \| grep keycloak`; with an existing Keycloak, the issuer answers `/.well-known/openid-configuration` |
| Red Hat build of Tempo | 07–09 | the CSV shows Succeeded: `oc get csv -A \| grep tempo` |
| Red Hat build of OpenTelemetry ([install](https://docs.redhat.com/en/documentation/red_hat_build_of_opentelemetry/3.11/html-single/installing_red_hat_build_of_opentelemetry/index); configured by 08 and 10, see [FORWARDING](FORWARDING.md)) | 08, 10, 13 | the CSV shows Succeeded: `oc get csv -A \| grep opentelemetry` |
| Cluster Observability Operator | 07, 09, 17 | the CSV shows Succeeded: `oc get csv -A \| grep cluster-observability` |
| Red Hat Connectivity Link 1.5 (one rhcl-operator subscription) | 11, 12, 15, 16, 18 | `oc get csv -n openshift-operators \| grep rhcl-operator` shows Succeeded, `oc get kuadrantcontrolplanes.kuadrant.io default` shows Ready, and `oc get deploy -n openshift-operators mcp-gateway-controller authorino-operator` shows both available; then create the Kuadrant CR (GUIDE) |
| Red Hat OpenShift AI 3.5 with the TrustyAI, OGX and Models-as-a-Service components, and MaaS serving at least one model (a baseline item: no file here deploys a model) | 05, 06, 10, 13, 16, 18 | the CSV shows Succeeded: `oc get csv -A \| grep rhods`, and the DataScienceCluster lists those components as Managed |
| OpenShift Lightspeed 2.0 | 22 | the CSV shows Succeeded: `oc get csv -n openshift-lightspeed \| grep lightspeed` (the RHOKP docs server in 21 is plain images, no operator) |
| OpenShift Service Mesh 3 (only for the optional mesh step) | 14 | the CSV shows Succeeded: `oc get csv -A \| grep ossm` |

Connectivity Link 1.5 installs as one `rhcl-operator` subscription. Its cluster-scoped
KuadrantControlPlane (`default`) then deploys the Authorino, Limitador and DNS operators and the
MCP gateway controller; these have no Subscription or CSV of their own, so do not install
Authorino, Limitador, DNS or MCP gateway operators separately. A Kuadrant CR is required (step 11). The 1.5 doc step that installs a separate
`mcp-gateway` Subscription is already
done by the control plane; skip it.

### Steps 0–28: apply files 0–24 in this order (step N applies file NN; 25 is a note-only file), then 26–28 run the scripts

0. **Keycloak realm** ([GUIDE 0](GUIDE.md#0-prepare-15-min)) — creates the realm's clients, groups and token mappers that every later step trusts.
   Fill the `${...}` values: `./render.sh manifests/00-keycloak-realm-clients.json > realm-filled.json`.
   Import it with `./keycloak-realm-import.sh realm-filled.json <realm>`: a whole-file Partial import still does not work on RHBK 26.6 (clientScopes are unsupported and silently dropped — partial import never imports clientScopes), so the script creates the two client scopes (and the two groups) with `kcadm`, then partial-imports only the clients with `ifResourceExists: SKIP`. It is idempotent — existing clients keep their secrets. The groups each carry an explicit `path`, so they would also survive a partial import (without it, RHBK 26.6 throws a NullPointerException in GroupsPartialImport; fixed upstream on main, in no RHBK release). Log the admin in first (`kcadm.sh config credentials`, see the script's header), or set `KEYCLOAK_POD` and `KEYCLOAK_NAMESPACE` to run `kcadm` inside the RHBK pod — there pass `--login` to read the admin credentials from the operator's Secret without printing them (inside the pod kcadm uses a `/tmp` config file, because `HOME=/` is not writable; the script passes it on every call and removes it when the run ends). Console alternative: `./keycloak-realm-import.sh realm-filled.json <realm> --clients-only-file clients-only.json`, create the scopes (`groups`, `ogx-api`) by hand — partial import never imports clientScopes; the groups (`maas-users`, `tracing-viewers`) need no hand work, each carries an explicit `path` and imports fine — then Realm settings → Action → Partial import with `clients-only.json`.
   Check: `curl -skf "$KEYCLOAK_ISSUER/.well-known/openid-configuration"` answers for the realm, and the Clients tab lists the imported clients.
1. **Workload identity** ([GUIDE 1](GUIDE.md#1-workload-identity-no-downtime-15-min)) — sets the SPIFFE trust domain and cluster name that every later identity object reads.
   Command: `./render.sh manifests/01-ztwim.yaml --check && ./render.sh manifests/01-ztwim.yaml --apply`
   Check: `oc get zerotrustworkloadidentitymanagers.operator.openshift.io cluster` shows the singleton with your trust domain.
2. **SPIRE** ([GUIDE 1](GUIDE.md#1-workload-identity-no-downtime-15-min)) — deploys the SPIRE server, one agent per node, the CSI driver and the OIDC discovery provider.
   Command: `./render.sh manifests/02-spire.yaml --check && ./render.sh manifests/02-spire.yaml --apply`
   Check: `oc get pods -n zero-trust-workload-identity-manager` shows `spire-server-0` Running and one `spire-agent` per node.
3. **Agent SPIFFE IDs** ([GUIDE 1](GUIDE.md#1-workload-identity-no-downtime-15-min)) — gives pods labeled `agent-identity: "true"` an explicit SPIFFE ID and a 5-minute JWT TTL.
   Command: `./render.sh manifests/03-agent-spiffe-ids.yaml --check && ./render.sh manifests/03-agent-spiffe-ids.yaml --apply`
   Check: `oc get clusterspiffeids.spire.spiffe.io agents` shows the entry; its `podsSelected` count rises once agent pods run.
4. **Sign-in switch (CHANGE WINDOW)** ([GUIDE 3](GUIDE.md#3-sign-in-switch-change-window-30-min)) — moves OpenShift sign-in to Keycloak; the API server rolls out for about 20 minutes and built-in OAuth goes off for everyone.
   Command: the CA ConfigMap and console Secret from the file header first, then `./render.sh manifests/04-openshift-external-oidc.yaml --check && ./render.sh manifests/04-openshift-external-oidc.yaml --apply`
   Check: `oc get co kube-apiserver` shows Progressing=False after the rollout, and `oc whoami` shows the Keycloak user.
5. **RHOAI dashboard sign-in** ([GUIDE 3](GUIDE.md#3-sign-in-switch-change-window-30-min)) — points the RHOAI dashboard gateway at Keycloak.
   Command: the gateway client Secret from the file header first, then `./render.sh manifests/05-rhoai-gateway-oidc.yaml --check && ./render.sh manifests/05-rhoai-gateway-oidc.yaml --apply`
   Check: `oc get gatewayconfigs.services.platform.opendatahub.io default-gateway -o jsonpath='{.spec.oidc.issuerURL}'` prints the Keycloak issuer.
6. **MaaS access** ([GUIDE 4](GUIDE.md#4-models-ogx-agents-30-min)) — lets your Keycloak group and the agent service accounts use the model.
   Command: set `<model>` and `<model-ns>` in the file, then `./render.sh manifests/06-maas-access.yaml --check && ./render.sh manifests/06-maas-access.yaml --apply`
   Check: `oc get maasauthpolicies,maassubscriptions -n models-as-a-service` lists the objects for your model.
7. **OpenShift AI observability (traces)** ([GUIDE 2](GUIDE.md#2-tracing-no-downtime-20-min)) — the DSCInitialization patch turns on `spec.monitoring.traces`: OpenShift AI's collector `data-science-collector` and Tempo store `data-science-tempomonolithic` in `redhat-ods-monitoring` hold the traces.
   Command: the `oc patch dsci` command from the header of `manifests/07-observability.yaml`, then `./render.sh manifests/07-observability.yaml --check && ./render.sh manifests/07-observability.yaml --apply`
   Check: `oc get tempomonolithics.tempo.grafana.com data-science-tempomonolithic -n redhat-ods-monitoring` shows READY True.
8. **Instrumentation for the agents** ([GUIDE 2](GUIDE.md#2-tracing-no-downtime-20-min)) — Python auto-instrumentation for the agent pods; the injected SDK sends their traces to `data-science-collector`.
   Command: `./render.sh manifests/08-opentelemetry.yaml --check && ./render.sh manifests/08-opentelemetry.yaml --apply`
   Check: `oc get instrumentation agents -n $TRACING_NAMESPACE` finds the Instrumentation.
9. **Traces UI** ([GUIDE 2](GUIDE.md#2-tracing-no-downtime-20-min)) — turns on console Observe → Traces for the Tempo from 07; give readers the `tracing-viewers` group.
    Command: `./render.sh manifests/09-tracing-ui.yaml --check && ./render.sh manifests/09-tracing-ui.yaml --apply`, then add your trace readers to the Keycloak group `tracing-viewers` (step 0 creates it; 07's ClusterRoleBinding binds that group. `oc adm groups new` cannot work: the cluster signs in against Keycloak since step 4).
    Check: `oc get uiplugins.observability.openshift.io distributed-tracing -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'` prints True.
10. **OGX server** ([GUIDE 4](GUIDE.md#4-models-ogx-agents-30-min)) — the model server that accepts only Keycloak tokens and traces to OpenShift AI's collector `data-science-collector`; its database Secret, MaaS key and ingress CA come first (commands in GUIDE 4).
    Command: `./render.sh manifests/10-ogx.yaml --check && ./render.sh manifests/10-ogx.yaml --apply`
    Check: `oc get ogxservers.ogx.io ogx -n $OGX_NAMESPACE` shows the server, with an available replica about a minute later.
11. **Kuadrant CR (Connectivity Link 1.5)** ([GUIDE 8](GUIDE.md#8-mcp-tools-through-the-mcp-gateway)) — the `kuadrant-system` namespace and the Kuadrant CR that turns on Connectivity Link; AuthPolicy and the MCP gateway need it.
    Command: `./render.sh manifests/11-kuadrant.yaml --check && ./render.sh manifests/11-kuadrant.yaml --apply`
    Check: `oc get kuadrants.kuadrant.io kuadrant -n kuadrant-system` shows Ready.
12. **Gateway policy (optional)** ([GUIDE 4](GUIDE.md#4-models-ogx-agents-30-min)) — an Authorino AuthPolicy that accepts a Keycloak user or a SPIRE agent at one of your HTTPRoutes.
    Command: set `<route-to-protect>`, then `./render.sh manifests/12-authpolicy-agent-or-user.yaml --check && ./render.sh manifests/12-authpolicy-agent-or-user.yaml --apply`
    Check: `oc get authpolicies.kuadrant.io agent-or-user -n $AGENT_NAMESPACE` finds the policy.
13. **Example agents** ([GUIDE 4](GUIDE.md#4-models-ogx-agents-30-min)) — the agent namespace, service accounts and a demo agent wired for SPIFFE, tracing and MaaS.
    Command: `./render.sh manifests/13-example-agent.yaml --check && ./render.sh manifests/13-example-agent.yaml --apply`
    Check: `oc get pods -n $AGENT_NAMESPACE` shows the agent pods Running.
14. **Service Mesh (optional)** ([GUIDE 4](GUIDE.md#4-models-ogx-agents-30-min)) — OpenShift Service Mesh 3 for agent-to-agent mTLS; read the whole file first, because it can break the cluster's Gateway API.
    Command: `./render.sh manifests/14-service-mesh.yaml --check && ./render.sh manifests/14-service-mesh.yaml --apply`
    Check: `oc get istiocni default && oc get istio agents-mesh` finds both control plane objects.
15. **MCP server and gateway** ([GUIDE 8](GUIDE.md#8-mcp-tools-through-the-mcp-gateway)) — installs the MCP gateway objects and registers the MCP server for Red Hat OpenShift on it, so tool calls are authenticated and RBAC-checked.
    Command: the Helm install from the file header first, then `./render.sh manifests/15-mcp-gateway.yaml --check && ./render.sh manifests/15-mcp-gateway.yaml --apply`
    Check: `oc get mcpserverregistrations.mcp.kuadrant.io -A` shows every registration with Ready=True.
16. **Guardrails (optional)** ([GUIDE 8](GUIDE.md#guardrails-on-tool-calls-nemo)) — checks every tool call's arguments and results against NeMo built-in rails at the gateway.
    Command: `./render.sh manifests/16-nemo-mcp-guardrails.yaml --check && ./render.sh manifests/16-nemo-mcp-guardrails.yaml --apply`, then the annotation command at the end of the file header.
    Check: `oc get mcpgatewayextensions mcp-gateway -n mcp-gateway` shows Ready after the annotation.
17. **Dashboards (optional)** ([GUIDE 7](GUIDE.md#dashboards-for-the-demo)) — usage and enforcement dashboards beside the traces; the file's five commented `oc patch` commands go first.
    Command: `./render.sh manifests/17-console-dashboards.yaml --check && ./render.sh manifests/17-console-dashboards.yaml --apply`
    Check: `oc get persesdashboard dashboard-5-agent-gateways-admin -n redhat-ods-monitoring` finds the dashboard.
18. **Playground (optional)** ([GUIDE 8](GUIDE.md#playground-one-question-two-users)) — registers the MCP gateway in the gen AI playground and gives the second demo user edit on the playground's project.
    Command: the ConfigMap commands from the file header first, then `./render.sh manifests/18-playground-mcp.yaml --check && ./render.sh manifests/18-playground-mcp.yaml --apply`
    Check: `oc get rolebinding playground-second-user-edit -n <playground-namespace>` finds the `edit` binding.
19. **Logging operator (optional)** — installs Red Hat OpenShift Logging 6.6 in `openshift-logging` (forward only; no
    LokiStack); nothing is sent until step 20.
    Command: `./render.sh manifests/19-logging-operator.yaml --apply` (apply directly: `--check` fails here, because
    the server-side dry run cannot create objects in the `openshift-logging` namespace that this same file creates;
    step 20's `--check` works), then approve the InstallPlan (Manual approval holds the version at the tested CSV):
    `oc get installplan -n openshift-logging` to note the plan name, `oc patch installplan <name> -n openshift-logging --type merge -p '{"spec":{"approved":true}}'`.
    Check: `oc get csv -n openshift-logging` shows the `cluster-logging` CSV Succeeded.
20. **Log forwarding (optional)** ([FORWARDING](FORWARDING.md#log-lines-optional)) — sends the selected containers' log
    lines to the logging team; set the `LOG_FWD_*` flags and the `LOG_RECEIVER_OTLP_URL` and `LOG_RECEIVER_HTTP_URL` URLs in
    `vars.env` first.
    Command: `./render.sh manifests/20-log-forwarder.yaml --check && ./render.sh manifests/20-log-forwarder.yaml --apply`
    Check: `oc get clusterlogforwarders.observability.openshift.io agent-logs -n openshift-logging` shows Ready, and the
    collector pods run in `openshift-logging`.
21. **RHOKP docs server (optional)** — the Red Hat Offline Knowledge Portal search index and its MCP
    server (tool names `rhokp_search_portal` and `rhokp_get_document` through the gateway). Needs an
    RHOKP access key (the Secret command is in the file header) and, in `vars.env`, `MCP_RHOKP=true`.
    Apply **before step 15** when `MCP_RHOKP=true`: 15's route and registration point at the Service
    this file creates. The first start indexes for minutes.
    Command: `./render.sh manifests/21-rhokp.yaml --check && ./render.sh manifests/21-rhokp.yaml --apply`, then the Secret command from the header.
    Check: `oc get pods -n rhokp` shows `rhokp-server` Running and Ready (its readiness probe passes only when the portal core has documents), and `rhokp-mcp` pods Running.
22. **Lightspeed (optional)** — the console AI assistant, answered by your MaaS model and, through the MCP gateway, by the RHOKP documentation. Apply after 21 (its RAG client gives up if RHOKP was not up at startup; the header says how to recover).
    Command: the MaaS-key curl and the ingress CA ConfigMap from the file header first, then `./render.sh manifests/22-lightspeed.yaml --check && ./render.sh manifests/22-lightspeed.yaml --apply`, then approve the InstallPlan (Manual approval).
    Check: the Lightspeed panel in the console answers. In Lightspeed 2.0.x the RHOKP docs are a tool,
    `search_openshift_documentation`, that the model must choose to call; with a small model (qwen3-8b) a plain
    question was answered from memory with no citation. Name the tool in the test question: "Use the
    `search_openshift_documentation` tool: how do I add a worker node to an OpenShift 4.22 cluster on AWS?" — the
    answer then cites docs.redhat.com. The app-server log line "Proceeding without RAG content" refers to the BYOK
    vector index and is expected with RHOKP; it does not mean RHOKP is broken.
23. **MLflow (optional)** — the gen AI playground's tracing (Technology Preview) stores the
    playground's spans in MLflow, next to this demo's Tempo traces. Read them in the MLflow UI (below):
    the per-answer View trace button is Developer Preview and did not appear on RHOAI 3.5.2.
    The agents' and OGX's own traces stay in Tempo
    only: the RHOAI 3.5 docs document no path from `data-science-collector` into MLflow for them
    (the supported agent path into MLflow is the MLflow SDK, described in 23's header).
    Command: the `oc patch datasciencecluster` (mlflowoperator) and `oc patch odhdashboardconfig`
    (genAiTracing) commands from the file header first, then set `MLFLOW_ENABLED=true` in
    `vars.env` and `./render.sh manifests/23-mlflow.yaml --check && ./render.sh manifests/23-mlflow.yaml --apply`
    Check: `oc get mlflows.mlflow.opendatahub.io mlflow` finds the CR and `oc get pods -n redhat-ods-applications | grep mlflow`
    shows the server pod Ready; in the playground's Configure dialog, the Enable tracing toggle appears. To see the
    traces, open the MLflow UI (the dashboard host's /mlflow path, or the MLflow entry in the dashboard menu), pick
    the playground's project as the workspace, open its experiment, Traces tab. The chat question traces carry the
    model and MCP tool spans; some traces (for example the tool listing when you select Authorize)
    have an empty Request column.
24. **Agent Sandbox (optional)** — the demo's stub agents can run as Red Hat build of Agent Sandbox
    custom resources instead of plain pods: same service accounts, so the SPIFFE IDs, the MCP calls
    and the spans are unchanged, and every sandbox expires at its `spec.shutdownTime`. Technology
    Preview, runc only (Kata/peer pods stay a later isolation upgrade). The file also adds the
    guardrails the demo's "sandbox rules" step checks — an egress NetworkPolicy for sandboxed pods
    and one for the sandbox router (the router ships unauthenticated). Agent Sandbox enforces the
    sandbox lifecycle only; the rules are these two policies plus the service accounts' RBAC.
    Command: set `AGENT_SANDBOX_ENABLED=true` in `vars.env`, then
    `./render.sh manifests/24-agent-sandbox.yaml --check && ./render.sh manifests/24-agent-sandbox.yaml --apply`,
    then approve the InstallPlan (Manual approval holds the version at the tested CSV):
    `oc get installplan -n agent-sandbox-system` to note the plan name,
    `oc patch installplan <name> -n agent-sandbox-system --type merge -p '{"spec":{"approved":true}}'`.
    Before any sandbox run, also build the agent image (`images/demo-agent`; its README has the
    podman build and the in-cluster build) and set `IMAGE` in `demo.env`: the sandbox egress fence
    blocks pip/PyPI, so the packages must already be in the image. The rules test's Secret and
    privileged-pod checks need the API egress on: set `SANDBOX_API_EGRESS=true` and
    `SANDBOX_API_IP1..3` (the control-plane node IPs, one /32 each — the file's comment prints the
    `oc` command) in `vars.env` before rendering file 24.
    Check: `oc get csv -n agent-sandbox-system` shows the `agent-sandbox-operator` CSV Succeeded and
    `./verify.sh` prints the Agent Sandbox section; `./sandbox-rules-test.sh` runs the four
    guardrail checks inside a real sandbox.
25. **OpenShell (note only)** — `manifests/25-openshell.yaml` ships no objects and nothing to run: OpenShell, the RHOAI agent runtime built on Agent Sandbox, stays out of this manual until RHOAI 3.7 brings FIPS-qualified images (RHAISTRAT-2717) and an SPIFFE/ServiceAccount answer for the demo's identity story; the file records what an install would need and what to re-check.
26. **Verify** ([GUIDE 6](GUIDE.md#6-verify)) — one line per component; fix every failure before the demo.
    Command: `./verify.sh`
27. **Rehearse** ([GUIDE 7](GUIDE.md#7-demo-a-fresh-trace-at-any-time)) — pre-flight and the plan of every step, with no pods created.
    Command: `./demo-run.sh --dry-run`
28. **Present** ([GUIDE 7](GUIDE.md#7-demo-a-fresh-trace-at-any-time)) — the live run; it waits for Enter between steps (see Run the demo).
    Command: `./demo-run.sh --pause`

## Run the demo

```bash
cp demo.env.example demo.env && vi demo.env
./demo-run.sh --dry-run       # pre-flight and the plan of every step, no pods
./demo-run.sh --pause         # the live run: waits for Enter between steps
```

- Log in fresh from a terminal or the console just before the run: a Keycloak-issued login lasts
  minutes, and an expired token stops the OGX token step. In password mode that step prompts once
  for the demo user's Keycloak password; the script never prints the token.

### Pick the token mode your Keycloak allows

`ogx-token.sh` gets the OGX token in one of these modes (`OGX_TOKEN_MODE` in `demo.env`, default
`auto`: device mode when Keycloak advertises the device grant, else a token you already have).

| Mode | What the client needs | Where it works |
|---|---|---|
| `device` | the OAuth 2.0 Device Authorization Grant on the demo client (file 00 sets it) | laptop, Dev Spaces, Web Terminal — one approval on any device, then silent refreshes; no browser or localhost needed |
| `browser` | standard flow + a `127.0.0.1:<port>` redirect URI + the ogx-api audience mapper claiming the ID token (`"id.token.claim": true`) | laptop only — Dev Spaces and the Web Terminal cannot reach the localhost callback |
| `token` | nothing — bring a token from your site's own flow (`OGX_USER_TOKEN`, `--token-file` or stdin) | laptop, Dev Spaces, Web Terminal |
| `password` | direct access grants on a (dedicated) client | laptop, Dev Spaces, Web Terminal — no browser, but the weakest posture |

- To watch, open **Observe → Traces** in the console and pick the tempo `data-science-tempomonolithic`
  and tenant `redhat-ods-monitoring`. Widen the
  time range if a trace is missing from the list; raise the trace limit or sort by span count to
  bring the full OGX run to the top. `demo-run.sh` prints every trace ID to paste into TraceQL.
- To run the agent hops as Agent Sandbox CRs instead of plain pods, set `DEMO_SANDBOX=true` in
  `demo.env` (needs step 24 and a pre-built `IMAGE`): same service accounts and spans, each sandbox
  expires at its shutdown deadline (15 minutes by default), and demo-run's step 5 checks the four
  sandbox rules in a real sandbox and records each as a span.
- To show usage and enforcement numbers on dashboards beside the traces, apply
  `manifests/17-console-dashboards.yaml` ([GUIDE 7](GUIDE.md#dashboards-for-the-demo)): the RHOAI Usage
  dashboard (Technology Preview) plus an `agent-gateways` dashboard for the MCP gateway.
- To show the identity check in the gen AI playground itself, apply `manifests/18-playground-mcp.yaml` and
  follow [Playground: one question, two users](GUIDE.md#playground-one-question-two-users): the same
  question asked as two users, pods for one and forbidden for the other.
- To show the playground's own traces beside the Tempo traces, apply `manifests/23-mlflow.yaml`
  (`MLFLOW_ENABLED=true` plus the two patches in its header): toggle Enable tracing in the
  playground's Configure dialog, then read the traces in the MLflow UI — the dashboard host's
  /mlflow path, or the MLflow entry in the dashboard menu: pick the playground's project as the
  workspace, open its experiment, Traces tab (Technology Preview). A per-answer View trace button
  may appear in some builds (Developer Preview) and opens the same span tree; it did not appear on
  RHOAI 3.5.2, so use the MLflow UI path. The agents' Tempo traces are unchanged.

## If something fails

- `./verify.sh` says which component is not Ready; fix it before re-running.
- Re-run one step only with `./demo-run.sh --step N`.
- The symptom table in [Troubleshooting](GUIDE.md#troubleshooting) covers most causes, from a pod
  with no SPIFFE socket to an OGX 401.
- For the span and field names on each hop, see [TRACE-FIELDS.md](TRACE-FIELDS.md) and
  [TRACE-FORMAT.md](TRACE-FORMAT.md).
