# ADR 022: Observe batch work through Argo Workflows, metrics first

Status: Accepted
Date: 2026-07-29

## Context

Every workload this lab observes so far is a long-lived service that answers
requests. sample-api and offpeak-api are both that shape, and the whole metrics
side is built around it: RED (rate, errors, duration) describes a service being
asked for something and answering. Batch work does not fit. One logical run is
spread over several short-lived pods, each of which exits when its step finishes
and takes its own state with it.

That gap is not academic. It comes from two problems left unfinished at a
previous job: observing model training runs on Argo Workflows, and observing
Airflow per-task CPU, memory, and crash cause. Under a Kubernetes executor those
two land in the same class, so one carrier answers both.

Four things had to be settled.

**Which carrier.** Argo Workflows, Kubeflow Pipelines, and MLflow are not three
candidates for one slot; they sit at different layers. Kubeflow Pipelines is an
ML pipeline abstraction that compiles down to Argo Workflow resources and lets
the Argo controller execute them, so choosing Argo covers KFP's execution layer
too. KFP adds a Python DSL, a component library, and MLMD lineage, and it also
runs a `driver` and a `launcher` container beside the user container in every
step, which is extra process weight inside the pod being measured. Measuring the
thinner thing first makes the numbers easier to trust. MLflow is not an
orchestrator at all: it is experiment tracking and a model registry. It records
model quality (loss, accuracy) while this platform records system behaviour
(duration, failure, resource use). They overlap without intersecting, and
MLflow's metrics are per-run per-step with thousands of steps per run, which is
cardinality that does not belong in Mimir. Neither KFP nor MLflow is installed.

**Whether to follow upstream's guide.** Argo ships an observability guide that
labels itself "opinionated ... not a reference architecture", and it conflicts
with this lab twice. It stores metrics through Prometheus remote write, which
ADR 014 rejects, and it runs its own Collector, which ADR 002 and ADR 009 reject.
Only its env-var contract is reused. There is no chart key and no ConfigMap key
for OTLP: setting `OTEL_EXPORTER_OTLP_ENDPOINT` is what enables it, so the
endpoint goes in `controller.extraEnv` and `executor.env`. That is the same shape
as ADR 021, where the KEDA interceptor took its endpoint through `extraEnvs`.

**Which version, and what it actually contains.** Chart `argo-workflows` 1.0.23
pins appVersion **v4.0.8**, and v4.0.8 has no tracing at all.
`util/telemetry/tracing.go` and `carrier.go` do not exist at that tag; they first
appear in **v4.1.0-rc1**, released one day later. The upstream tracing
documentation, the span hierarchy it describes, and the W3C context injection in
`workflowpod.go` are all real but unreleased, because readthedocs "latest" tracks
the main branch rather than the released version. This was found by running the
controller and noticing it logs "Starting OTLP metrics exporter" with no
equivalent line for traces.

**Where the workflows run.** Not in `demo`. Mimir builds the `job` label from
`service.namespace/service.name`, and the RED recording rules select
`job=~"demo/.*"`. Running workflows in `demo` would pull batch spans into the RED
aggregate once tracing exists. The namespace choice is load-bearing, not
cosmetic.

## Decision

Install Argo Workflows as its own Argo Application in namespace `argo` and point
its telemetry at the existing gateway. Scope this step to **metrics**, and assert
the absence of tracing rather than assume it.

- **Chart `argo-workflows` 1.0.23** (appVersion v4.0.8), namespace `argo`,
  sync-wave 3, so the Collector (wave 2) exists first. OTLP export retries, so
  the ordering is a preference rather than a hard dependency.
- **OTLP over gRPC on port 4317.** Argo's exporter defaults to gRPC. Note this is
  the opposite of ADR 021, where the KEDA interceptor is HTTP-only and needed
  4318. Same lab, same Collector, opposite port, because the client protocol
  differs.
- **No `OTEL_SERVICE_NAME`.** It was set and verified to have no effect: Argo
  hardcodes its own `service.name`, and the metrics arrive as
  `job="workflows-controller"` regardless. A value that is silently ignored is
  worse than no value, so it is removed and the real name documented. The label
  also carries **no namespace prefix**, unlike `demo/sample-api`, because that
  prefix comes from `service.namespace`, which the OTel Operator sets when it
  injects an SDK. Argo ships its own SDK, so nothing sets it.
- **Temporality stays Cumulative**, the Argo default. Mimir rejects delta unless
  explicitly enabled, so `metricsConfig.temporality: Delta` would make the
  metrics vanish on ingest.
- **CRDs stay on the chart default.** The chart installs them through a
  pre-install hook Job that fetches them from GitHub, so Argo CD does not track
  them. Accepted on purpose: Argo Workflows is a peer project, not a part of Argo
  CD, and Argo CD's job is to install it and hold it at the desired state rather
  than to reconcile another project's API definitions. The alternative,
  `crds.full: false`, makes them ordinary manifests Argo CD owns but minifies
  `workflows` and `workflowtemplates` to about 2KB behind
  `x-kubernetes-preserve-unknown-fields`, which would accept a mistyped
  WorkflowTemplate and fail at runtime instead of rejecting it on apply.
- **A WorkflowTemplate, not a Workflow.** A Workflow completes, Argo
  garbage-collects it, Argo CD sees the resource missing and recreates it, and
  the cluster runs the same job forever. The template is the static resource
  GitOps can own; runs are submitted from it.
- **`singleNamespace: true`** so the controller gets Roles rather than
  ClusterRoles. It only ever watches its own namespace here.
- **Executor memory limit 256Mi.** See the consequences below.
- **The RED recording rules gain a `job=~"demo/.*"` filter** (shipped with this
  step). `span_metrics` turns every span the Collector receives into RED metrics,
  so once Argo emits spans a failed workflow node, which carries
  `STATUS_CODE_ERROR`, would fire `AppHighErrorRatio` on the workflow controller
  as if an app were broken. The filter sits on the **denominator**: the
  error-ratio division matches on labels, so a job missing from
  `job:span_requests:rate5m` is dropped even when it appears in the errors rule.
  Filtering only the numerator looks correct and does nothing.

## Consequences

- **The first non-request-shaped workload in the lab.** Argo controller metrics
  land in Mimir through the same gateway and the same OTLP path as everything
  else: about 50 metric families, including `count_total` (workflow phase
  transitions), `pod_missing_total`, `operation_duration_seconds`, `is_leader`,
  and `k8s_request_*`. No second Collector, no scrape path, no remote write.
- **Tracing is absent, and that is asserted.** `verify_step9a` checks that the
  workflow pod carries no `TRACEPARENT` and that Tempo holds no Argo spans. Those
  checks fail on purpose when the chart moves to v4.1.x, which is the signal to
  start the trace-joining work rather than a regression to debug.
- **Verify against the tag you pin, not against main.** The whole tracing plan
  for this step was built from documentation and source that were correct for the
  main branch and absent from the release. Cheap to avoid once seen, and the
  general form is worth keeping: when a chart pins an appVersion, read that tag.
- **A resource limit that only a real run could find.** argoexec runs twice per
  step, as the `init` container and the `wait` sidecar, so the executor limit
  applies to every step of every workflow. At 128Mi it sat on the boundary: in
  one two-step run the first step's init container completed and the second was
  OOMKilled with exit 137, same pod spec, same image. The first verification run
  passed and the second failed, purely on node pressure. Rendering the chart
  cannot catch this class of bug.
- **That OOMKill is also the clearest statement of what is still missing.** The
  workflow reported only "child failed" and the step showed `Error`. The word
  `OOMKilled` exists only in the pod's terminated state, which Argo
  garbage-collects along with the pod, and neither the metrics nor the Argo UI
  keep it. So the platform can currently say a batch step failed, but not that it
  was killed for memory or how much it had used. Closing that is the next piece
  of work, and it needs a path to pod termination reasons plus per-task resource
  use, which is ADR 009's revisit trigger.
- **Two Argo projects now run side by side.** Argo CD in `argocd` syncs the
  cluster; Argo Workflows in `argo` runs batch work. They are unrelated projects
  with similar names, which is worth stating because the failure mode is a reader
  assuming one configures the other.
- **The Server UI is enabled but has no host port.** k3d host ports are fixed at
  cluster-create time (3000 to Grafana, 8081 to Argo CD), so a third UI needs
  `kubectl port-forward`. The UI is kept because comparing what it shows against
  the telemetry is how the value of controller-side spans gets judged in the next
  step.
- **Revisit trigger, since acted on. See ADR 023.** This said to upgrade when
  v4.1.0 leaves release candidate, and pick up tracing, W3C context propagation
  into the workflow pod, and argoexec's per-pod spans. Step 9b acted on it
  early, pinning the rc1 images rather than waiting for GA, because the wait
  bought a version number and no new facts. The predictions here held: the
  executor endpoint needed no change, and all three arrived. ADR 023 records
  what rc1 does and, more usefully, the two things it does not do.
- **Deliberately not built.** Model-quality metrics. Argo's custom workflow
  metrics could carry a final score cheaply, but system behaviour and model
  quality are different measurements with different cardinality profiles, and
  mixing them would dilute both. Per-task CPU and memory, and batch-shaped alerts
  on queue time and run duration, are also still open.
