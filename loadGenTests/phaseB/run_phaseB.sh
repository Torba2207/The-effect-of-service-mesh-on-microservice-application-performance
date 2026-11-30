#!/usr/bin/env bash
# Phase B orchestrator — runs the aggregate full-system load for ONE configuration.
# Runs from the workstation: drives k6 on the load generator (lg), pulls CPU/RAM
# from Prometheus (via port-forward), and appends rows to results/master.csv.
#
# The active configuration must already be deployed before calling this (deployments/:
# make baseline | linkerd | linkerd-nomtls | istio-mtls | istio-nomtls | consul).
# One invocation = 3 levels x N reps. Every run drives all nine scenarios, AI included.
#
# Usage:
#   ./run_phaseB.sh -c <label> -m <baseline|istio|linkerd|consul> -t <mtls> [opts]
# Example:
#   ./run_phaseB.sh -c linkerd_mtls -m linkerd -t on
#   ./run_phaseB.sh -c baseline -m baseline -t na -u http://10.29.20.113:30080
#   CPORT=$(kubectl --context projekt-badawchy-cluster -n thesis-test get svc api-gateway \
#     -o jsonpath='{.spec.ports[?(@.port==8080)].nodePort}')
#   ./run_phaseB.sh -c consul_mtls_aimesh -m consul -t on -u http://10.29.20.113:$CPORT
#     (C-S with AI needs make consul AI_MESH=1: only then has the API Gateway a /api/Ai route)
#
# Options:
#   -c LABEL     config label for the CSV (e.g. linkerd_mtls, istio_nomtls)   [required]
#   -m MESH      baseline | istio | linkerd | consul                          [required]
#   -t MTLS      mTLS state label: on | off (istio, linkerd), on (consul), na (baseline) [required]
#   -u URL       TARGET_URL base (default http://<node>:30080); required for istio and consul,
#                whose gateway NodePort changes on every install
#   -n NODE_IP   worker node IP for NodePort ingress     (default 10.29.20.113)
#   -l "LEVELS"  space-separated levels                  (default "low med high")
#   -r REPS      repetitions per level                   (default 10)
#   -P PRIME     one-off priming before the first run, discarded; 0 disables (default 120s)
#   -W WARMUP    warm-up duration before every run       (default 30s)
#   -S STEADY    steady (measured) duration              (default 120s)
#   -C COOLDOWN  cooldown seconds between runs           (default 30)
#   -N N         Fibonacci work unit n                   (default 20000, same as Phase A)
#   -X           exclude the three AI scenarios - debugging only, NOT a valid Phase B run
#                (AI is included by default at 1/2/3 req/s per scenario)
set -euo pipefail

# --- fixed environment ---
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"

LG_IP="10.29.20.130"
LG_DIR="/root/thesis-tests/phaseB"
CTX="projekt-badawchy-cluster"
PROM_SVC="cluster-monitor-kube-prome-prometheus"
PROM_LOCAL="http://localhost:9090"
LOADGEN_DIR="$(cd "$HERE/.." && pwd)"
source "$HERE/../common/lg_local.sh"

# SSH key (only to drive lg from a workstation): read from $SSH_PRIVATE_KEY if set, else from
# the SSH_PRIVATE_KEY entry in the repo-root .env (override the file with ENV_FILE=/path/to/.env).
if [ "$LG_LOCAL" != 1 ]; then
  ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
  SSH_KEY="${SSH_PRIVATE_KEY:-}"
  if [ -z "$SSH_KEY" ]; then
    [ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found and \$SSH_PRIVATE_KEY unset"; exit 1; }
    SSH_KEY="$(sed -n 's/^SSH_PRIVATE_KEY=//p' "$ENV_FILE" | head -1 | sed 's/^["'\'']//;s/["'\'']$//')"
  fi
  [ -n "$SSH_KEY" ] && [ -f "$SSH_KEY" ] || { echo "ERROR: SSH key not found (SSH_PRIVATE_KEY='$SSH_KEY')"; exit 1; }
  SSH_OPTS="-o StrictHostKeyChecking=no -o BatchMode=yes -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8"
  KEY_OPTS="-i $SSH_KEY $SSH_OPTS"
fi

# --- defaults ---
NODE_IP="10.29.20.113"; URL=""; LEVELS="low med high"; REPS=10
PRIME="120s"; WARMUP="30s"; STEADY="120s"; COOLDOWN=30; INCLUDE_AI="true"; FIB_N=20000
CONFIG=""; MESH=""; MTLS=""

while getopts "c:m:t:u:n:l:r:P:W:S:C:N:X" opt; do
  case "$opt" in
    c) CONFIG="$OPTARG" ;; m) MESH="$OPTARG" ;; t) MTLS="$OPTARG" ;;
    u) URL="$OPTARG" ;; n) NODE_IP="$OPTARG" ;; l) LEVELS="$OPTARG" ;;
    r) REPS="$OPTARG" ;; P) PRIME="$OPTARG" ;; W) WARMUP="$OPTARG" ;; S) STEADY="$OPTARG" ;;
    C) COOLDOWN="$OPTARG" ;; N) FIB_N="$OPTARG" ;; X) INCLUDE_AI="false" ;;
    *) echo "bad option"; exit 2 ;;
  esac
done
[ -z "$CONFIG" ] || [ -z "$MESH" ] || [ -z "$MTLS" ] && { echo "ERROR: -c -m -t are required"; exit 2; }
[[ "$PRIME" =~ ^(0|[1-9][0-9]*(s|m))$ ]] || { echo "ERROR: -P must be 0 or a k6 duration in s or m (e.g. 120s, 2m)"; exit 2; }
case "$MESH:$MTLS" in
  baseline:na|istio:on|istio:off|linkerd:on|linkerd:off|consul:on) ;;
  consul:*) echo "ERROR: -m consul takes -t on only (mTLS is always on in Consul)"; exit 2 ;;
  baseline:*|istio:*|linkerd:*) echo "ERROR: -t must be na for baseline, on|off for a mesh (got -m $MESH -t $MTLS)"; exit 2 ;;
  *) echo "ERROR: -m must be baseline, istio, linkerd or consul (collect_metrics.py accepts no other value)"; exit 2 ;;
esac
if [ -z "$URL" ] && [ "$MESH" = istio ]; then
  echo "ERROR: -m istio requires -u (gateway NodePort: kubectl --context $CTX -n istio-system get svc istio-ingressgateway -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}')"; exit 2
fi
if [ -z "$URL" ] && [ "$MESH" = consul ]; then
  echo "ERROR: -m consul requires -u (API Gateway NodePort: kubectl --context $CTX -n thesis-test get svc api-gateway -o jsonpath='{.spec.ports[?(@.port==8080)].nodePort}')"; exit 2
fi
[ -z "$URL" ] && URL="http://${NODE_IP}:30080"
case "$FIB_N" in ''|*[!0-9]*) echo "ERROR: -N must be a positive integer (got '$FIB_N')"; exit 2 ;; esac
[ "$FIB_N" -ge 1 ] || { echo "ERROR: -N must be >= 1"; exit 2; }

# With AI in the mix, the label must say whether the AI host is in the mesh (common/ai_state.sh).
AI_MODE=""; AI_EP=""
if [ "$INCLUDE_AI" = "true" ]; then
  source "$HERE/../common/ai_state.sh"
  ai_state
  ai_label_check "$CONFIG"
  # The Consul API Gateway routes only to catalog services: ai_generate (/api/Ai) has a route only
  # with the AI host in the mesh (ai-service-mesh-consul.yaml).
  if [ "$MESH" = consul ] && [ "$AI_MODE" != mesh ]; then
    echo "ERROR: Phase B under consul needs the AI host in the mesh (make consul AI_MESH=1): without it the API Gateway has no /api/Ai route for ai_generate"; exit 1
  fi
fi

RESULTS="$RESULTS_ROOT/phaseB/results"; mkdir -p "$RESULTS"
CSV="$RESULTS/master.csv"

echo "============================================================"
echo " Phase B :: config=$CONFIG mesh=$MESH mtls=$MTLS"
echo " URL=$URL  levels=[$LEVELS] reps=$REPS  priming=$PRIME (once) warmup=$WARMUP steady=$STEADY cooldown=${COOLDOWN}s"
echo " AI=$INCLUDE_AI${AI_MODE:+ (host $AI_MODE: $AI_EP)}  fibonacci n=$FIB_N"
echo " Results: $CSV"
[ "$LG_LOCAL" = 1 ] && echo " Runner: on lg (k6 local)" || echo " Runner: workstation (k6 on lg over SSH)"
[ "$INCLUDE_AI" = "true" ] || echo " WARNING: -X given - AI scenarios excluded, this is NOT a valid Phase B run"
echo "============================================================"

# --- preflight ---
echo "[preflight] k6 on lg..."
lg_sh 'command -v k6 >/dev/null' || { echo "k6 missing on lg"; exit 1; }
echo "[preflight] kube context..."
kubectl --context "$CTX" get ns thesis-test >/dev/null || { echo "kube context unreachable"; exit 1; }
# Each smoke request must answer 200 within 30 s, retried every 3 s (nginx can still be reloading
# the ingress right after `make baseline`); anything else stops the run before the first warm-up.
smoke() {   # label, then the curl arguments
  local label="$1" out deadline=$((SECONDS + 30)); shift
  while :; do
    out="$(curl -s -o /dev/null -w '%{http_code}' "$@" 2>/dev/null)" || true
    echo "  $label -> http=$out"
    [ "$out" = 200 ] && return 0
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 3
  done
}
echo "[preflight] target URL..."
smoke ingress -m 8 -X POST "$URL/api/permutation/generate" -H 'Content-Type: application/json' -d '{"set":[1,2,3]}' ||
  { echo "ERROR: the ingress gave no HTTP 200 within 30 s; check the deployment and -u/-n"; exit 1; }
if [ "$INCLUDE_AI" = "true" ]; then
  echo "[preflight] AI host..."
  [ -n "$AI_EP" ] || { echo "ERROR: thesis-test/ai-service has no AI host ($AI_MODE mode); external: kubectl apply -f deployments/k8s/ai-service/ai-service-external.yaml, mesh: re-run make <target> AI_MESH=1"; exit 1; }
  smoke "ai-service ($AI_EP, $AI_MODE) via ingress" -m 10 "$URL/api/Ai/health" ||
    { echo "ERROR: /api/Ai/health gave no HTTP 200 within 30 s; is the AI host up (and in the mesh, if AI_MESH=1)?"; exit 1; }
fi

# --- sync assets + script to lg ---
echo "[sync] copying aggregate.js + assets to lg:$LG_DIR ..."
lg_sh "mkdir -p $LG_DIR/assets"
lg_put "$LG_DIR" "$HERE/aggregate.js"
lg_put "$LG_DIR/assets" "$HERE/../common/assets/filter_input_128.png" "$HERE/../common/assets/sample_360p_1s.mp4"

# --- Prometheus port-forward ---
start_pf() {
  kubectl --context "$CTX" -n monitoring port-forward "svc/$PROM_SVC" 9090:9090 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 4
}
ensure_pf() {  # restart if it died
  if ! curl -s -m 4 -o /dev/null "$PROM_LOCAL/-/ready"; then
    echo "[prom] port-forward down, restarting..."
    kill "$PF_PID" 2>/dev/null || true; start_pf
  fi
}
start_pf
trap 'kill "$PF_PID" 2>/dev/null || true' EXIT
ensure_pf

K6_ENV="BASE_URL=$URL INCLUDE_AI=$INCLUDE_AI FIB_N=$FIB_N IMG_PATH=assets/filter_input_128.png VID_PATH=assets/sample_360p_1s.mp4"

run_one() {
  local level="$1" rep="$2"
  local run_id="${CONFIG}_${level}_r${rep}"
  echo "---- $run_id ----"

  # warm-up (discarded)
  lg_sh \
    "cd $LG_DIR && $K6_ENV LEVEL=$level DURATION=$WARMUP K6_SUMMARY_OUT=/tmp/warm.json k6 run --quiet aggregate.js" \
    >/dev/null 2>&1 || true

  # steady (measured)
  local start end
  start=$(date -u +%s)
  lg_sh \
    "cd $LG_DIR && $K6_ENV LEVEL=$level DURATION=$STEADY K6_SUMMARY_OUT=/tmp/${run_id}.json k6 run --quiet aggregate.js" \
    > "$RESULTS/k6_${run_id}.log" 2>&1 || true
  end=$(date -u +%s)

  # retrieve per-scenario summary
  lg_sh "cat /tmp/${run_id}.json" > "$RESULTS/k6_${run_id}.json" 2>/dev/null || echo '{"scenarios":{}}' > "$RESULTS/k6_${run_id}.json"

  sleep "$COOLDOWN"
  ensure_pf

  python3 "$HERE/../common/collect_metrics.py" \
    --prom "$PROM_LOCAL" --config "$CONFIG" --mesh "$MESH" --mtls "$MTLS" \
    --level "$level" --rep "$rep" --run-id "$run_id" \
    --start "$start" --end "$end" --summary "$RESULTS/k6_${run_id}.json" --csv "$CSV" \
    ${AI_MODE:+--ai-mode "$AI_MODE"}

  # Extract this run's CPU/RAM time-series NOW, while it is still in Prometheus.
  # Prometheus retention here is only 1h (tmpfs), so end-of-campaign extraction would
  # already be too late for the first runs — it must be done per-run.
  python3 "$HERE/../common/extract_timeseries.py" --prom "$PROM_LOCAL" --master "$CSV" \
    --run-id "$run_id" --append --out "$RESULTS/timeseries_${CONFIG}.csv" --step 10 >/dev/null 2>&1 || true
}

# One-off priming at the first level, before the first run's own warm-up: right after a deploy
# the pods are cold and the 30 s warm-up was not enough (Phase A, 28-30.11: every low r1 had
# 60-900 ms requests and p99 up to 18x the other reps). See phaseA/run_phaseA_Core.sh.
if [ "$PRIME" != 0 ]; then
  read -r PRIME_LEVEL _ <<< "$LEVELS"
  echo "---- priming: $PRIME at $PRIME_LEVEL (discarded) ----"
  lg_sh \
    "cd $LG_DIR && $K6_ENV LEVEL=$PRIME_LEVEL DURATION=$PRIME K6_SUMMARY_OUT=/tmp/prime.json k6 run --quiet aggregate.js" \
    >/dev/null 2>&1 || true
fi

for level in $LEVELS; do
  for rep in $(seq 1 "$REPS"); do
    run_one "$level" "$rep"
  done
done

echo "============================================================"
echo " DONE: $CONFIG -> $CSV  (+ results/timeseries_${CONFIG}.csv, extracted per-run)"
echo "============================================================"
