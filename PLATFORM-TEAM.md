# Platform team: start here

You run the OpenShift cluster and send the agent traces (and, optionally, log lines) to the logging
team. Everything was built and tested on OpenShift 4.22, OpenShift AI 3.5.2, Connectivity Link 1.5
and Logging 6.6.

## 1. Build the demo

Follow [QUICKSTART.md](QUICKSTART.md): install the operators in its table, then apply the numbered
files in order (step N applies file NN). Things to know first:

- **Traces** go to OpenShift AI's own collector and Tempo. Step 7 turns them on with a
  DSCInitialization patch and applies a permissions workaround for RHAI-136625 (without it every span
  is dropped).
- **Connectivity Link 1.5** is one `rhcl-operator` subscription; it deploys Authorino, Limitador,
  DNS and the MCP gateway controller itself. Step 11 creates the Kuadrant CR. Do not install those
  operators separately.
- **Lightspeed** (step 22): its known issues — the blank button in mixed dark/light themes
  (OLS-4896) and the RAG client that gives up if RHOKP was not up at startup — are in the header of
  `manifests/22-lightspeed.yaml`.

## 2. Send traces to the logging team

Get the logging team's OTLP endpoint and how it authenticates, then add one entry under
`spec.monitoring.traces.exporters` in the DSCInitialization. [FORWARDING.md](FORWARDING.md) has the
YAML and the `oc patch` command.

## 3. Send log lines (optional)

Steps 19 and 20 install Logging 6.6 and one ClusterLogForwarder. Set these in `vars.env` first:

| Setting | What it does |
|---|---|
| `LOG_FWD_OGX` | the OGX server's logs, over OTLP (Technology Preview) |
| `LOG_FWD_AGENTS` | the agents' logs, over HTTP |
| `LOG_FWD_GATEWAYS` | the RHCL and MCP gateway access logs, over HTTP |
| `LOG_FWD_GUARDRAILS` | NeMo guardrails logs, over HTTP (noisy) |
| `LOG_FWD_KUADRANT` | Authorino and Limitador logs, over HTTP |
| `LOG_RECEIVER_OTLP_URL`, `LOG_RECEIVER_HTTP_URL` | the logging team's two endpoints |

Plan about 0.5 vCPU per node for the log collector; on our lab it added a worker.

## 4. Run the demo with your own names

Copy `demo.env.example` to `demo.env` and put in your names; `./demo-run.sh` reads it and runs the
whole demo in one command (`./demo-run.sh --dry-run` shows the plan first).

| Setting | What you put in |
|---|---|
| `DEMO_USER` | the user the requests act for (shown as `user.id`) |
| `DEMO_AGENTS` | your agents in call order, as `namespace/serviceaccount=Name`; the traces carry their real SPIFFE IDs |
| `DEMO_MCP_TOOL`, `DEMO_MCP_ARGS` | one MCP tool the last agent calls through the MCP gateway (servers are registered in step 15) |
| `DEMO_MCP_CONTRAST` | a service account with no RBAC, to show a refused call |
| `DEMO_MCP_ARGS_GUARDED` | arguments the guardrails should block (step 16) |
| `DEMO_OGX_URL`, `DEMO_OGX_MODEL`, `DEMO_OGX_PROMPT` | the OGX server, your model (the default is our lab's qwen3-8b) and your question |
| `OGX_TOKEN_MODE` | how `ogx-token.sh` gets the OGX token: `device` (the device grant on the client), `browser` (standard flow + localhost redirect + ID-token audience), `token` (nothing — bring one), `password` (direct access grants); default `auto` picks device when Keycloak advertises it. All work on the laptop; in Dev Spaces/Web Terminal use `device` or `token` |
| `IMAGE` | a probe image with `opentelemetry-sdk`, `opentelemetry-exporter-otlp-proto-http` and `spiffe` pre-installed — build one with `images/demo-agent/Containerfile` (podman, or the in-cluster `oc new-build` in that directory's README) and mirror it; the probe pods then skip `pip install` (the air-gapped path) |
| `PIP_INDEX_URL`, `PIP_TRUSTED_HOST` | an internal PyPI mirror for the probe pods' pip, used only when the image lacks the packages; `PIP_TRUSTED_HOST` is passed as `--trusted-host` when the mirror's TLS cert is not trusted |
| `DEMO_SANDBOX`, `DEMO_SANDBOX_TTL` | run the hops as Agent Sandbox CRs instead of plain pods (step 24, Technology Preview): same service accounts, so the SPIFFE IDs, MCP calls and spans are unchanged, and each sandbox expires at its `spec.shutdownTime` (`DEMO_SANDBOX_TTL`, minutes, default 15). demo-run's step 5 then checks the four sandbox guardrails in a real sandbox (`./sandbox-rules-test.sh`). Needs `AGENT_SANDBOX_ENABLED=true` in `vars.env` and REQUIRES the `IMAGE` above — the sandbox egress fence blocks pip/PyPI, so build `images/demo-agent` first and the scripts stop without it; the rules test's Secret and privileged-pod checks also need the API egress (`SANDBOX_API_EGRESS=true` with `SANDBOX_API_IP1..3` in `vars.env`, rendered before the demo) |

By default each hop runs as a short-lived pod under the agent's service account: the identities are
real, the agent's work is staged. To send the request into your own instrumented agent instead, set
`DEMO_ENTRY_URL` (and optionally `DEMO_ENTRY_METHOD`, `DEMO_ENTRY_BODY`, `DEMO_ENTRY_NAMESPACE`) in
`demo.env`.

### Pick the token mode your Keycloak allows

`ogx-token.sh` gets the OGX token in one of these modes (`OGX_TOKEN_MODE` in `demo.env`, default
`auto`: device mode when Keycloak advertises the device grant, else a token you already have).

| Mode | What the client needs | Where it works |
|---|---|---|
| `device` | the OAuth 2.0 Device Authorization Grant on the demo client (file 00 sets it) | laptop, Dev Spaces, Web Terminal — one approval on any device, then silent refreshes; no browser or localhost needed. Run `./demo-run.sh --dry-run` (the pre-flight approval) shortly before presenting: Keycloak caps the cached refresh token with the realm's SSO Session Idle (30 minutes by default), so an idle night forces a new approval. To outlast one: `offline_access`, or raise the realm's SSO Session Idle / client session settings (RHBK 26.6 Server Administration Guide, "Session and token timeouts") |
| `browser` | standard flow + a `127.0.0.1:<port>` redirect URI + the ogx-api audience mapper claiming the ID token (`"id.token.claim": true`) | laptop only — Dev Spaces and the Web Terminal cannot reach the localhost callback |
| `token` | nothing — bring a token from your site's own flow (`OGX_USER_TOKEN`, `--token-file` or stdin) | laptop, Dev Spaces, Web Terminal |
| `password` | direct access grants on a (dedicated) client | laptop, Dev Spaces, Web Terminal — no browser, but the weakest posture |

## 5. Check both sides

Run `./forwarding-check.sh`. It shows where traces are stored, what goes to the logging team, any
export errors in the last 15 minutes, the log forwarder's status, and the fields the logging team
receives. Run a demo request (`./demo-run.sh`) and give the logging team the trace ID it prints.

What you see yourself: the demo traces in the console under **Observe → Traces** (Tempo instance
`data-science-tempomonolithic`, tenant `redhat-ods-monitoring`).
