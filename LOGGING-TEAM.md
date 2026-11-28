# Logging team: start here

You receive and store the agent traces and log lines that the platform team sends from the
OpenShift cluster. Everything was built and tested on OpenShift 4.22, OpenShift AI 3.5.2,
Connectivity Link 1.5 and Logging 6.6.

## 1. What to set up

1. **Traces:** accept OTLP over HTTPS at `/v1/traces` (or gRPC on port 4317).
2. **Log lines (optional):** accept OTLP logs at `/v1/logs` for the OGX server, and JSON POSTs for
   the other sources.
3. Send the platform team your endpoints and how they authenticate.

## 2. What you receive

**Traces.** One trace per user request, across the agents, the OGX server, the model calls and the
MCP tool calls, joined by the trace ID. Every field is described in
[TRACE-FIELDS.md](TRACE-FIELDS.md); start with its "Find fields by what you want to see" table
(who asked, what the AI did, which tools it called, health, security events, where it ran).

**Log lines** (when the platform team turns them on), details in the "Log lines" section of
[FORWARDING.md](FORWARDING.md):

- **OGX server:** one JSON line per record with `otelTraceID` and `otelSpanID`. Over OTLP each
  record also has a structured TraceId, so you can join log lines to traces without parsing.
- **Agents, gateways, guardrails, Authorino and Limitador:** JSON records with
  `kubernetes.namespace_name`, `kubernetes.pod_name`, `kubernetes.container_name`, `hostname`,
  `message`, `level`, `@timestamp` and `log_type`. Gateway access logs carry a request ID on each
  line.

## 3. Handle with care

- `user.id` is a user name: personal data.
- Keycloak session and token identifiers (`kc.*`) appear only if Keycloak tracing is turned on.
- Trace IDs, span IDs and response IDs are unique per request: query on them, do not use them as
  metric dimensions.

## 4. Check you are receiving

Ask the platform team for the trace ID of a demo request (`./demo-run.sh` prints it) and look it up
in your store. The platform team's `./forwarding-check.sh` shows what they send and any export
errors.
