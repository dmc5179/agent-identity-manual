# Sending the agent traces to another team

> Not yet tested end to end on the lab; the field list follows the captured traces in TRACE-FIELDS.md.

Two teams, one contract: **team A** runs the cluster and sends; **team B** receives and stores.
What arrives is described field by field in [TRACE-FIELDS.md](TRACE-FIELDS.md).

## Use the OpenTelemetry collector, not the ClusterLogForwarder

The OGX trace fields are OpenTelemetry **spans**, not log lines. The ClusterLogForwarder cannot
carry them: its inputs are `application`, `infrastructure`, `audit` and a `receiver` that accepts
only `http` or `syslog` (Red Hat OpenShift Logging 6.6, *Discover*, "Inputs and outputs"). It
forwards container stdout and node logs. OGX's stdout has none of the fields in TRACE-FIELDS.md.

The traces already pass through the Red Hat build of OpenTelemetry collector from
`manifests/08-opentelemetry.yaml`. Team A adds a second exporter there (Red Hat build of
OpenTelemetry 3.11, *Forwarding telemetry*, "Forwarding telemetry data to third-party systems").

How the spans get there: the OpenTelemetry SDK inside each pod exports OTLP to the address in
`OTEL_EXPORTER_OTLP_ENDPOINT`. For OGX that variable is set in `manifests/10-ogx.yaml`; for the
agents, the `Instrumentation` in `08` injects it. The supported operator for all of this is the
Red Hat build of OpenTelemetry (installed before step 8, see QUICKSTART).

### The OpenShift AI alternative, and why this manual does not use it

OpenShift AI 3.5 can run its own collector and Tempo: set `spec.monitoring.traces` in the
DSCInitialization, and it deploys `data-science-collector` in `redhat-ods-monitoring` (*Administer
OpenShift AI*, "Enable the observability stack" and "View traces in external tracing platforms").
Applications are then pointed at that collector, the same `OTEL_EXPORTER_OTLP_ENDPOINT` mechanism
as above, and `spec.monitoring.traces.exporters` adds external exporters. The gen AI playground's
**Enable tracing** toggle (Technology Preview) sets the OGX variables for you and sends to MLflow.

This manual keeps its own collector because the operator owns `data-science-collector`'s
configuration: there is no documented place in the DSCI for the processor that removes fields
before they reach team B, and the agents' traces need the `agents` Tempo tenant from `07`.

## Team A: what to configure

1. Get from team B: the OTLP endpoint URL, its CA certificate, and a token or header if it needs one.
2. Store them: a Secret `team-b-otlp` (key `token`) and a ConfigMap `team-b-ca` (key `ca.crt`) in
   `${TRACING_NAMESPACE}`.
3. Edit the `otel` OpenTelemetryCollector from `manifests/08-opentelemetry.yaml`: add the parts
   below. The Tempo pipeline stays as it is; the new pipeline receives the same spans.

```yaml
spec:
  env:
    - name: TEAM_B_TOKEN
      valueFrom: {secretKeyRef: {name: team-b-otlp, key: token}}
  volumes:
    - {name: team-b-ca, configMap: {name: team-b-ca}}
  volumeMounts:
    - {name: team-b-ca, mountPath: /etc/team-b-ca, readOnly: true}
  config:
    processors:
      attributes/team-b:             # what team B does not get (see "Fields left out")
        actions:
          - {key: db.statement, action: delete}
          - {key: kc.token.id, action: delete}
          - {key: kc.token.sid, action: delete}
          - {key: kc.sessionId, action: delete}
          - {key: kc.authenticationSessionId, action: delete}
          - {key: kc.authenticationTabId, action: delete}
          - {key: http.method, action: delete}        # older duplicates; the current
          - {key: http.status_code, action: delete}   # names (http.request.method, ...)
          - {key: http.target, action: delete}        # stay on the same span
          - {key: http.url, action: delete}
          - {key: http.scheme, action: delete}
          - {key: http.host, action: delete}
          - {key: http.server_name, action: delete}
          - {key: http.flavor, action: delete}
          - {key: http.user_agent, action: delete}
          - {key: net.host.port, action: delete}
          - {key: net.peer.ip, action: delete}
          - {key: net.peer.port, action: delete}
    exporters:
      otlp_http/team-b:
        endpoint: https://otlp.team-b.example.com:4318   # team B's endpoint; /v1/traces is appended
        tls:
          ca_file: /etc/team-b-ca/ca.crt
        headers:
          Authorization: "Bearer ${env:TEAM_B_TOKEN}"     # or whatever header team B asks for
    service:
      pipelines:
        traces/team-b:
          receivers: [otlp]
          processors: [k8s_attributes, attributes/team-b, batch]
          exporters: [otlp_http/team-b]
```

4. Check: `oc logs deploy/otel-collector -n ${TRACING_NAMESPACE}` shows no export errors after
   a demo run, and team B sees the trace ID that `./demo-trace.sh` prints.

Lower the sampling in `08` (`argument: "1"` means every request) before production.

## Team B: what to configure

1. Accept **OTLP traces** over HTTPS (port 4318, path `/v1/traces`, protobuf). If your store
   prefers gRPC, say so; team A switches the exporter to `otlp_grpc` on port 4317.
2. Give team A the endpoint, the CA, and the auth header.
3. If your system cannot take OTLP directly, put an OpenTelemetry collector of your own in front
   of it. Red Hat does not support collectors built with third-party exporters.

## What team B gets

- One trace per user request: the agents, OGX, the model rounds and the MCP tool calls, joined by
  the trace ID. Keycloak spans too, if Keycloak tracing is on.
- Every field in [TRACE-FIELDS.md](TRACE-FIELDS.md), except the ones below.
- Pod, namespace and node names on every span (added by the collector).

### Fields left out

| Fields | Why |
|---|---|
| `db.statement` | full SQL, including stored response text. The shipped OGX config already turns these spans off; this is a second guard |
| `kc.token.id`, `kc.token.sid`, `kc.sessionId`, `kc.authenticationSessionId`, `kc.authenticationTabId` | Keycloak session and token identifiers |
| `http.method`, `http.status_code`, `http.target`, `http.url`, `http.scheme`, `http.host`, `http.server_name`, `http.flavor`, `http.user_agent`, `net.host.port`, `net.peer.ip`, `net.peer.port` | older names; the same values arrive under the current names |

To send more or less, team A edits the `attributes/team-b` list; nothing else changes. To hash
instead of drop, use `action: hash` (for example on `user.id`).

`user.id` is a user name and is sent. Treat it as personal data.
