#!/usr/bin/env bash
#
# Automated verification for otel-platform-lab.
# Asserts the expected state of each build step. Exits non-zero if any check
# fails, so it can run in CI. Usage:
#
#   scripts/verify.sh step0   # scaffold: cluster + ArgoCD
#   scripts/verify.sh step1   # Grafana synced and reachable
#   scripts/verify.sh all     # every implemented step, in order
#
# Overridable via env: CTX, ARGO_URL, GRAFANA_URL, GRAFANA_PW.

set -uo pipefail

CTX="${CTX:-k3d-otel-lab}"
ARGO_URL="${ARGO_URL:-http://localhost:8081}"
GRAFANA_URL="${GRAFANA_URL:-http://localhost:3000}"
GRAFANA_PW="${GRAFANA_PW:-otel-lab-admin}"
KUBECTL="kubectl --context ${CTX}"

FAILED=0

pass() { printf '  [PASS] %s\n' "$1"; }
fail() { printf '  [FAIL] %s\n' "$1"; FAILED=$((FAILED + 1)); }

# assert_eq <desc> <expected> <actual>
assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

# assert_contains <desc> <needle> <haystack>
assert_contains() {
  case "$3" in
    *"$2"*) pass "$1" ;;
    *) fail "$1 (missing '$2')" ;;
  esac
}

# assert_ge <desc> <min> <actual>
assert_ge() {
  if [ "${3:-0}" -ge "$2" ] 2>/dev/null; then pass "$1"; else fail "$1 (expected >= $2, got '${3:-}')"; fi
}

# assert_not_contains <desc> <needle> <haystack>
assert_not_contains() {
  case "$3" in
    *"$2"*) fail "$1 (found '$2', expected absent)" ;;
    *) pass "$1" ;;
  esac
}

verify_step0() {
  echo "Step 0 - scaffold (cluster + ArgoCD):"

  local ready_nodes
  ready_nodes=$($KUBECTL get nodes --no-headers 2>/dev/null | grep -c ' Ready ')
  assert_ge "cluster has a Ready node" 1 "$ready_nodes"

  local argo_ready
  argo_ready=$($KUBECTL -n argocd get deploy argocd-server -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "argocd-server deployment available" 1 "$argo_ready"

  local ver
  ver=$(curl -s "${ARGO_URL}/api/version" 2>/dev/null)
  assert_contains "Argo API /api/version responds" '"Version"' "$ver"

  local ap code
  ap=$($KUBECTL -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)
  code=$(curl -s -o /dev/null -w '%{http_code}' "${ARGO_URL}/api/v1/session" \
    -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"${ap}\"}" 2>/dev/null)
  assert_eq "Argo admin login returns 200" "200" "$code"
}

verify_step1() {
  echo "Step 1 - Grafana via ArgoCD:"

  local gstate
  gstate=$($KUBECTL -n argocd get application grafana \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "grafana Application Synced/Healthy" "Synced/Healthy" "$gstate"

  local rstate
  rstate=$($KUBECTL -n argocd get application root \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "root Application Synced/Healthy" "Synced/Healthy" "$rstate"

  local np
  np=$($KUBECTL -n observability get svc grafana -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null)
  assert_eq "grafana Service NodePort is 30300" "30300" "$np"

  local avail
  avail=$($KUBECTL -n observability get deploy grafana -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "grafana deployment available" 1 "$avail"

  local health
  health=$(curl -s "${GRAFANA_URL}/api/health" 2>/dev/null)
  assert_contains "Grafana /api/health database ok" '"database": "ok"' "$health"

  local user
  user=$(curl -s -u "admin:${GRAFANA_PW}" "${GRAFANA_URL}/api/user" 2>/dev/null)
  assert_contains "Grafana admin login works" '"isGrafanaAdmin":true' "$user"

  # Datasources are no longer asserted here. Grafana starts empty, but from
  # Step 2b on, each backend ships its own datasource via the sidecar. The
  # Tempo datasource is checked in verify_step2b.
}

verify_step2a() {
  echo "Step 2a - OTel Operator:"

  local appstate
  appstate=$($KUBECTL -n argocd get application otel-operator \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "otel-operator Application Synced/Healthy" "Synced/Healthy" "$appstate"

  local avail
  avail=$($KUBECTL -n opentelemetry-operator-system get deploy opentelemetry-operator \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "operator deployment available" 1 "$avail"

  if $KUBECTL get crd opentelemetrycollectors.opentelemetry.io >/dev/null 2>&1; then
    pass "CRD opentelemetrycollectors present"
  else
    fail "CRD opentelemetrycollectors present"
  fi

  if $KUBECTL get crd instrumentations.opentelemetry.io >/dev/null 2>&1; then
    pass "CRD instrumentations present"
  else
    fail "CRD instrumentations present"
  fi

  local mwh
  mwh=$($KUBECTL get mutatingwebhookconfiguration -o name 2>/dev/null | grep -c opentelemetry)
  assert_ge "mutating webhook for opentelemetry present" 1 "$mwh"
}

verify_step2b() {
  echo "Step 2b - Tempo backend + Grafana datasource:"

  local appstate
  appstate=$($KUBECTL -n argocd get application tempo \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "tempo Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # Tempo runs as a StatefulSet. Its readinessProbe hits /ready on 3200, so a
  # ready replica already proves /ready responds; no port-forward needed.
  local ready
  ready=$($KUBECTL -n observability get statefulset tempo \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  assert_ge "tempo StatefulSet ready (readinessProbe hits /ready)" 1 "$ready"

  # OTLP gRPC ingress is exposed. The Collector (Step 2c) pushes traces here.
  local otlp
  otlp=$($KUBECTL -n observability get svc tempo \
    -o jsonpath='{.spec.ports[?(@.port==4317)].port}' 2>/dev/null)
  assert_eq "tempo Service exposes OTLP 4317" "4317" "$otlp"

  # The datasource sidecar loaded the Tempo datasource into Grafana.
  local ds
  ds=$(curl -s -u "admin:${GRAFANA_PW}" "${GRAFANA_URL}/api/datasources" 2>/dev/null)
  assert_contains "Grafana has a Tempo datasource" '"type":"tempo"' "$ds"
}

verify_step2c() {
  echo "Step 2c - OTel Collector (single ingress gateway):"

  local appstate
  appstate=$($KUBECTL -n argocd get application collector \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "collector Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # Gateway is a Deployment. An available replica proves it started and passed
  # its health_check readiness probe.
  local avail
  avail=$($KUBECTL -n observability get deploy otel-collector \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "collector deployment available" 1 "$avail"

  # OTLP ingress is exposed on both gRPC (4317) and HTTP (4318). Apps (Step 2d)
  # send here; nothing talks to a backend directly (ADR 002).
  local grpc http
  grpc=$($KUBECTL -n observability get svc otel-collector \
    -o jsonpath='{.spec.ports[?(@.port==4317)].port}' 2>/dev/null)
  assert_eq "collector Service exposes OTLP gRPC 4317" "4317" "$grpc"
  http=$($KUBECTL -n observability get svc otel-collector \
    -o jsonpath='{.spec.ports[?(@.port==4318)].port}' 2>/dev/null)
  assert_eq "collector Service exposes OTLP HTTP 4318" "4318" "$http"

  # The rendered config exports to Tempo. Proves the pipeline is wired without
  # needing a live trace (that is Step 2e).
  local cfg
  cfg=$($KUBECTL -n observability get cm otel-collector -o yaml 2>/dev/null)
  assert_contains "collector exports to Tempo" 'tempo.observability.svc.cluster.local:4317' "$cfg"
}

verify_step2d() {
  echo "Step 2d - auto-instrumentation + sample app:"

  # Both Applications Synced/Healthy.
  local injstate appstate
  injstate=$($KUBECTL -n argocd get application otel-injection \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "otel-injection Application Synced/Healthy" "Synced/Healthy" "$injstate"

  appstate=$($KUBECTL -n argocd get application sample-app \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "sample-app Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The Instrumentation CR is present in the app namespace.
  if $KUBECTL -n demo get instrumentation python >/dev/null 2>&1; then
    pass "Instrumentation CR present in demo"
  else
    fail "Instrumentation CR present in demo"
  fi

  # The sample app is running.
  local avail
  avail=$($KUBECTL -n demo get deploy sample-api \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "sample-api deployment available" 1 "$avail"

  # The webhook injected the auto-instrumentation init-container...
  local initc
  initc=$($KUBECTL -n demo get pod -l app=sample-api \
    -o jsonpath='{.items[0].spec.initContainers[*].name}' 2>/dev/null)
  assert_contains "auto-instrumentation init-container injected" "opentelemetry-auto-instrumentation" "$initc"

  # ...and pointed the exporter at the Collector, never a backend (ADR 002).
  local endpoint
  endpoint=$($KUBECTL -n demo get pod -l app=sample-api \
    -o jsonpath='{.items[0].spec.containers[0].env[?(@.name=="OTEL_EXPORTER_OTLP_ENDPOINT")].value}' 2>/dev/null)
  assert_contains "OTEL endpoint points at the Collector" "otel-collector.observability" "$endpoint"
}

verify_step2e() {
  echo "Step 2e - one trace queryable end to end:"

  # Drive a few requests so the app emits traces. Short-lived in-cluster pod.
  if $KUBECTL -n demo run trace-gen --rm -i --restart=Never \
    --image=curlimages/curl:latest --command -- \
    sh -c 'for i in 1 2 3 4 5; do curl -s -o /dev/null http://sample-api.demo.svc.cluster.local/rolldice; sleep 1; done' \
    >/dev/null 2>&1; then
    pass "drove traffic to sample-api /rolldice"
  else
    fail "drove traffic to sample-api /rolldice"
  fi

  # Query Tempo through the Grafana datasource proxy. Traces are ingested
  # asynchronously (Collector batch + Tempo write), so retry a few times.
  local resp=""
  for attempt in 1 2 3 4 5 6; do
    resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/tempo/api/search" \
      --data-urlencode 'q={ resource.service.name="sample-api" }' \
      --data-urlencode 'limit=5' 2>/dev/null)
    case "$resp" in
      *'"traceID"'*) break ;;
    esac
    sleep 5
  done
  assert_contains "Tempo returns a sample-api trace" '"traceID"' "${resp:-}"
}

verify_step3() {
  echo "Step 3 - Loki logs pipeline + trace correlation:"

  local appstate
  appstate=$($KUBECTL -n argocd get application loki \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "loki Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # Loki runs as a StatefulSet. Its readinessProbe hits /ready on 3100, so a
  # ready replica already proves /ready responds.
  local ready
  ready=$($KUBECTL -n observability get statefulset loki \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  assert_ge "loki StatefulSet ready (readinessProbe hits /ready)" 1 "$ready"

  # The datasource sidecar loaded the Loki datasource into Grafana.
  local ds
  ds=$(curl -s -u "admin:${GRAFANA_PW}" "${GRAFANA_URL}/api/datasources" 2>/dev/null)
  assert_contains "Grafana has a Loki datasource" '"type":"loki"' "$ds"

  # The logs-to-trace derived field must keep its url template. If the '$' is
  # not escaped as '$$' in the datasource YAML, Grafana's provisioning reads
  # ${__value.raw} as an env var and blanks it, so "View trace" sends an empty
  # trace id. Assert the loaded url still carries the template.
  local lds
  lds=$(curl -s -u "admin:${GRAFANA_PW}" "${GRAFANA_URL}/api/datasources/uid/loki" 2>/dev/null)
  assert_contains "Loki trace_id derived field url is set (\$ escaped)" '__value.raw' "$lds"

  # Drive traffic so the app emits a log line carrying its trace_id.
  if $KUBECTL -n demo run log-gen --rm -i --restart=Never \
    --image=curlimages/curl:latest --command -- \
    sh -c 'for i in 1 2 3 4 5; do curl -s -o /dev/null http://sample-api.demo.svc.cluster.local/rolldice; sleep 1; done' \
    >/dev/null 2>&1; then
    pass "drove traffic to sample-api /rolldice"
  else
    fail "drove traffic to sample-api /rolldice"
  fi

  # Query Loki through the Grafana proxy for a sample-api log line that carries
  # a trace_id (kept as structured metadata). The `| trace_id != ""` filter is
  # the whole point: it proves the log-to-trace pivot has something to key on.
  # Retry, since ingestion is async.
  local start end resp=""
  end=$(( $(date +%s) * 1000000000 ))
  start=$(( ($(date +%s) - 3600) * 1000000000 ))
  for attempt in 1 2 3 4 5 6; do
    resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/loki/loki/api/v1/query_range" \
      --data-urlencode 'query={service_name="sample-api"} | trace_id != ""' \
      --data-urlencode "start=${start}" --data-urlencode "end=${end}" \
      --data-urlencode 'limit=5' 2>/dev/null)
    case "$resp" in
      *'rolled a'*) break ;;
    esac
    sleep 5
  done
  assert_contains "Loki has a sample-api log line with a trace_id" 'rolled a' "${resp:-}"
}

verify_step4a() {
  echo "Step 4a - Mimir backend + Grafana datasource:"

  local appstate
  appstate=$($KUBECTL -n argocd get application mimir \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "mimir Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # Mimir runs as microservices (ingest-storage), not one binary. The ingester
  # is the write-path core: a ready ingester proves the OTLP write path can land
  # samples. It is a StatefulSet, so readyReplicas is the check.
  local ready
  ready=$($KUBECTL -n observability get statefulset mimir-ingester \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  assert_ge "mimir-ingester StatefulSet ready" 1 "$ready"

  # The datasource sidecar loaded the Mimir datasource. It speaks the Prometheus
  # query API, so the type is prometheus (there is no mimir datasource type).
  local ds
  ds=$(curl -s -u "admin:${GRAFANA_PW}" "${GRAFANA_URL}/api/datasources" 2>/dev/null)
  assert_contains "Grafana has a Mimir (prometheus) datasource" '"type":"prometheus"' "$ds"
}

verify_step4b() {
  echo "Step 4b - a span metric and the app counter queryable in Mimir:"

  # Drive traffic so the app emits spans (-> span metrics) and increments its
  # dice.rolls counter (-> direct metric). Short-lived in-cluster curl pod, same
  # idiom as step2e/step3.
  if $KUBECTL -n demo run metric-gen --rm -i --restart=Never \
    --image=curlimages/curl:latest --command -- \
    sh -c 'for i in 1 2 3 4 5 6 7 8; do curl -s -o /dev/null http://sample-api.demo.svc.cluster.local/rolldice; sleep 1; done' \
    >/dev/null 2>&1; then
    pass "drove traffic to sample-api /rolldice"
  else
    fail "drove traffic to sample-api /rolldice"
  fi

  # Query Mimir through the Grafana datasource proxy. The Mimir datasource URL
  # already ends in /prometheus, so the proxy path appends /api/v1/query to it.
  # Two metrics prove the two paths (see docs/adr/014, docs/adr/015):
  #   - traces_span_metrics_calls_total : RED metric the span_metrics connector
  #     derives from traces (no app change). The _total suffix needs Mimir's
  #     otel_metric_suffixes_enabled, which values.yaml sets.
  #   - dice_rolls_total : the app's own SDK counter, the direct path.
  # Both are pushed then ingested asynchronously (SDK exports ~60s, span metrics
  # flush on their own interval), so retry generously.
  local span_resp="" dice_resp=""
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if [ -z "$span_resp" ] || [ "$span_resp" = "empty" ]; then
      span_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
        "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
        --data-urlencode 'query=traces_span_metrics_calls_total{service_name="sample-api"}' 2>/dev/null)
    fi
    if [ -z "$dice_resp" ] || [ "$dice_resp" = "empty" ]; then
      dice_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
        "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
        --data-urlencode 'query=dice_rolls_total' 2>/dev/null)
    fi
    # A non-empty Prometheus vector has a "metric" object in its result array.
    case "$span_resp" in *'"metric"'*) : ;; *) span_resp="empty" ;; esac
    case "$dice_resp" in *'"metric"'*) : ;; *) dice_resp="empty" ;; esac
    [ "$span_resp" != "empty" ] && [ "$dice_resp" != "empty" ] && break
    sleep 5
  done
  assert_contains "Mimir returns a sample-api span metric (traces_span_metrics_calls_total)" \
    '"metric"' "$span_resp"
  assert_contains "Mimir returns the app counter (dice_rolls_total)" \
    '"metric"' "$dice_resp"

  # The Collector reports on itself (docs/adr/024). Two assertions, because the
  # two families behave differently and only one of them is safe to rely on.
  #
  # uptime always exists once the reader is running, so it proves the reporting
  # path itself is alive. The throughput counters only exist after the thing
  # they count has happened at least once, so they prove data is actually being
  # accounted for. Asserting only the second would fail on an idle collector;
  # asserting only the first would pass even if nothing were being counted.
  local self_resp="empty"
  for attempt in $(seq 1 12); do
    self_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
      --data-urlencode 'query=otelcol_process_uptime_seconds_total' 2>/dev/null)
    case "$self_resp" in *'"metric"'*) break ;; *) self_resp="empty" ;; esac
    sleep 10
  done
  assert_contains "the Collector reports its own metrics into Mimir" \
    '"metric"' "$self_resp"

  # Deliberately NOT a span counter. otelcol_receiver_accepted_spans_total does
  # not exist until a span has actually been received, so straight after a
  # collector restart it is absent and an assertion on it flakes. This one is
  # always present once the periodic reader has fired even once, because the
  # self-metrics themselves travel the metrics pipeline and get counted.
  local drop_resp
  drop_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
    --data-urlencode 'query=otelcol_processor_incoming_items_total' 2>/dev/null)
  assert_contains "the Collector's throughput counters are queryable" \
    '"metric"' "$drop_resp"
}

verify_injection() {
  echo "Injection - the webhook injects the auto-instrumentation init-container:"

  # Server-side dry-run a pod with the inject annotation, in demo (which holds
  # the `python` Instrumentation CR from Step 2d). The mutating webhook runs on a
  # server dry-run but nothing is persisted.
  #
  # This is the check verify_step2d cannot do. Step 2d inspects a long-lived pod
  # that was injected once; it stays green even if the webhook later breaks. Here
  # we exercise the webhook on a fresh pod. If the webhook cert has drifted,
  # mpod.kb.io (failurePolicy=Ignore) lets the pod through with no init-container,
  # so the result is empty rather than an error. That empty result is the failure.
  local initc
  initc=$($KUBECTL -n demo run inject-probe --dry-run=server \
    -o jsonpath='{.spec.initContainers[*].name}' \
    --image=sample-api:0.1.0 --restart=Never --override-type=merge \
    --overrides='{"metadata":{"annotations":{"instrumentation.opentelemetry.io/inject-python":"python"}}}' 2>/dev/null)
  assert_contains "webhook injects auto-instrumentation on a fresh pod" \
    "opentelemetry-auto-instrumentation" "$initc"
}

verify_step5a() {
  echo "Step 5a - the Mimir ruler and Alertmanager are up:"

  local appstate
  appstate=$($KUBECTL -n argocd get application mimir \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "mimir Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The ruler is a Deployment in mimir-distributed; only the alertmanager is a
  # StatefulSet (it has a PVC).
  local ruler_ready am_ready
  ruler_ready=$($KUBECTL -n observability get deployment mimir-ruler \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "mimir-ruler Deployment ready" 1 "$ruler_ready"
  am_ready=$($KUBECTL -n observability get statefulset mimir-alertmanager \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  assert_ge "mimir-alertmanager StatefulSet ready" 1 "$am_ready"

  # The ruler read API through the gateway (via the Grafana proxy). An empty rule
  # set is fine here; Step 5b loads the rules. This just proves the ruler answers.
  local rules_resp
  rules_resp=$(curl -s -u "admin:${GRAFANA_PW}" \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/rules" 2>/dev/null)
  assert_contains "Mimir ruler API reachable" '"status":"success"' "$rules_resp"
}

verify_step5b() {
  echo "Step 5b - the RED rules load and the ruler evaluates them:"

  local appstate
  appstate=$($KUBECTL -n argocd get application mimir-rules \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "mimir-rules Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The ruler lists our rule group and one of the alerts.
  local rules_resp
  rules_resp=$(curl -s -u "admin:${GRAFANA_PW}" \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/rules" 2>/dev/null)
  assert_contains "ruler has the app_red_alerts group" '"name":"app_red_alerts"' "$rules_resp"
  assert_contains "ruler has the AppHighErrorRatio alert" '"name":"AppHighErrorRatio"' "$rules_resp"

  # Drive traffic so the app emits spans (-> span metrics the rules read), then
  # read back a recording-rule series. Its presence proves the ruler evaluates.
  # Run the load in the BACKGROUND for the whole retry window, not a short burst:
  # span metrics reach Mimir only ~every 2 min, and rate[5m] needs a couple of
  # samples, so on a cold cluster a brief burst never accumulates enough. Sustain
  # the traffic so the counter keeps climbing across export cycles.
  $KUBECTL -n demo delete pod metric-gen --ignore-not-found --now >/dev/null 2>&1
  if $KUBECTL -n demo run metric-gen --restart=Never \
    --image=curlimages/curl:latest --command -- sh -c '\
      end=$(( $(date +%s) + 360 )); \
      while [ $(date +%s) -lt $end ]; do \
        curl -s -o /dev/null http://sample-api.demo.svc.cluster.local/rolldice; \
      done' >/dev/null 2>&1; then
    pass "drove traffic to sample-api /rolldice"
  else
    fail "drove traffic to sample-api /rolldice"
  fi

  # The ruler evaluates on an interval, and the span metric has to reach Mimir
  # first, then rate[5m] needs a couple of samples ~2 min apart, so retry for up
  # to ~5 min. No job filter: Mimir sets job to "<namespace>/<service.name>"
  # (demo/sample-api), and this is the only job that produces span metrics, so the
  # bare recording series is enough proof.
  local rec_resp="empty"
  for attempt in $(seq 1 60); do
    rec_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
      --data-urlencode 'query=job:span_requests:rate5m' 2>/dev/null)
    case "$rec_resp" in *'"metric"'*) break ;; *) rec_resp="empty" ;; esac
    sleep 5
  done
  $KUBECTL -n demo delete pod metric-gen --ignore-not-found --now >/dev/null 2>&1
  assert_contains "ruler wrote the recording rule series (job:span_requests:rate5m)" \
    '"metric"' "$rec_resp"
}

verify_step5c() {
  echo "Step 5c - the webhook sink is up and the alert path is reachable:"

  local appstate avail
  appstate=$($KUBECTL -n argocd get application alert-sink \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "alert-sink Application Synced/Healthy" "Synced/Healthy" "$appstate"
  avail=$($KUBECTL -n observability get deployment alert-sink \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "alert-sink Deployment available" 1 "$avail"

  local am_ready alerts_resp
  am_ready=$($KUBECTL -n observability get statefulset mimir-alertmanager \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  assert_ge "mimir-alertmanager StatefulSet ready" 1 "$am_ready"
  # The ruler alerts API answers (the ruler -> Alertmanager path is wired). A real
  # alert takes 5m of sustained errors to fire, so that is a manual check, not here.
  alerts_resp=$(curl -s -u "admin:${GRAFANA_PW}" \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/alerts" 2>/dev/null)
  assert_contains "ruler alerts API reachable" '"status":"success"' "$alerts_resp"
}

verify_step5d() {
  echo "Step 5d - the RED dashboard loaded into Grafana:"

  local appstate
  appstate=$($KUBECTL -n argocd get application grafana-dashboards \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "grafana-dashboards Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The sidecar imports the dashboard asynchronously, so retry until it appears.
  local dash_resp="empty"
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    dash_resp=$(curl -s -u "admin:${GRAFANA_PW}" \
      "${GRAFANA_URL}/api/dashboards/uid/app-red" 2>/dev/null)
    case "$dash_resp" in *'"uid":"app-red"'*) break ;; *) dash_resp="empty" ;; esac
    sleep 5
  done
  assert_contains "RED dashboard imported (uid app-red)" '"uid":"app-red"' "$dash_resp"
}

verify_step6a() {
  echo "Step 6a - platform self-health (k8s_cluster metrics + alerts + dashboard):"

  # The collector now carries the k8s_cluster receiver + its ClusterRole. Argo
  # syncs it on the existing collector Application (no new Application).
  local appstate
  appstate=$($KUBECTL -n argocd get application collector \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "collector Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The ClusterRole + binding exist and target the collector's ServiceAccount, so
  # the receiver can actually list/watch the API server.
  local crb_sa
  crb_sa=$($KUBECTL get clusterrolebinding otel-collector \
    -o jsonpath='{.subjects[0].name}' 2>/dev/null)
  assert_eq "collector ClusterRoleBinding targets its ServiceAccount" "otel-collector" "$crb_sa"

  # k8s_cluster metrics reached Mimir AND carry promoted workload identity. The
  # collector watches the API server continuously, so this needs no traffic, but
  # the OTLP export + ingest is async, so retry. Asserting the k8s_deployment_name
  # label is present proves promote_otel_resource_attributes worked (without it the
  # series collapses to a single unlabeled one). See docs/adr/018.
  local wl_resp="empty"
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    wl_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
      --data-urlencode 'query=k8s_deployment_available{k8s_namespace_name="observability"}' 2>/dev/null)
    case "$wl_resp" in *'"k8s_deployment_name"'*) break ;; *) wl_resp="empty" ;; esac
    sleep 5
  done
  assert_contains "Mimir returns k8s_deployment_available for observability" '"metric"' "$wl_resp"
  assert_contains "the series carries the promoted k8s_deployment_name label" \
    '"k8s_deployment_name"' "$wl_resp"

  # The ruler loaded the platform-health group alongside the RED rules.
  local rules_resp
  rules_resp=$(curl -s -u "admin:${GRAFANA_PW}" \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/rules" 2>/dev/null)
  assert_contains "ruler has the platform_health_alerts group" \
    '"name":"platform_health_alerts"' "$rules_resp"
  assert_contains "ruler has the PlatformDeploymentUnavailable alert" \
    '"name":"PlatformDeploymentUnavailable"' "$rules_resp"

  # The platform-health dashboard imported into Grafana.
  local dash_resp="empty"
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    dash_resp=$(curl -s -u "admin:${GRAFANA_PW}" \
      "${GRAFANA_URL}/api/dashboards/uid/platform-health" 2>/dev/null)
    case "$dash_resp" in *'"uid":"platform-health"'*) break ;; *) dash_resp="empty" ;; esac
    sleep 5
  done
  assert_contains "platform-health dashboard imported (uid platform-health)" \
    '"uid":"platform-health"' "$dash_resp"
}

verify_step6b() {
  echo "Step 6b - node-local log-filtering agent (opt-in agent+gateway topology):"

  # The agent is its own Argo Application (a second Collector release, DaemonSet).
  local appstate
  appstate=$($KUBECTL -n argocd get application collector-agent \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "collector-agent Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The agent runs as a DaemonSet (one pod per node), not a Deployment. In
  # daemonset mode the chart names the workload <fullname>-agent, so the DaemonSet
  # is otel-agent-agent while the Service (below) stays otel-agent.
  local ds_ready
  ds_ready=$($KUBECTL -n observability get daemonset otel-agent-agent \
    -o jsonpath='{.status.numberReady}' 2>/dev/null)
  assert_ge "otel-agent DaemonSet has a ready pod" 1 "$ds_ready"

  # The app reaches the agent through this Service (single-node simplification).
  local svc
  svc=$($KUBECTL -n observability get svc otel-agent \
    -o jsonpath='{.spec.ports[?(@.port==4318)].port}' 2>/dev/null)
  assert_eq "otel-agent Service exposes OTLP HTTP 4318" "4318" "$svc"

  # The sample app routes its LOGS to the agent (per-signal endpoint). Traces and
  # metrics are untouched and still go to the gateway.
  local logs_ep
  logs_ep=$($KUBECTL -n demo get pod -l app=sample-api \
    -o jsonpath='{.items[0].spec.containers[0].env[?(@.name=="OTEL_EXPORTER_OTLP_LOGS_ENDPOINT")].value}' 2>/dev/null)
  assert_contains "sample-api logs endpoint points at otel-agent" "otel-agent.observability" "$logs_ep"

  # Drive traffic: each /rolldice emits a DEBUG "dice.debug" line (noise) and an
  # INFO "rolled a" line. The agent must drop the DEBUG and keep the INFO.
  if $KUBECTL -n demo run log-gen-6b --rm -i --restart=Never \
    --image=curlimages/curl:latest --command -- \
    sh -c 'for i in 1 2 3 4 5 6 7 8; do curl -s -o /dev/null http://sample-api.demo.svc.cluster.local/rolldice; sleep 1; done' \
    >/dev/null 2>&1; then
    pass "drove traffic to sample-api /rolldice"
  else
    fail "drove traffic to sample-api /rolldice"
  fi

  # Positive first: the INFO line must reach Loki (proves logs flow app -> agent ->
  # gateway -> Loki, and the query window is right). Retry, ingestion is async.
  local start end info_resp="empty"
  end=$(( $(date +%s) * 1000000000 ))
  start=$(( ($(date +%s) - 3600) * 1000000000 ))
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    info_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/loki/loki/api/v1/query_range" \
      --data-urlencode 'query={service_name="sample-api"} |= "rolled a"' \
      --data-urlencode "start=${start}" --data-urlencode "end=${end}" \
      --data-urlencode 'limit=5' 2>/dev/null)
    case "$info_resp" in *'rolled a'*) break ;; *) info_resp="empty" ;; esac
    sleep 5
  done
  assert_contains "Loki kept the INFO 'rolled a' line (passed the filter)" 'rolled a' "$info_resp"

  # Negative: the DEBUG line must NOT be in Loki. It was emitted in the same
  # requests as the INFO line above, so if the INFO line arrived, the DEBUG line
  # would have too had it not been dropped. Query the marker; expect no results.
  local end2 debug_resp
  end2=$(( $(date +%s) * 1000000000 ))
  debug_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
    "${GRAFANA_URL}/api/datasources/proxy/uid/loki/loki/api/v1/query_range" \
    --data-urlencode 'query={service_name="sample-api"} |= "dice.debug"' \
    --data-urlencode "start=${start}" --data-urlencode "end=${end2}" \
    --data-urlencode 'limit=5' 2>/dev/null)
  assert_not_contains "Loki dropped the DEBUG 'dice.debug' line (agent filtered it)" \
    'dice.debug' "$debug_resp"
}

verify_step7() {
  echo "Step 7 - KEDA autoscaler (scale sample-api on request rate):"

  # KEDA is its own Argo Application (sync-wave -1), installs the operator, the
  # metrics apiserver, the admission webhooks and the CRDs.
  local appstate
  appstate=$($KUBECTL -n argocd get application keda \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "keda Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The ScaledObject shipped with the sample app and KEDA reconciled it to Ready.
  # Ready=True means the trigger (the Mimir query) validated and the HPA was
  # created.
  local so_ready
  so_ready=$($KUBECTL -n demo get scaledobject sample-api \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  assert_eq "ScaledObject sample-api is Ready" "True" "$so_ready"

  # KEDA created the HPA that actually owns the replica count. Its name is
  # keda-hpa-<scaledobject>, and it targets the sample-api Deployment. This is
  # the runtime owner of /spec/replicas (git no longer sets it). See docs/adr/020.
  local hpa_target
  hpa_target=$($KUBECTL -n demo get hpa keda-hpa-sample-api \
    -o jsonpath='{.spec.scaleTargetRef.name}' 2>/dev/null)
  assert_eq "KEDA's HPA targets the sample-api Deployment" "sample-api" "$hpa_target"

  # Drive sustained load and watch the Deployment scale past its floor of 1. The
  # signal is laggy: the span metric lands in Mimir only ~every 2 min, so the 5m
  # rate() window needs a few minutes of traffic before it clears the threshold.
  # Run traffic in the background (long enough to cover the poll) and peak-track
  # the replica count.
  $KUBECTL -n demo delete pod load-gen-7 --ignore-not-found --now >/dev/null 2>&1
  $KUBECTL -n demo run load-gen-7 --restart=Never \
    --image=curlimages/curl:latest --command -- sh -c '\
      end=$(( $(date +%s) + 600 )); \
      for w in 1 2 3 4 5 6 7 8; do \
        ( while [ $(date +%s) -lt $end ]; do \
            curl -s -o /dev/null http://sample-api.demo.svc.cluster.local/rolldice; \
          done ) & \
      done; wait' >/dev/null 2>&1 &&
    pass "started background load against sample-api /rolldice" ||
    fail "started background load against sample-api /rolldice"

  # Poll up to ~7.5 min: rate[5m] needs ~2 samples to exceed the threshold, and
  # the samples land only ~every 2 min, so give it a wide margin before the HPA
  # reacts. (This is the slow, coarse-metric reality, not impatience.)
  local replicas peak=1
  for attempt in $(seq 1 56); do
    replicas=$($KUBECTL -n demo get deploy sample-api -o jsonpath='{.spec.replicas}' 2>/dev/null)
    if [ "${replicas:-1}" -gt "$peak" ] 2>/dev/null; then peak=$replicas; fi
    if [ "${replicas:-1}" -gt 1 ] 2>/dev/null; then break; fi
    sleep 8
  done
  assert_ge "sample-api scaled above 1 replica under load" 2 "$peak"

  # Stop the load and confirm it returns to the floor. Scale-down is slow with a
  # 5m window: after traffic stops the rate() stays high until the window clears
  # (~5 min), then falls below the threshold and the HPA scales down after its 30s
  # stabilization. So poll up to ~6.5 min. (This is why step7 is the slow verify.)
  $KUBECTL -n demo delete pod load-gen-7 --ignore-not-found --now >/dev/null 2>&1
  local back="unknown"
  for attempt in $(seq 1 49); do
    back=$($KUBECTL -n demo get deploy sample-api -o jsonpath='{.spec.replicas}' 2>/dev/null)
    if [ "${back:-2}" -eq 1 ] 2>/dev/null; then break; fi
    sleep 8
  done
  assert_eq "sample-api scaled back to 1 after load stopped" "1" "$back"
}

verify_step8() {
  echo "Step 8 - KEDA HTTP Add-on (offpeak-api scales to zero):"

  # The HTTP Add-on is its own Argo Application (sync-wave -1). It installs the
  # interceptor, the external scaler, and the HTTPScaledObject CRD.
  local appstate
  appstate=$($KUBECTL -n argocd get application keda-http-addon \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "keda-http-addon Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The HTTPScaledObject shipped with the offpeak app and reconciled to Ready.
  # Ready means the add-on wired the routing and created the scaling objects.
  local hso_ready
  hso_ready=$($KUBECTL -n demo get httpscaledobject offpeak-api \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  assert_eq "HTTPScaledObject offpeak-api is Ready" "True" "$hso_ready"

  # Rests at zero. With replicas.min 0 and no traffic, the KEDA operator drives
  # the Deployment to 0 (the 0<->1 transition is KEDA's, not the HPA's, since an
  # HPA floor is 1). Poll up to ~3 min for it to settle after scaledownPeriod.
  local rested="unknown"
  for attempt in $(seq 1 22); do
    rested=$($KUBECTL -n demo get deploy offpeak-api -o jsonpath='{.spec.replicas}' 2>/dev/null)
    if [ "${rested:-1}" -eq 0 ] 2>/dev/null; then break; fi
    sleep 8
  done
  assert_eq "offpeak-api rests at 0 replicas when idle" "0" "$rested"

  # Wake on request, and the request must be served, not dropped. Hit the
  # interceptor proxy (NOT the Service directly) with the routing Host header.
  # The interceptor holds the request while KEDA scales 0 -> 1 and the pod goes
  # Ready, then forwards it. Give the single request a wide timeout to cover pod
  # schedule + SDK init container + readiness. Capture the HTTP status code.
  $KUBECTL -n demo delete pod wake-8 --ignore-not-found --now >/dev/null 2>&1
  local wake_out code
  wake_out=$($KUBECTL -n demo run wake-8 --restart=Never --rm -i \
    --image=curlimages/curl:latest --command -- \
    sh -c "curl -s -o /dev/null -w 'CODE=%{http_code}' --max-time 150 \
      -H 'Host: offpeak-api' \
      http://keda-add-ons-http-interceptor-proxy.keda.svc.cluster.local:8080/rolldice" \
    2>/dev/null)
  case "$wake_out" in *CODE=*) code=${wake_out#*CODE=}; code=${code%%[!0-9]*} ;; *) code="" ;; esac
  assert_eq "a request through the interceptor is served (2xx) from a cold start" "200" "$code"

  # The waking request pulled it off zero. Since curl only returns after the pod
  # served it, the Deployment is at >= 1 now.
  local woke
  woke=$($KUBECTL -n demo get deploy offpeak-api -o jsonpath='{.spec.replicas}' 2>/dev/null)
  assert_ge "offpeak-api woke to at least 1 replica on the request" 1 "$woke"

  # Rests again. After the request, with no more traffic, it returns to 0 once
  # scaledownPeriod (60s) plus the rate window clears. Poll up to ~3 min.
  local back0="unknown"
  for attempt in $(seq 1 22); do
    back0=$($KUBECTL -n demo get deploy offpeak-api -o jsonpath='{.spec.replicas}' 2>/dev/null)
    if [ "${back0:-1}" -eq 0 ] 2>/dev/null; then break; fi
    sleep 8
  done
  assert_eq "offpeak-api returns to 0 after the request (scaledownPeriod)" "0" "$back0"

  # The autoscaling layer is self-observed: the interceptor pushes its own request
  # metrics into the Collector over OTLP, so they land in Mimir like any signal.
  # The OTLP name interceptor.request.count arrives as interceptor_request_count
  # (with Mimir's otel_metric_suffixes_enabled, a _total may be appended), so
  # match the family with a regex. Retry: OTLP export interval defaults to ~60s.
  local icept_resp="empty"
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
    icept_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
      --data-urlencode 'query={__name__=~"interceptor_request_count.*"}' 2>/dev/null)
    case "$icept_resp" in *'"metric"'*) break ;; *) icept_resp="empty" ;; esac
    sleep 8
  done
  assert_contains "Mimir has the interceptor's own request metric (self-observed over OTLP)" \
    '"metric"' "$icept_resp"
}

verify_step9a() {
  echo "Step 9a - Argo Workflows batch telemetry:"

  # Two Applications: the chart (wave 3) and the sample WorkflowTemplate (wave 4).
  local appstate
  appstate=$($KUBECTL -n argocd get application argo-workflows \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "argo-workflows Application Synced/Healthy" "Synced/Healthy" "$appstate"

  appstate=$($KUBECTL -n argocd get application argo-workflow-samples \
    -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)
  assert_eq "argo-workflow-samples Application Synced/Healthy" "Synced/Healthy" "$appstate"

  # The controller is a Deployment, not a StatefulSet.
  local ready
  ready=$($KUBECTL -n argo get deploy argo-workflows-workflow-controller \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
  assert_ge "workflow-controller Deployment available" 1 "$ready"

  # The CRDs come from the chart's pre-install hook Job, not from Argo CD's
  # desired state, so assert them directly rather than trusting the Application.
  local crd
  crd=$($KUBECTL get crd workflowtemplates.argoproj.io \
    -o jsonpath='{.metadata.name}' 2>/dev/null)
  assert_eq "Workflow CRDs installed by the hook Job" "workflowtemplates.argoproj.io" "$crd"

  # The template Argo CD manages. Runs are submitted from it, and are
  # deliberately not in git (a completed Workflow would be GC'd and recreated).
  local tmpl
  tmpl=$($KUBECTL -n argo get workflowtemplate batch-demo \
    -o jsonpath='{.metadata.name}' 2>/dev/null)
  assert_eq "batch-demo WorkflowTemplate present" "batch-demo" "$tmpl"

  # Submit one run. `kubectl create` (not apply) with generateName, so repeated
  # verification runs do not collide on a name.
  $KUBECTL -n argo delete workflow -l verify=step9a --ignore-not-found >/dev/null 2>&1
  local wf
  wf=$($KUBECTL -n argo create -o jsonpath='{.metadata.name}' -f - <<'EOF' 2>/dev/null
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  generateName: verify-step9a-
  namespace: argo
  labels:
    verify: step9a
spec:
  workflowTemplateRef:
    name: batch-demo
EOF
)
  if [ -n "${wf:-}" ]; then pass "submitted a workflow from batch-demo ($wf)"; else fail "submitted a workflow from batch-demo"; fi

  # Wait for it to finish. Two steps of 5s and 10s plus pod scheduling and the
  # argoexec image pull on a cold node, so allow a few minutes.
  local phase="unknown"
  if [ -n "${wf:-}" ]; then
    for attempt in $(seq 1 40); do
      phase=$($KUBECTL -n argo get workflow "$wf" -o jsonpath='{.status.phase}' 2>/dev/null)
      case "$phase" in Succeeded|Failed|Error) break ;; esac
      sleep 6
    done
  fi
  assert_eq "the workflow reaches Succeeded" "Succeeded" "$phase"

  # Controller metrics over OTLP into Mimir.
  #
  # job is "workflows-controller", with NO namespace prefix. Two things about
  # that, both found live and both easy to get wrong:
  #
  #   - Argo hardcodes its service.name. Setting OTEL_SERVICE_NAME on the
  #     controller is accepted and then ignored, so do not assume the name you
  #     configured is the name you query.
  #   - There is no "<namespace>/" prefix, unlike demo/sample-api. That prefix
  #     comes from service.namespace, which the OTel Operator sets when it
  #     injects an SDK. Argo brings its own SDK, so nothing sets it.
  #
  # Retry: the OTLP export interval means the first sample can lag.
  local ctrl_resp="empty"
  for attempt in $(seq 1 12); do
    ctrl_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
      --data-urlencode 'query=is_leader{job="workflows-controller"}' 2>/dev/null)
    case "$ctrl_resp" in *'"metric"'*) break ;; *) ctrl_resp="empty" ;; esac
    sleep 10
  done
  assert_contains "Mimir has Argo controller metrics (job=workflows-controller)" \
    '"metric"' "$ctrl_resp"

  # A workflow-specific metric, not just a liveness gauge. This one moves when
  # workflows actually run, so it proves the controller is reporting on the work
  # rather than merely being up.
  local wf_resp="empty"
  for attempt in $(seq 1 6); do
    wf_resp=$(curl -s -u "admin:${GRAFANA_PW}" -G \
      "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
      --data-urlencode 'query=count_total{job="workflows-controller"}' 2>/dev/null)
    case "$wf_resp" in *'"metric"'*) break ;; *) wf_resp="empty" ;; esac
    sleep 10
  done
  assert_contains "Mimir has the controller's workflow phase counter" '"metric"' "$wf_resp"

  # The RED aggregate contains ONLY demo services.
  #
  # span_metrics turns every span the Collector receives into RED metrics, so
  # any new span source becomes its own `job` group and lands in the alerting
  # path. The recording rules are scoped to job=~"demo/.*" to stop that. Assert
  # the outcome rather than the absence of one particular job, so this keeps
  # working as more non-app emitters are added.
  #
  # Since Step 9b this check has teeth. On v4.0.8 Argo emitted no spans at all,
  # so there was no second source to exclude and the check could only pass
  # vacuously. On v4.1.0-rc1 both `workflows-controller` and `argoexec` show up
  # as job groups in the raw span metrics, so the filter is now doing real work.
  local red_jobs
  red_jobs=$(curl -s -u "admin:${GRAFANA_PW}" -G \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
    --data-urlencode 'query=count by (job) (job:span_requests:rate5m)' 2>/dev/null \
    | tr ',' '\n' | grep -o '"job":"[^"]*"' | sed 's/.*://' | tr -d '"' | sort -u)
  local red_foreign
  red_foreign=$(printf '%s\n' "$red_jobs" | grep -v '^demo/' | grep -v '^$' | tr '\n' ' ')
  assert_eq "the RED aggregate holds only demo/ jobs" "" "${red_foreign% }"

  # Tracing is NOT checked here. Step 9a ran on v4.0.8, which has no tracing
  # code at all, so this function asserted its absence as an upgrade tripwire.
  # Step 9b pinned the images to v4.1.0-rc1 and the tripwire fired as designed.
  # All tracing assertions now live in verify_step9b, which keeps 9a about what
  # 9a delivered: batch metrics, and keeping batch out of the app RED aggregate.
}

verify_step9b() {
  echo "Step 9b - Argo Workflows tracing (v4.1.0-rc1):"

  # The RC pin. Deliberate, and the one pre-release image in the repo, so assert
  # it rather than trusting that the values file still says what it said.
  local img
  img=$($KUBECTL -n argo get deploy argo-workflows-workflow-controller \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
  assert_eq "controller runs the pinned RC image" \
    "quay.io/argoproj/workflow-controller:v4.1.0-rc1" "$img"

  # The executor image is not a container spec, it is a controller flag.
  local execimg
  execimg=$($KUBECTL -n argo get deploy argo-workflows-workflow-controller \
    -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null)
  assert_contains "controller hands argoexec the same RC tag" \
    "quay.io/argoproj/argoexec:v4.1.0-rc1" "$execimg"

  # Run one workflow and follow its trace. Same generateName pattern as 9a so
  # repeated runs do not collide.
  $KUBECTL -n argo delete workflow -l verify=step9b --ignore-not-found >/dev/null 2>&1
  local wf
  wf=$($KUBECTL -n argo create -o jsonpath='{.metadata.name}' -f - <<'EOF' 2>/dev/null
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata:
  generateName: verify-step9b-
  namespace: argo
  labels:
    verify: step9b
spec:
  workflowTemplateRef:
    name: batch-demo
EOF
)
  if [ -n "${wf:-}" ]; then pass "submitted a workflow from batch-demo ($wf)"; else fail "submitted a workflow from batch-demo"; fi

  local phase="unknown"
  if [ -n "${wf:-}" ]; then
    for attempt in $(seq 1 40); do
      phase=$($KUBECTL -n argo get workflow "$wf" -o jsonpath='{.status.phase}' 2>/dev/null)
      case "$phase" in Succeeded|Failed|Error) break ;; esac
      sleep 6
    done
  fi
  assert_eq "the workflow reaches Succeeded" "Succeeded" "$phase"

  # W3C context reaches the pod. This is the check that was asserted ABSENT in
  # 9a. Argo writes it with its own carrier, which uppercases the key, so the
  # variable is TRACEPARENT and not `traceparent`.
  #
  # It lands on every container, including `main`. That matters: `main` is the
  # user's code, so the context is available to a workload that wants to join.
  local tp=""
  if [ -n "${wf:-}" ]; then
    tp=$($KUBECTL -n argo get pods -l "workflows.argoproj.io/workflow=$wf" \
      -o jsonpath='{.items[0].spec.containers[?(@.name=="main")].env[?(@.name=="TRACEPARENT")].value}' 2>/dev/null)
  fi
  assert_contains "TRACEPARENT reaches the main container" "00-" "${tp:-}"

  # Pull the trace id out of the W3C header: version-traceid-spanid-flags.
  local traceid="" parentspan=""
  if [ -n "${tp:-}" ]; then
    traceid=$(printf '%s' "$tp" | cut -d- -f2)
    parentspan=$(printf '%s' "$tp" | cut -d- -f3)
  fi
  assert_eq "the trace id is 32 hex chars" "32" "$(printf '%s' "$traceid" | wc -c | tr -d ' ')"

  # The trace itself. Tempo needs a moment after the workflow ends, because the
  # controller's span processor batches.
  local trace="{}"
  for attempt in $(seq 1 12); do
    trace=$(curl -s -u "admin:${GRAFANA_PW}" \
      "${GRAFANA_URL}/api/datasources/proxy/uid/tempo/api/traces/${traceid}" 2>/dev/null)
    case "$trace" in *'"spans"'*) break ;; *) trace="{}" ;; esac
    sleep 10
  done
  assert_contains "the workflow's trace is in Tempo" '"spans"' "$trace"

  # Both sides of the pod boundary are in ONE trace. The controller emits
  # `workflow` / `node` / `createWorkflowPod`; argoexec emits its per-pod spans
  # from inside the workflow pod and they hang under createWorkflowPod. So Argo
  # already propagates context across the boundary on its own.
  assert_contains "controller spans are in the trace" '"workflows-controller"' "$trace"
  assert_contains "argoexec spans join the same trace" '"argoexec"' "$trace"

  # The context handed to the workload is anchored to a REAL span, not a phantom.
  #
  # An earlier draft of this step asserted the opposite, on the strength of one
  # pre-push smoke run, and the first live run disproved it. TRACEPARENT points
  # at the controller's `createWorkflowPod` span, which is emitted and which
  # already parents argoexec's runInitContainer and runWaitContainer. So a
  # workload that extracts the context becomes a well-formed sibling of those
  # two. Nothing dangles.
  #
  # This is asserted because it is the precondition for Step 9c: joining is only
  # worth building if the parent it joins to actually exists.
  #
  # Parsed rather than grepped, on purpose. A substring match cannot tell an
  # EMITTED span id from one merely referenced as some other span's parent, and
  # those are exactly the two cases this check exists to separate. Tempo returns
  # ids base64-encoded, not hex, which is the detail that produced the wrong
  # conclusion in the first place.
  local parent_name=""
  if [ -n "${parentspan:-}" ]; then
    parent_name=$(printf '%s' "$trace" | python3 -c '
import base64, binascii, json, sys
want = base64.b64encode(binascii.unhexlify(sys.argv[1])).decode()
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for b in doc.get("batches", []):
    for ss in b.get("scopeSpans", []):
        for s in ss.get("spans", []):
            if s.get("spanId") == want:
                print(s.get("name", "?"))
                sys.exit(0)
' "$parentspan" 2>/dev/null)
  fi
  assert_eq "TRACEPARENT points at an emitted createWorkflowPod span" \
    "createWorkflowPod" "${parent_name:-<not emitted>}"

  # THE REAL GAP, asserted rather than assumed, same tripwire habit as 9a.
  #
  # `runMainContainer` is in rc1's traces_list.go and is never emitted, for a
  # `container:` template or a `script:` one. So the trace covers everything
  # around the user's code and nothing standing for the code itself.
  #
  # Closing that is Step 9c. When it is closed this assertion fails on purpose,
  # which is the signal that a span for the workload now exists.
  assert_not_contains "no span stands for the user's own code (9c closes this)" \
    '"runMainContainer"' "$trace"

  # The other half of the 9c problem: the user's container is told WHERE it sits
  # in the trace but not WHERE TO SEND spans. executor.env reaches argoexec's
  # init and wait containers only, never `main`.
  local mainep=""
  if [ -n "${wf:-}" ]; then
    mainep=$($KUBECTL -n argo get pods -l "workflows.argoproj.io/workflow=$wf" \
      -o jsonpath='{.items[0].spec.containers[?(@.name=="main")].env[?(@.name=="OTEL_EXPORTER_OTLP_ENDPOINT")].value}' 2>/dev/null)
  fi
  assert_eq "main gets no OTLP endpoint (9c must supply one)" "" "${mainep:-}"

  # Argo's spans must not reach the app RED aggregate. verify_step9a asserts the
  # aggregate itself; this asserts the precondition that makes that check real,
  # namely that Argo is now a genuine second span source.
  local jobs
  jobs=$(curl -s -u "admin:${GRAFANA_PW}" -G \
    "${GRAFANA_URL}/api/datasources/proxy/uid/mimir/api/v1/query" \
    --data-urlencode 'query=count by (job) (traces_span_metrics_calls_total)' 2>/dev/null)
  assert_contains "span metrics see argoexec as its own job" '"argoexec"' "$jobs"
}

case "${1:-all}" in
  step0)  verify_step0 ;;
  step1)  verify_step1 ;;
  step2a) verify_step2a ;;
  step2b) verify_step2b ;;
  step2c) verify_step2c ;;
  step2d) verify_step2d ;;
  step2e) verify_step2e ;;
  step3)  verify_step3 ;;
  step4a) verify_step4a ;;
  step4b) verify_step4b ;;
  step5a) verify_step5a ;;
  step5b) verify_step5b ;;
  step5c) verify_step5c ;;
  step5d) verify_step5d ;;
  step6a) verify_step6a ;;
  step6b) verify_step6b ;;
  step7)  verify_step7 ;;
  step8)  verify_step8 ;;
  step9a) verify_step9a ;;
  step9b) verify_step9b ;;
  injection) verify_injection ;;
  all)    verify_step0; echo; verify_step1; echo; verify_step2a; echo; verify_step2b; echo; \
          verify_step2c; echo; verify_step2d; echo; verify_step2e; echo; verify_step3; echo; \
          verify_step4a; echo; verify_step4b; echo; \
          verify_step5a; echo; verify_step5b; echo; verify_step5c; echo; verify_step5d; echo; \
          verify_step6a; echo; verify_step6b; echo; verify_step7; echo; verify_step8; echo; \
          verify_step9a; echo; verify_step9b; echo; verify_injection ;;
  *) echo "usage: $0 [step0|step1|step2a|step2b|step2c|step2d|step2e|step3|step4a|step4b|step5a|step5b|step5c|step5d|step6a|step6b|step7|step8|step9a|step9b|injection|all]" >&2; exit 2 ;;
esac

echo
if [ "$FAILED" -eq 0 ]; then
  echo "OK: all checks passed."
  exit 0
else
  echo "FAILED: ${FAILED} check(s) failed."
  exit 1
fi
