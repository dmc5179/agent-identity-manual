# Sending the agent traces to another team

> Verified on our lab (OpenShift AI 3.5.2, 2026-11-28): a DSCI exporter to a stand-in OTLP receiver
> delivered every span of a demo run, and every field received is listed in TRACE-FIELDS.md.

Two teams, one contract: **the platform team** runs the cluster and sends; **the logging team** receives and stores.
What arrives is described field by field in [TRACE-FIELDS.md](TRACE-FIELDS.md).

## How the traces travel

| Hop | What does it | Configured in |
|---|---|---|
| Agents and OGX to the collector | the OpenTelemetry SDK in each pod, sending OTLP to `OTEL_EXPORTER_OTLP_ENDPOINT` | `manifests/08-opentelemetry.yaml` (agents), `manifests/10-ogx.yaml` (OGX) |
| Collector to storage | OpenShift AI's collector `data-science-collector` in `redhat-ods-monitoring`, writing to OpenShift AI's Tempo | the DSCInitialization, `spec.monitoring.traces` (`manifests/07-observability.yaml`) |
| Collector to the logging team | an extra exporter on the same collector | the DSCInitialization, `spec.monitoring.traces.exporters` |

Sources: Red Hat OpenShift AI 3.5, *Administer OpenShift AI*, "Enable the observability stack" and
"View traces in external tracing platforms"; Red Hat build of OpenTelemetry 3.11, *Forwarding
telemetry*.

**Not the ClusterLogForwarder.** These are OpenTelemetry spans, not log lines, and OGX's container
log has none of the fields in TRACE-FIELDS.md. The ClusterLogForwarder sends the log lines as well,
optionally: see [Log lines (optional)](#log-lines-optional).

## Platform team: what to configure

1. Get from the logging team: the OTLP endpoint URL and how it authenticates.
2. Add an exporter to the DSCInitialization. OpenShift AI adds it to the collector's traces
   pipeline; the Tempo export stays as it is.

```yaml
spec:
  monitoring:
    traces:
      exporters:
        otlp_http/logging-team:
          endpoint: https://otlp.logging-team.example.com:4318   # the logging team's endpoint; /v1/traces is appended
```

```bash
oc patch dsci default-dsci --type merge -p \
  '{"spec":{"monitoring":{"traces":{"exporters":{"otlp_http/logging-team":{"endpoint":"https://otlp.logging-team.example.com:4318"}}}}}}'
```

3. Check: the collector's traces pipeline lists the exporter, and its log shows no export errors
   after a demo run:

```bash
oc get opentelemetrycollector data-science-collector -n redhat-ods-monitoring \
  -o jsonpath='{.spec.config.service.pipelines.traces.exporters}'
oc logs statefulset/data-science-collector-collector -n redhat-ods-monitoring | grep -i logging-team
```

The logging team confirms it sees the trace ID that `./demo-trace.sh` prints.

`spec.monitoring.traces.sampleRatio` sets how many requests are traced (unset means all). Lower it
before production.

## Logging team: what to configure

1. Accept **OTLP traces** over HTTPS (port 4318, path `/v1/traces`, protobuf). If you prefer gRPC,
   say so; the platform team uses an `otlp_grpc` exporter on port 4317 instead.
2. Give the platform team the endpoint and the authentication it needs.
3. If your system cannot take OTLP directly, run an OpenTelemetry collector of your own in front of
   it. Red Hat does not support collectors built with third-party exporters.

## What the logging team gets

- One trace per user request: the agents, OGX, the model rounds and the MCP tool calls, joined by
  the trace ID. Keycloak spans too, if Keycloak tracing is on.
- **Every** field in [TRACE-FIELDS.md](TRACE-FIELDS.md). Use its "Find fields by what you want to
  see" table to pick what to index or alert on.
- Pod, namespace and node names on every span, and the cluster's cloud details (added by the
  collector's `k8sattributes` and `resourcedetection` processors).

Fields that need care on the receiving side: `user.id` (a user name, personal data), the Keycloak
session and token identifiers (`kc.*`, when Keycloak tracing is on), and `db.statement` (full SQL;
the shipped `10-ogx.yaml` turns database spans off).

## Log lines (optional)

Steps 19–20 (`manifests/19-logging-operator.yaml`, `manifests/20-log-forwarder.yaml`) add Red Hat
OpenShift Logging 6.6 and one ClusterLogForwarder `agent-logs`, so the logging team
can also receive **log lines** from the same pods that send the traces. The forwarder only sends;
there is no LokiStack on the cluster, so the logging team stores the lines. Turn each source on with a flag
in `vars.env`:

| Flag (`vars.env`) | What it sends | Output | How to correlate |
|---|---|---|---|
| `LOG_FWD_OGX` | the `ogx` container in `${OGX_NAMESPACE}` | OTLP to `LOG_RECEIVER_OTLP_URL`, for example `https://otlp.logging-team.example.com:4318/v1/logs` (Technology Preview) | the structured `TraceId`/`SpanId` fields on the OTel log records that carry them (no regex) |
| `LOG_FWD_AGENTS` | every container in `${AGENT_NAMESPACE}` except `ogx` (the two namespaces may be the same) | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | `otelTraceID=<32 hex>` in the message, for Python agents that set `OTEL_PYTHON_LOG_CORRELATION=true` (HTTP records have no structured trace field) |
| `LOG_FWD_GATEWAYS` | the Gateway API gateway pods in `openshift-ingress` whose names match `LOG_GATEWAY_POD_REGEX` (Envoy access logs, on by default; the router and istiod are dropped) and the `mcp-gateway` containers except `nemo-guardrails` | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | `x-request-id` |
| `LOG_FWD_GUARDRAILS` | the `nemo-guardrails` container in `mcp-gateway` (noisy: ~700 lines in minutes) | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | no request ID; join by pod and time |
| `LOG_FWD_KUADRANT` | the Authorino and Limitador pods in `kuadrant-system` | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | no request ID; join by pod and time |

Each collector pod (DaemonSet `agent-logs`, one per node) requests 500m CPU and 64Mi memory: plan
about half a core per node. On our lab that pushed an OGX pod off the existing workers and the
cluster autoscaler added a worker. If that is unwanted, lower the request with
`spec.collector.resources` on the ClusterLogForwarder (Logging 6.6 *Configure*).

Platform team:

1. Set the `LOG_FWD_*` flags and the two `LOG_RECEIVER_*` URLs in `vars.env`, then apply steps 19
   and 20 (see [QUICKSTART.md](QUICKSTART.md)). Check:
   `oc get clusterlogforwarders.observability.openshift.io agent-logs -n openshift-logging` shows Ready.

Logging team:

1. Accept **OTLP logs** at `/v1/logs` on the OTLP URL (the OGX container only), and **JSON POSTs**
   on the HTTP URL for the rest.
2. Each HTTP record carries the ViaQ fields `kubernetes.namespace_name`, `kubernetes.pod_name`,
   `kubernetes.container_name`, `hostname`, `message`, `level`, `@timestamp` and `log_type`. Each
   OTLP record carries `body`, `timeUnixNano`, `severityText` and `attributes`, plus the `k8s.*`
   resource attributes (`k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, `k8s.node.name`);
   the OTel log records that carry trace context also carry structured `TraceId` and `SpanId` fields.

`manifests/10-ogx.yaml` sets two variables on OGX: `OTEL_PYTHON_LOG_CORRELATION="true"` adds the
trace context to each log record, and `OGX_LOG_FORMAT=json` writes one JSON object per line (OGX's
default console format wraps at 120 characters and splits the trace fields onto a separate line).
A request line then looks like:

```
{"event": "10.128.4.28:52696 - \"POST /v1/responses HTTP/1.1\" 200", "level": "info", "logger": "uvicorn.access", "otelSpanID": "0ffe149360c82d81", "otelTraceID": "30a2370ae0eca2b7772e9d5663e6cb1c", "otelTraceSampled": true, "otelServiceName": "ogx", "category": "server", "timestamp": "2026-11-28T19:52:37.041285Z"}
```

Over the OTLP output (`LOG_FWD_OGX`) the records that carry trace context also have structured
`TraceId` and `SpanId` fields: join on `TraceId`, no parsing needed. The JSON line is the record's
`body`. The HTTP (ViaQ) output has no structured trace field; there the receiver parses `message`
as JSON and reads `otelTraceID`, or uses `"otelTraceID": "([0-9a-f]{32})"`. A Python agent that sets
`OTEL_PYTHON_LOG_CORRELATION=true` writes the same `otelTraceID` and `otelSpanID` fields in its own
log format.

To join a log line to its trace, take the trace ID and open that trace in the console's
**Observe → Traces**, or in the logging team's own store.

Verified on our lab 2026-11-28 (Logging 6.6.2): steps 19–20 applied with all flags on. In a few
minutes the logging team received openshift-ingress gateway pods 2,915 records, `mcp-gateway` 726 (712 of them
from the `nemo-guardrails` container), `kuadrant-system` 318 (Authorino), the agent namespace 10 and
OGX 647; 16 of the OGX OTLP records carried a structured TraceId, the demo run's trace ID among
them; the router and istiod were dropped by the pod-name filter.

Sources: Red Hat OpenShift Logging 6.6, *Integrate* §1.4 (OTLP output) and §2.1–2.2 (HTTP output);
*Configure* §6.1–6.2 (service account, forwarder) and §9.1 (outputs); *Reference* §1.1 (ViaQ
fields) and §3.2 (OpenTelemetry semantic conventions).
