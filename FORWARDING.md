# Sending the agent traces to another team

> Verified on our lab (OpenShift AI 3.5.2, 2026-11-28): a DSCI exporter to a stand-in OTLP receiver
> delivered every span of a demo run, and every field received is listed in TRACE-FIELDS.md.

Two teams, one contract: **team A** runs the cluster and sends; **team B** receives and stores.
What arrives is described field by field in [TRACE-FIELDS.md](TRACE-FIELDS.md).

## How the traces travel

| Hop | What does it | Configured in |
|---|---|---|
| Agents and OGX to the collector | the OpenTelemetry SDK in each pod, sending OTLP to `OTEL_EXPORTER_OTLP_ENDPOINT` | `manifests/08-opentelemetry.yaml` (agents), `manifests/10-ogx.yaml` (OGX) |
| Collector to storage | OpenShift AI's collector `data-science-collector` in `redhat-ods-monitoring`, writing to OpenShift AI's Tempo | the DSCInitialization, `spec.monitoring.traces` (`manifests/07-observability.yaml`) |
| Collector to team B | an extra exporter on the same collector | the DSCInitialization, `spec.monitoring.traces.exporters` |

Sources: Red Hat OpenShift AI 3.5, *Administer OpenShift AI*, "Enable the observability stack" and
"View traces in external tracing platforms"; Red Hat build of OpenTelemetry 3.11, *Forwarding
telemetry*.

**Not the ClusterLogForwarder.** These are OpenTelemetry spans, not log lines, and OGX's container
log has none of the fields in TRACE-FIELDS.md. The ClusterLogForwarder sends the log lines as well,
optionally: see [Log lines (optional)](#log-lines-optional).

## Team A: what to configure

1. Get from team B: the OTLP endpoint URL and how it authenticates.
2. Add an exporter to the DSCInitialization. OpenShift AI adds it to the collector's traces
   pipeline; the Tempo export stays as it is.

```yaml
spec:
  monitoring:
    traces:
      exporters:
        otlp_http/team-b:
          endpoint: https://otlp.team-b.example.com:4318   # team B's endpoint; /v1/traces is appended
```

```bash
oc patch dsci default-dsci --type merge -p \
  '{"spec":{"monitoring":{"traces":{"exporters":{"otlp_http/team-b":{"endpoint":"https://otlp.team-b.example.com:4318"}}}}}}'
```

3. Check: the collector's traces pipeline lists the exporter, and its log shows no export errors
   after a demo run:

```bash
oc get opentelemetrycollector data-science-collector -n redhat-ods-monitoring \
  -o jsonpath='{.spec.config.service.pipelines.traces.exporters}'
oc logs statefulset/data-science-collector-collector -n redhat-ods-monitoring | grep -i team-b
```

Team B confirms it sees the trace ID that `./demo-trace.sh` prints.

`spec.monitoring.traces.sampleRatio` sets how many requests are traced (unset means all). Lower it
before production.

## Team B: what to configure

1. Accept **OTLP traces** over HTTPS (port 4318, path `/v1/traces`, protobuf). If you prefer gRPC,
   say so; team A uses an `otlp_grpc` exporter on port 4317 instead.
2. Give team A the endpoint and the authentication it needs.
3. If your system cannot take OTLP directly, run an OpenTelemetry collector of your own in front of
   it. Red Hat does not support collectors built with third-party exporters.

## What team B gets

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

Steps 18–19 (`manifests/18-logging-operator.yaml`, `manifests/19-log-forwarder.yaml`) add Red Hat
OpenShift Logging 6.6 and one ClusterLogForwarder `agent-logs`, so team B
can also receive **log lines** from the same pods that send the traces. The forwarder only sends;
there is no LokiStack on the cluster, so team B stores the lines. Turn each source on with a flag
in `vars.env`:

| Flag (`vars.env`) | What it sends | Output | How to correlate |
|---|---|---|---|
| `LOG_FWD_OGX` | the `ogx` container in `${OGX_NAMESPACE}` | OTLP to `LOG_RECEIVER_OTLP_URL`, for example `https://otlp.team-b.example.com:4318/v1/logs` (Technology Preview) | `trace_id=<32 hex>` inside the message text |
| `LOG_FWD_AGENTS` | every container in `${AGENT_NAMESPACE}` except `ogx` (the two namespaces may be the same) | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | `trace_id` in the message, for Python agents that set `OTEL_PYTHON_LOG_CORRELATION=true` |
| `LOG_FWD_GATEWAYS` | the Gateway API gateway pods in `openshift-ingress` whose names match `LOG_GATEWAY_POD_REGEX` (Envoy access logs, on by default; the router is left out) and the MCP gateway pods in `mcp-gateway` | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | `x-request-id` |
| `LOG_FWD_KUADRANT` | the Authorino and Limitador pods in `kuadrant-system` | HTTP (JSON) to `LOG_RECEIVER_HTTP_URL` | no request ID; join by pod and time |

Team A:

1. Set the `LOG_FWD_*` flags and the two `LOG_RECEIVER_*` URLs in `vars.env`, then apply steps 18
   and 19 (see [QUICKSTART.md](QUICKSTART.md)). Check:
   `oc get clusterlogforwarders.observability.openshift.io agent-logs -n openshift-logging` shows Ready.

Team B:

1. Accept **OTLP logs** at `/v1/logs` on the OTLP URL (the OGX container only), and **JSON POSTs**
   on the HTTP URL for the rest.
2. Each HTTP record carries the ViaQ fields `kubernetes.namespace_name`, `kubernetes.pod_name`,
   `kubernetes.container_name`, `hostname`, `message`, `level`, `@timestamp` and `log_type`. Each
   OTLP record carries `body`, `timeUnixNano`, `severityText` and `attributes`, plus the `k8s.*`
   resource attributes (`k8s.namespace.name`, `k8s.pod.name`, `k8s.container.name`, `k8s.node.name`).

The OGX container writes `trace_id=<32 hex> span_id=<16 hex>` inside the message text:
`OTEL_PYTHON_LOG_CORRELATION="true"` in `manifests/10-ogx.yaml` turns it on, and a Python agent
gets the same lines by setting the same variable. Neither log output has a structured trace field,
so the receiver extracts the IDs from the message with:

```
trace_id=([0-9a-f]{32}) span_id=([0-9a-f]{16})
```

To join a log line to its trace, take the `trace_id` from the line and open that trace in the
console's **Observe → Traces**, or in team B's own store.

Not yet tested on our lab.

Sources: Red Hat OpenShift Logging 6.6, *Integrate* §1.4 (OTLP output) and §2.1–2.2 (HTTP output);
*Configure* §6.1–6.2 (service account, forwarder) and §9.1 (outputs); *Reference* §1.1 (ViaQ
fields) and §3.2 (OpenTelemetry semantic conventions).
