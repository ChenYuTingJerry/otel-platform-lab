# ADR 023: Argo Workflows tracing on a pinned release candidate

Status: Accepted
Date: 2026-07-31

## Context

ADR 022 brought Argo Workflows in as the first batch-shaped workload, scoped to
metrics. That scope was forced: chart 1.0.23 pins appVersion v4.0.8, and v4.0.8
has no tracing code at all (`util/telemetry/tracing.go` and `carrier.go` do not
exist at that tag). ADR 022 named its revisit trigger as "when v4.1.0 leaves
release candidate".

The trigger has not fired. v4.1.0 is still **rc1 only**, published 2026-07-23,
and argo-helm has not shipped a chart for v4.1.x either: 1.0.23 remains the
latest and still carries appVersion v4.0.8.

So the choice is between waiting for a version number and getting the facts now.
Everything this line of work exists to answer (does telemetry escape a pod that
lives for seconds, can a workload's span join the workflow's trace) needs
tracing to exist. Waiting buys nothing that can be learned from.

## Decision

Pin the **images** to `v4.1.0-rc1`, deliberately, and mark it as a release
candidate everywhere it appears.

This is an image pin, not a chart bump, because there is no chart to bump to.
The chart has a top-level `images.tag` that defaults to `.Chart.AppVersion`,
and `controller.image.tag`, `executor.image.tag` and `server.image.tag` each
default to it. So one key moves all three, and deleting that one key is the
whole revert.

Nothing else changes to enable tracing. rc1 switches its exporter on when
`OTEL_EXPORTER_OTLP_ENDPOINT` or `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` is set,
and defaults to gRPC. Both were already set to the gateway on 4317 in Step 9a.
Flipping the tag is the enablement.

## What rc1 actually does, verified on a running controller

First checked in a throwaway namespace before the change went to git, because
Argo CD syncs from `main` with selfHeal and there is only one cluster, then
re-checked against the live sync. **One claim from the pre-push run did not
survive that second check**, and it is corrected below rather than quietly
dropped: the pre-push run concluded that `TRACEPARENT` pointed at a span Argo
never emits. It does not. The live run showed it points at `createWorkflowPod`,
which is emitted. A single smoke run was not enough evidence for a claim that
shaped the next step's design.

- **The controller and argoexec land in one trace.** The controller emits
  `workflow` (root), `node`, `reconcileWorkflow`, `podReconciliation`,
  `persistUpdates`, `createWorkflowPod`. argoexec emits `runInitContainer` and
  `runWaitContainer` with their children from **inside the workflow pod**, and
  they hang under the controller's `createWorkflowPod`. So Argo propagates
  context across the pod boundary on its own, through the `TRACEPARENT` env var
  its custom carrier writes.
- **`TRACEPARENT` reaches every container, including `main`.** The user's own
  code can see where it sits in the trace.
- **It points at a real span.** The parent id in that header is the controller's
  `createWorkflowPod`, verified by decoding the header and finding that span id
  in the trace. That span already parents argoexec's `runInitContainer` and
  `runWaitContainer`, so a workload that extracts the context becomes a
  well-formed sibling of those two. **Nothing dangles, which makes Step 9c
  simpler than expected**: the join target exists, so the work is only about
  producing a span and having somewhere to send it.
- **Volume is modest, and the two emitters have different shapes.** The
  controller runs at roughly 0.3 to 0.5 spans/sec on a quiet lab cluster.
  argoexec is **bursty, and zero when nothing is running**, because it only
  exists inside workflow pods. One two-step run of the sample template produced
  87 spans. The thing worth checking was whether the reconcile spans fire per
  controller loop; they do not, they are per workflow.
- Trace resource attributes are richer than the metrics ones: `host.name`,
  `os.description` and similar, on top of `service.name`. Metrics carried only
  `job` and `deployment_environment`.

## What it does not do, which is the whole of Step 9c

- **`runMainContainer` is never emitted.** It is listed in rc1's
  `traces_list.go`, but no such span arrives, for a `container:` template or a
  `script:` one. There is no span standing for the user's own code.
- **The `main` container gets no OTLP endpoint.** `executor.env` reaches
  argoexec's init and wait containers only. So user code is told where it sits
  and not where to send anything. Whatever supplies the SDK in Step 9c has to
  supply the endpoint too.

## Consequences

- **The CRDs stay behind.** The chart's CRD install Job downloads from
  `crds.upgradeJob.crdBaseURL`, which defaults to the *chart's* release tag, not
  the appVersion. The controller runs rc1 against v4.0.8-era CRDs. Fine for
  tracing, which adds no CRD fields, but a new v4.1 Workflow field would be
  unreachable until the chart catches up.
- **There is no way to tune tracing through this chart.** Chart 1.0.23 has only
  `metricsConfig` and `telemetryConfig`, both about the Prometheus scrape
  endpoint. rc1 supports `TracingModifier{Disabled, DisableChildren,
  DisabledAttributes}` for turning individual spans off, and there is no values
  key that reaches it. Not a problem at the volume measured above, but it means
  the escape hatch is not available if that changes.
- **Two new span sources enter the metrics path.** `span_metrics` turns every
  span the Collector receives into RED metrics, so `workflows-controller` and
  `argoexec` now appear as job groups. The recording rules are scoped to
  `job=~"demo/.*"`, so the app RED aggregate stays clean. This also gives
  `verify_step9a`'s aggregate check real work to do for the first time: on
  v4.0.8 there was no second source, so it could only pass vacuously.
- **The controller logs two errors on every start.** OTel resource detection
  fails with `user: Current requires cgo or $USER set in environment`, logged at
  ERROR and then carried on from. Harmless, but it is noise that any
  alert-on-error-logs rule would pick up.
- **Step 9a's tripwire worked.** `verify_step9a` asserted the absence of
  tracing precisely so the upgrade would fail loudly. It did. Its tracing
  assertions have moved to `verify_step9b`, which keeps 9a about what 9a
  delivered.
- **Step 9b keeps the same habit.** The two gaps above are asserted as absences,
  so closing them in Step 9c fails those checks on purpose.
- **Revisit trigger.** v4.1.0 leaves release candidate. Then delete
  `images.tag` and move to a chart whose appVersion is v4.1.x, which also fixes
  the CRD skew. This is the one deliberate pre-release pin in the repo, and the
  point of writing it down here and in the values file is that it does not
  become permanent by accident.
