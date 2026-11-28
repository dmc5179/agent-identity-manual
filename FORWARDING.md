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

**Not the ClusterLogForwarder.** These are OpenTelemetry spans, not log lines. The
ClusterLogForwarder takes only `application`, `infrastructure` and `audit` logs and a `receiver`
for `http` or `syslog` (Red Hat OpenShift Logging 6.6, *Discover*, "Inputs and outputs"). OGX's
container log has none of the fields in TRACE-FIELDS.md.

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
