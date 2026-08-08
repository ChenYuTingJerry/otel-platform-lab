# ADR 024: The Collector reports on itself over OTLP, not through a scrape

Status: Accepted
Date: 2026-08-08

## Context

An audit of the pipeline turned up a gap that none of the earlier steps had
noticed. Every buffer between an application SDK and a backend is bounded and
held in memory: the SDK's own batch queue, the batch processor, and the
exporter's sending queue. Under pressure the pipeline drops data by design, and
`memory_limiter` refuses data on purpose so the process is not OOM killed.

The Collector counts all of that. `otelcol_receiver_refused_*`,
`otelcol_exporter_send_failed_*`, `otelcol_processor_incoming_items_total`
against `outgoing_items_total`, queue size against queue capacity. Those
counters had been produced since Step 2c and **nothing was reading any of them**.

So the honest answer to "did we lose telemetry, and how much" was "I cannot tell
you". The component most likely to lose data was the one component not reporting
into the system it feeds. That is the same shape as the gap ADR 018 names at the
cluster level, one layer further in.

## Decision

Turn on the Collector's own metrics through `service.telemetry.metrics.readers`,
using a periodic OTLP reader that pushes to **the Collector's own OTLP receiver**
on `localhost:4317`.

```yaml
service:
  telemetry:
    metrics:
      readers:
        - periodic:
            interval: 30000        # milliseconds
            exporter:
              otlp:
                protocol: grpc
                endpoint: http://localhost:4317
```

Two alternatives were rejected.

**Scraping the Collector's Prometheus endpoint.** The Collector can expose these
in Prometheus format for something to pull. Doing that means enabling the
`prometheus` receiver, which ADR 002 (one ingress, OTLP only) and ADR 014 (push,
not remote write) both argue against, and which ADR 018 deliberately deferred
when ArgoCD's metrics raised the same question. Turning it on for the
Collector's own metrics would settle that larger question as a side effect of a
small fix, which is the wrong way to decide it.

**Pushing straight to Mimir.** Simpler, and it skips the `resource` processor
and the batcher, so these metrics would be the only ones in the system without
`deployment.environment` and would not share the pipeline's batching. Sending to
its own receiver keeps them ordinary.

## Consequences

- **Verified on a running collector, not just rendered**, first on a throwaway
  one and then on the live sync. Metrics reach Mimir as `job="otelcol-k8s"` with
  the Kubernetes attributes already promoted by ADR 014's
  `promote_otel_resource_attributes`, so pod and namespace are real labels.
  `make verify` is 112/112 with the two new assertions in `verify_step4b`.
- **Both readers are kept, and that is not cosmetic.** Helm replaces lists
  rather than merging them, so declaring only the periodic reader silently
  deleted the chart's default Prometheus pull endpoint on 8888. That endpoint is
  worth keeping precisely because it does not travel the pipeline being
  debugged. Reaching it is not obvious: it binds to the pod IP, not localhost,
  and 8888 is not a declared container port, so `kubectl port-forward` gets
  nothing. Curl it from inside the cluster against the pod IP.
- **The counters that matter only appear once they have counted something.** With
  no traffic, only process and queue gauges arrive. `receiver_accepted`,
  `receiver_refused` and `exporter_sent` show up on first use, and
  `exporter_send_failed` only after a first failure. This was found by sending
  one span through the test collector and watching the series list grow.
  **It changes how you alert:** an `absent()` rule on a drop counter is
  meaningless, and "no series" cannot distinguish healthy from not-collecting.
  Alert on `rate(...) > 0` for drops, and use `otelcol_process_uptime_seconds_total`,
  which always exists, to prove the reporting path is alive.
- **These metrics ride the pipeline they describe.** Under memory pressure the
  limiter refuses them along with everything else, so the moment the drop
  counters matter most is the moment they are least likely to arrive. Stated
  rather than discovered. A genuinely independent path has to leave the process,
  which is the dead-man's-switch problem ADR 018 already documents and a
  single-node cluster cannot solve. This is still a large improvement on nothing.
- **Cost is small and bounded.** A fixed set of series every 30 seconds, no new
  component, no new port, no new RBAC.
- The chart's own `service.telemetry.resource` block logs a deprecation warning
  about the legacy inline map format. That comes from the chart, not from this
  decision, and is harmless.
- **Revisit trigger.** When something outside this cluster can receive
  telemetry, move the self-metrics to a path that does not share the failure
  domain, and add the heartbeat ADR 018 describes. Until then the limitation
  above stands and should be said out loud rather than papered over.
