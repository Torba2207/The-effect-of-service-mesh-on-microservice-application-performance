#!/usr/bin/env bash
# Unified Phase A orchestrator — isolated per-endpoint testing, one scenario per invocation.
#
# Runs against whatever configuration is currently deployed. -c/-m/-t only LABEL the rows
# that are written; a preflight check refuses to start when -m disagrees with the data plane
# actually deployed in thesis-test, so a mesh run can never be filed as baseline.
#
# Usage: ./run_phaseA_Core.sh -s <service> [options]
#
#   -s SERVICE   S1:     digital | fibonacci | integration | permutation | video | ai
#                S2-int: differential   (differential → integration, meshed→meshed)
#                S2-ext: permutation_ai | digital_ai   (chains to the external AI host)  (required)
#   -m MESH      baseline | istio | linkerd | consul                            (default: baseline)
#   -t MTLS      on | off for istio/linkerd, on for consul (mTLS cannot be switched off there),
#                na for baseline                                                (required with -m)
#   -c LABEL     configuration label; CONFIG="<LABEL>_<service>_<S1|S2int|S2ext>" is written to
#                the config column, run_id and the time-series filename.
#                (default: baseline, or <mesh>_mtls / <mesh>_nomtls — same labels as Phase B)
#   -N N         fibonacci work-unit size n                                     (default: 20000)
#   -R "L M H"   req/s for the low, med and high levels, for every service. Defaults:
#                permutation "100 200 300", fibonacci "40 80 120", integration and
#                differential "200 400 800", digital "50 100 150", video "6 12 18",
#                ai / permutation_ai / digital_ai "3 6 12"
#   -u URL       full ingress base URL; required for istio and consul, whose gateway NodePort is
#                dynamic (consul: the API Gateway, `make consul` prints it)
#   -n NODE_IP   worker node behind the default URL http://<node>:30080         (default: 10.29.20.113)
#   -l "LEVELS"  space-separated load levels                                    (default: "low med high")
#   -r REPS      repetitions per level                                          (default: 10)
#   -P PRIME     one-off priming before the first run, discarded; 0 disables    (default: 120s)
#   -W WARMUP    warm-up duration before every run, discarded                   (default: 30s)
#   -S STEADY    steady (measured) duration                                     (default: 120s)
#   -C SECONDS   cooldown between runs                                          (default: 30)
#
# Examples:
#   ./run_phaseA_Core.sh -s fibonacci                            # -> baseline_fibonacci_S1, n=20000
#   ./run_phaseA_Core.sh -s fibonacci -N 30000 -r 1 -l high      # calibration run at another n
#   ./run_phaseA_Core.sh -s video -m linkerd -t on               # -> linkerd_mtls_video_S1
#   GWPORT=$(kubectl --context projekt-badawchy-cluster -n istio-system get svc istio-ingressgateway \
#     -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}')
#   ./run_phaseA_Core.sh -s integration -m istio -t off -u http://10.29.20.113:$GWPORT
#                                                                # -> istio_nomtls_integration_S1
#   ./run_phaseA_Core.sh -s ai                                   # -> baseline_ai_S1 at 3/6/12 req/s
#   ./run_phaseA_Core.sh -s permutation_ai -m linkerd -t on      # -> linkerd_mtls_permutation_S2ext
#   ./run_phaseA_Core.sh -s digital_ai -R "2 4 8"                # -> baseline_digital_filters_S2ext
#   ./run_phaseA_Core.sh -s differential -m istio -t on -u http://10.29.20.113:$GWPORT
#                                                                # -> istio_mtls_differential_S2int
#   CPORT=$(kubectl --context projekt-badawchy-cluster -n thesis-test get svc api-gateway \
#     -o jsonpath='{.spec.ports[?(@.port==8080)].nodePort}')
#   ./run_phaseA_Core.sh -s video -m consul -t on -u http://10.29.20.113:$CPORT
#                                                                # -> consul_mtls_video_S1
#   (-s ai under consul needs the AI host in the mesh: make consul AI_MESH=1; the API Gateway
#    has a /api/Ai route only then)
#
# Results go to <ServiceDir>/results/: master.csv for S1, master_<tag>.csv for any other scenario
# (master_S2int.csv, master_S2ext.csv), so two scenarios of one service never share a CSV.

set -euo pipefail

# --- Lock Execution Directory ---
# Ensures the script runs strictly from the directory it is written in.
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

# --- Fixed Environment Paths ---
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
COMMON="$HERE/../common"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"

# --- Default Parameters ---
SERVICE_NAME=""
NODE_IP="10.29.20.113"
URL=""
LEVELS="low med high"
REPS=10
PRIME="120s"
WARMUP="30s"
STEADY="120s"
COOLDOWN=30

MESH="baseline"
MTLS=""
CONFIG_LABEL=""
FIB_N=20000
RATES_OVERRIDE=""

LG_IP="10.29.20.130"
LG_DIR="/root/thesis-tests/phaseA"
CTX="projekt-badawchy-cluster"
PROM_SVC="cluster-monitor-kube-prome-prometheus"
PROM_LOCAL="http://localhost:9090"
LOADGEN_DIR="$(cd "$HERE/.." && pwd)"
source "$COMMON/lg_local.sh"

# --- Parse Arguments ---
# TODO: validate -l, -r, -W, -S, -C, -n and -u before any SSH, like -m/-t/-c/-N/-R below.
#   Today they pass through unchecked, and because every k6 call ends in `|| true` (and the
#   warm-up's output goes to /dev/null) a bad value fails silently instead of stopping the run:
#   -l "low hihg"  k6 rejects the config ("iteration rate isn't specified"); each run still writes
#                  idle-cluster resource rows labelled level=hihg and no latency rows.
#   -S 120         k6 reads a bare number as milliseconds -> rejected ("at least 1s"), every run empty.
#   -S 5000        read as 5 s and ACCEPTED -> a 5 s window instead of 120 s, with no error at all.
#   -W 30          warm-up rejected (30 ms) but its output is discarded -> runs measured with no warm-up.
#   -r abc / -r 0  `seq` yields nothing -> zero runs, yet the script still prints DONE.
#   -C abc         `sleep` fails under set -e -> aborts after the first measured run, before its metrics.
#   -n bad IP      wrong default URL -> now caught: the preflight smoke request must get HTTP 200.
#   Planned checks: levels only low|med|high without duplicates; REPS integer >= 1; WARMUP/STEADY a
#   k6 duration WITH a unit and >= 1s; COOLDOWN integer >= 0; NODE_IP IPv4; URL starts http(s)://.
while getopts "s:m:t:c:N:R:u:n:l:r:P:W:S:C:" opt; do
  case "$opt" in
    s) SERVICE_NAME="$OPTARG" ;;
    m) MESH="$OPTARG" ;;
    t) MTLS="$OPTARG" ;;
    c) CONFIG_LABEL="$OPTARG" ;;
    N) FIB_N="$OPTARG" ;;
    R) RATES_OVERRIDE="$OPTARG" ;;
    u) URL="$OPTARG" ;;
    n) NODE_IP="$OPTARG" ;;
    l) LEVELS="$OPTARG" ;;
    r) REPS="$OPTARG" ;;
    P) PRIME="$OPTARG" ;;
    W) WARMUP="$OPTARG" ;;
    S) STEADY="$OPTARG" ;;
    C) COOLDOWN="$OPTARG" ;;
    *) echo "Invalid parameter"; exit 2 ;;
  esac
done

if [ -z "$SERVICE_NAME" ]; then
  echo "ERROR: You must provide a service name using -s"
  exit 1
fi

# --- Validate the labelling flags before anything runs ---
case "$MESH" in
  baseline|istio|linkerd|consul) ;;
  *) echo "ERROR: -m must be baseline, istio, linkerd or consul (collect_metrics.py accepts no other value)"; exit 1 ;;
esac

if [ "$MESH" = "baseline" ]; then
  MTLS="${MTLS:-na}"
  [ "$MTLS" = "na" ] || { echo "ERROR: -m baseline takes -t na (there is no mesh to encrypt)"; exit 1; }
else
  [ -n "$MTLS" ] || { [ "$MESH" = consul ] && echo "ERROR: -m consul requires -t on" || echo "ERROR: -m $MESH requires -t on|off"; exit 1; }
  case "$MTLS" in
    on|off) ;;
    *) echo "ERROR: -t must be on or off for -m $MESH"; exit 1 ;;
  esac
  # C-S only: Consul has no mTLS switch and no C-P variant is defined (docs/test-scenario.typ).
  [ "$MESH" != consul ] || [ "$MTLS" = on ] || { echo "ERROR: -m consul takes -t on only (mTLS is always on in Consul)"; exit 1; }
fi

LABEL_GIVEN=0; [ -n "$CONFIG_LABEL" ] && LABEL_GIVEN=1
if [ -z "$CONFIG_LABEL" ]; then
  if [ "$MESH" = "baseline" ]; then
    CONFIG_LABEL="baseline"
  elif [ "$MTLS" = "on" ]; then
    CONFIG_LABEL="${MESH}_mtls"
  else
    CONFIG_LABEL="${MESH}_nomtls"
  fi
fi
[[ "$CONFIG_LABEL" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "ERROR: -c may contain letters, digits, '_' and '-' only (it becomes part of run_id and a filename)"; exit 1; }

[[ "$FIB_N" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: -N must be a positive integer"; exit 1; }
[[ "$PRIME" =~ ^(0|[1-9][0-9]*(s|m))$ ]] || { echo "ERROR: -P must be 0 or a k6 duration in s or m (e.g. 120s, 2m)"; exit 1; }

if [ "$MESH" = "istio" ] && [ -z "$URL" ]; then
  echo "ERROR: -m istio requires -u; the Envoy gateway NodePort changes on every install. Resolve it with:"
  echo "  kubectl --context $CTX -n istio-system get svc istio-ingressgateway -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}'"
  exit 1
fi
if [ "$MESH" = "consul" ] && [ -z "$URL" ]; then
  echo "ERROR: -m consul requires -u; the API Gateway NodePort changes on every install. Resolve it with:"
  echo "  kubectl --context $CTX -n thesis-test get svc api-gateway -o jsonpath='{.spec.ports[?(@.port==8080)].nodePort}'"
  exit 1
fi

# Set default URL before sourcing, as PREFLIGHT_CMD depends on it.
[ -z "$URL" ] && URL="http://${NODE_IP}:30080"

# --- 1. Load Datafile ---
if ! source "$HERE/phaseA_Data.sh" "$SERVICE_NAME"; then
  exit 1
fi

# AI scenarios: is the AI host an external dependency or a mesh member (make ... AI_MESH=1)?
# In mesh mode the default label gets the _aimesh suffix, and an explicit -c must carry it.
AI_MODE=""; AI_EP=""
if [ "$USES_AI" = "true" ]; then
  source "$COMMON/ai_state.sh"
  ai_state
  [ "$AI_MODE" = mesh ] && [ "$LABEL_GIVEN" = 0 ] && CONFIG_LABEL="${CONFIG_LABEL}${AI_MESH_SUFFIX}"
  ai_label_check "$CONFIG_LABEL"
  # The Consul API Gateway routes only to catalog services: /api/Ai exists only with the AI host
  # in the mesh (ai-service-mesh-consul.yaml). S2-ext chains go through the pods' sidecars instead.
  if [ "$MESH" = consul ] && [ "$AI_MODE" != mesh ] && [ "$SERVICE_NAME" = ai ]; then
    echo "ERROR: -s ai under consul needs the AI host in the mesh (make consul AI_MESH=1): without it the API Gateway has no /api/Ai route"; exit 1
  fi
fi

# The run label: written to the config column, to run_id and to the time-series filename.
CONFIG="${CONFIG_LABEL}_${SERVICE_SLUG}_${SCENARIO_TAG}"

# Per-level arrival rates, for the services whose k6 script reads RATE_LOW/MED/HIGH.
RATES=""
if [ -n "$RATES_OVERRIDE" ]; then
  [ -n "$DEFAULT_RATES" ] || { echo "ERROR: -R is not supported for -s $SERVICE_NAME (its rates are fixed in $JS_FILE)"; exit 1; }
  RATES="$RATES_OVERRIDE"
else
  RATES="$DEFAULT_RATES"
fi
if [ -n "$RATES" ]; then
  read -r RATE_LOW RATE_MED RATE_HIGH RATE_EXTRA <<< "$RATES"
  for r in "${RATE_LOW:-}" "${RATE_MED:-}" "${RATE_HIGH:-}"; do
    [[ "$r" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: -R needs three positive integers \"LOW MED HIGH\" (got \"$RATES\")"; exit 1; }
  done
  [ -z "${RATE_EXTRA:-}" ] || { echo "ERROR: -R needs exactly three values \"LOW MED HIGH\" (got \"$RATES\")"; exit 1; }
  K6_EXTRA_ENV="$K6_EXTRA_ENV RATE_LOW=$RATE_LOW RATE_MED=$RATE_MED RATE_HIGH=$RATE_HIGH"
fi

# --- 2. Fail-Fast Local Validation ---
echo "[check] Validating local dependencies..."
if [ ! -d "$HERE/$SERVICE_DIR" ]; then
  echo "ERROR: Service directory missing at $HERE/$SERVICE_DIR"
  exit 1
fi

RESULTS="$RESULTS_ROOT/phaseA/$SERVICE_DIR/results"; mkdir -p "$RESULTS"
if [ "$SCENARIO_TAG" = "S1" ]; then
  CSV="$RESULTS/master.csv"
else
  CSV="$RESULTS/master_${SCENARIO_TAG}.csv"
fi

if [ ! -f "$HERE/$SERVICE_DIR/$JS_FILE" ]; then
  echo "ERROR: K6 script missing at $HERE/$SERVICE_DIR/$JS_FILE"
  exit 1
fi

if [ "$HAS_ASSETS" == "true" ]; then
  if [ ! -f "$COMMON/assets/$ASSET_FILE" ]; then
    echo "ERROR: Required asset missing at $COMMON/assets/$ASSET_FILE"
    exit 1
  fi
fi

echo "============================================================"
echo " [Phase A] Starting unified test :: $CONFIG"
echo " Mesh: $MESH | mTLS: $MTLS"
[ -n "$AI_MODE" ] && echo " AI host: $AI_MODE ($AI_EP)"
echo " Target URL: $URL"
echo " Service Dir: $SERVICE_DIR | Script: $JS_FILE"
[ "$SERVICE_NAME" = "fibonacci" ] && echo " Fibonacci work unit: n = $FIB_N"
[ -n "$RATES" ] && echo " Rates (low/med/high): $RATE_LOW / $RATE_MED / $RATE_HIGH req/s"
echo " Results: $CSV"
[ "$LG_LOCAL" = 1 ] && echo " Runner: on lg (k6 local)" || echo " Runner: workstation (k6 on lg over SSH)"
echo "------------------------------------------------------------"
echo " Load Levels: [$LEVELS] | Repetitions:$REPS"
echo " Priming: $PRIME (once) | Warmup: $WARMUP | Measurement: $STEADY | Cooldown:${COOLDOWN}s"
echo "============================================================"

# --- 3. SSH Setup & Preflight ---
# The SSH key is only needed to drive lg from a workstation.
if [ "$LG_LOCAL" != 1 ]; then
SSH_KEY="${SSH_PRIVATE_KEY:-}"
normalize_ssh_key_path() {
  local p="$1"
  if command -v wslpath >/dev/null 2>&1; then
    wslpath -u "$p" 2>/dev/null && return 0 || true
  fi
  if [[ "$p" =~ ^[A-Za-z]:[\\/] ]]; then
    python3 - "$p" <<'PY'
import re, sys
m = re.match(r'^([A-Za-z]):[\\/](.*)$', sys.argv[1])
if m: print(f"/mnt/{m.group(1).lower()}/{m.group(2).replace(chr(92), '/')}")
else: print(sys.argv[1])
PY
  else
    printf '%s\n' "$p"
  fi
}

if [ -z "$SSH_KEY" ]; then
  [ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found and \$SSH_PRIVATE_KEY unset"; exit 1; }
  SSH_KEY="$(sed -n 's/^SSH_PRIVATE_KEY=//p' "$ENV_FILE" | head -1 | sed 's/^['\''"]//;s/['\''"]$//')"
fi
[ -n "$SSH_KEY" ] && SSH_KEY="$(normalize_ssh_key_path "$SSH_KEY")"
[ -n "$SSH_KEY" ] && [ -f "$SSH_KEY" ] || { echo "ERROR: SSH key not found"; exit 1; }

SSH_KEY_TMP="/tmp/phaseA_ssh_key.$$"
cp "$SSH_KEY" "$SSH_KEY_TMP" 2>/dev/null || { echo "ERROR: could not copy SSH key"; exit 1; }
chmod 600 "$SSH_KEY_TMP"
SSH_KEY="$SSH_KEY_TMP"
SSH_OPTS="-o StrictHostKeyChecking=no -o BatchMode=yes -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8"
KEY_OPTS="-i $SSH_KEY $SSH_OPTS"
fi

cleanup() {
  kill "${PF_PID:-}" 2>/dev/null || true
  rm -f "${SSH_KEY_TMP:-}"
}
trap cleanup EXIT

echo "[preflight] k6 on lg..."
lg_sh 'command -v k6 >/dev/null' || { echo "k6 missing on lg"; exit 1; }
echo "[preflight] kube context..."
kubectl --context "$CTX" get ns thesis-test >/dev/null || { echo "kube context unreachable"; exit 1; }

# The deployed data plane must match -m, otherwise the run would be filed under the wrong
# configuration and collect_metrics.py would look for a sidecar that is not there.
echo "[preflight] deployed data plane vs -m $MESH ..."
PODC=" $(kubectl --context "$CTX" -n thesis-test get pods \
  -o jsonpath='{.items[*].spec.containers[*].name} {.items[*].spec.initContainers[*].name}' 2>/dev/null) "
case "$MESH" in
  baseline)
    if [[ "$PODC" == *" istio-proxy "* || "$PODC" == *" linkerd-proxy "* || "$PODC" == *" consul-dataplane "* ]]; then
      echo "ERROR: -m baseline, but thesis-test pods carry a mesh sidecar. Pass the real -m/-t."; exit 1
    fi ;;
  istio)
    [[ "$PODC" == *" istio-proxy "* ]] || { echo "ERROR: -m istio, but no istio-proxy sidecar in thesis-test."; exit 1; } ;;
  linkerd)
    [[ "$PODC" == *" linkerd-proxy "* ]] || { echo "ERROR: -m linkerd, but no linkerd-proxy sidecar in thesis-test."; exit 1; } ;;
  consul)
    [[ "$PODC" == *" consul-dataplane "* ]] || { echo "ERROR: -m consul, but no consul-dataplane sidecar in thesis-test."; exit 1; } ;;
esac

# Show which host the cluster forwards /api/Ai to, so a run never silently hits a stale AI host.
if [ "$USES_AI" = "true" ]; then
  [ -n "$AI_EP" ] || { echo "ERROR: thesis-test/ai-service has no AI host ($AI_MODE mode); external: apply deployments/k8s/ai-service/ai-service-external.yaml, mesh: re-run make <target> AI_MESH=1"; exit 1; }
  echo "[preflight] cluster AI endpoint: $AI_EP ($AI_MODE)"
fi

echo "[preflight] target URL..."
# The smoke request must answer 200 within 30 s, retried every 3 s. Right after `make baseline`
# nginx can still be reloading the ingress and answer 404 for a few seconds; anything that does
# not recover in 30 s (wrong -u/-n, route missing, service down) stops the run here instead of
# filling the CSV with failed requests.
preflight_smoke() {
  local out deadline=$((SECONDS + 30))
  while :; do
    out="$(eval "$PREFLIGHT_CMD" 2>&1)" || true
    echo "$out"
    case "$out" in *"http=200"*) return 0 ;; esac
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 3
  done
}
preflight_smoke || { echo "ERROR: the smoke request got no HTTP 200 within 30 s (last answer above); check the deployment and -u/-n"; exit 1; }

# --- 4. Sync Files ---
echo "[sync] copying $JS_FILE to lg:$LG_DIR ..."
lg_sh "mkdir -p $LG_DIR/assets"
lg_put "$LG_DIR" "$HERE/$SERVICE_DIR/$JS_FILE"

if [ "$HAS_ASSETS" == "true" ]; then
  echo "[sync] copying asset $ASSET_FILE to lg:$LG_DIR/assets/ ..."
  lg_put "$LG_DIR/assets" "$COMMON/assets/$ASSET_FILE"
fi

# --- 5. Prometheus Setup ---
start_pf() {
  kubectl --context "$CTX" -n monitoring port-forward "svc/$PROM_SVC" 9090:9090 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 4
}
ensure_pf() {
  if ! curl -s -m 4 -o /dev/null "$PROM_LOCAL/-/ready"; then
    echo "[prom] port-forward down, restarting..."
    kill "${PF_PID:-}" 2>/dev/null || true; start_pf
  fi
}
start_pf
ensure_pf

# --- 6. Execution Loop ---
# K6_EXTRA_ENV is already expanded locally, so values such as FIB_N travel as literals.
K6_ENV="BASE_URL=$URL $K6_EXTRA_ENV"

run_one() {
  local level="$1" rep="$2"
  local run_id="${CONFIG}_${level}_r${rep}"
  echo "---- $run_id ----"

  # warm-up (discarded)
  lg_sh \
    "cd $LG_DIR && $K6_ENV LEVEL=$level DURATION=$WARMUP K6_SUMMARY_OUT=/tmp/warm.json k6 run --quiet $JS_FILE" \
    >/dev/null 2>&1 || true

  # steady (measured)
  local start end
  start=$(date -u +%s)
  lg_sh \
    "cd $LG_DIR && $K6_ENV LEVEL=$level DURATION=$STEADY K6_SUMMARY_OUT=/tmp/${run_id}.json k6 run --quiet $JS_FILE" \
    > "$RESULTS/k6_${run_id}.log" 2>&1 || true
  end=$(date -u +%s)

  # retrieve per-scenario summary
  lg_sh "cat /tmp/${run_id}.json" > "$RESULTS/k6_${run_id}.json" 2>/dev/null || echo '{"scenarios":{}}' > "$RESULTS/k6_${run_id}.json"

  sleep "$COOLDOWN"
  ensure_pf

  python3 "$COMMON/collect_metrics.py" \
    --prom "$PROM_LOCAL" --config "$CONFIG" --mesh "$MESH" --mtls "$MTLS" \
    --level "$level" --rep "$rep" --run-id "$run_id" \
    --start "$start" --end "$end" --summary "$RESULTS/k6_${run_id}.json" --csv "$CSV" \
    ${AI_MODE:+--ai-mode "$AI_MODE"}

  # Extract this run's CPU/RAM time-series while it is still in Prometheus (1h tmpfs retention).
  python3 "$COMMON/extract_timeseries.py" --prom "$PROM_LOCAL" --master "$CSV" \
    --run-id "$run_id" --append --out "$RESULTS/timeseries_${CONFIG}.csv" --step 10 >/dev/null 2>&1 || true
}

# One-off priming at the first level, before the first run's own warm-up. Right after a deploy the
# pods are cold, and the 30 s warm-up was not enough: on 28-30.11 every first run (low r1) had
# requests of 60-900 ms, p99 up to 18x the other reps, and baseline fibonacci missed 2.4 % of its
# requests. Later runs (and r1 of med/high) were clean, so this is needed once per invocation.
if [ "$PRIME" != 0 ]; then
  read -r PRIME_LEVEL _ <<< "$LEVELS"
  echo "---- priming: $PRIME at $PRIME_LEVEL (discarded) ----"
  lg_sh \
    "cd $LG_DIR && $K6_ENV LEVEL=$PRIME_LEVEL DURATION=$PRIME K6_SUMMARY_OUT=/tmp/prime.json k6 run --quiet $JS_FILE" \
    >/dev/null 2>&1 || true
fi

for level in $LEVELS; do
  for rep in $(seq 1 "$REPS"); do
    run_one "$level" "$rep"
  done
done

echo "============================================================"
echo " DONE: $CONFIG -> $CSV  (+ timeseries_${CONFIG}.csv next to it)"
echo "============================================================"
