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
- **Lightspeed** on OpenShift 4.22 with Lightspeed 2.0.1: when the desktop is in dark mode and the
  console theme is light, its button is a blank white box (OLS-4896). Use light mode or the console
  Dark theme (User Preferences).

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

By default each hop runs as a short-lived pod under the agent's service account: the identities are
real, the agent's work is staged. To send the request into your own instrumented agent instead, set
`DEMO_ENTRY_URL` (and optionally `DEMO_ENTRY_METHOD`, `DEMO_ENTRY_BODY`, `DEMO_ENTRY_NAMESPACE`) in
`demo.env`.

## 5. Check both sides

Run `./forwarding-check.sh`. It shows where traces are stored, what goes to the logging team, any
export errors in the last 15 minutes, the log forwarder's status, and the fields the logging team
receives. Run a demo request (`./demo-run.sh`) and give the logging team the trace ID it prints.

What you see yourself: the demo traces in the console under **Observe → Traces** (Tempo instance
`data-science-tempomonolithic`, tenant `redhat-ods-monitoring`).
