# Phase A — per-endpoint isolation benchmark

Drives **one scenario at a time** against whatever configuration is currently deployed and records
CPU, RAM and latency for it. Isolating a single endpoint attributes mesh overhead to a specific
workload type, which is the core of the study; Phase B (`../phaseB/`) measures all services under
contention instead. The methodology is in `docs/test-scenario.typ` (§3–§9).

One invocation of `run_phaseA_Core.sh` = one scenario × the chosen load levels × repetitions.
With the defaults (3 levels × 10 reps) that is 30 runs, about **1.75 h**.

---

## Files

| File | Runs on | Purpose |
|------|---------|---------|
| `run_phaseA_Core.sh` | workstation or lg | The orchestrator. Validates flags, runs preflight checks, drives k6 on the load generator, pulls Prometheus metrics, writes CSVs. |
| `phaseA_Data.sh` | workstation or lg (sourced) | Per-scenario settings: k6 script, assets, default rates, result label, smoke request. Never run on its own. |
| `<Service>/<name>-test.js` | lg (k6) | One k6 script per scenario. |
| `<Service>/results/` | — | Output of every run (see [Output](#output)). |
| `<Service>/run_phaseA_S1.sh` | workstation only | **Legacy**, baseline-only per-service scripts. Superseded by the Core; kept only because the banked baseline S1 data was produced with them. |
| `../common/collect_metrics.py` | workstation or lg (called by the runner) | Queries Prometheus for the steady window and merges k6 latency into the master CSV. |
| `../common/extract_timeseries.py` | workstation or lg (called by the runner) | Pulls the CPU/RAM curves of one run into the time-series CSV. |
| `../common/assets/` | — | Fixed binary work units (`filter_input_128.png`, `sample_360p_1s.mp4`). |
| `../common/lg_local.sh` | workstation or lg (sourced) | Detects whether the runner is on lg and switches k6 calls and the results directory accordingly ([Running everything on the load generator](#running-everything-on-the-load-generator)). |
| `../common/lg_campaign.sh` | lg | Wraps a runner on lg: checks and pulls the studies branch, runs the campaign, commits and pushes the results. |

---

## Prerequisites

- **VPN connected.** The cluster, the load generator and Prometheus are all reached through it.
- **kubectl context `projekt-badawchy-cluster`** configured on the workstation (see `docs/SETUP_GUIDE.md` §7).
- **SSH key** for `root` on the load generator, given either as
  - the environment variable `SSH_PRIVATE_KEY=/path/to/key`, or
  - a line `SSH_PRIVATE_KEY=/path/to/key` in the repo-root `.env` (use `ENV_FILE=/other/.env` to point elsewhere).

  Windows paths (`C:\...`) are converted for WSL automatically, and the key is copied to a temp file
  with `chmod 600`, so a key on a `/mnt/c` mount works. The temp copy is removed on exit.
- **Locally:** `bash`, `python3`, `curl`, `ssh`, `scp`.
- **Load generator `lg` (10.29.20.130):** `k6` installed. Scripts and assets are synced automatically.
- **The target configuration is already deployed** with the matching `make` target from
  `deployments/` — see [Setups](#setups-deploy-verify-run). The Core does not deploy or switch anything.

## Running everything on the load generator

The runners (this one and `phaseB/run_phaseB.sh`) also work directly on `lg`, which removes the
dependency on the workstation and its VPN connection during a campaign. On `lg` they run k6
locally and need no SSH key. Results travel through git: the campaign is wrapped in
`../common/lg_campaign.sh`, which works on the branch `studies_lg_based`.

One-time setup, from the workstation: `cd deployments && make lg-bootstrap`. It installs kubectl,
helm, istioctl, linkerd and ansible at the versions used so far, the kubeconfig for the thesis
cluster, an SSH key that lets `lg` reach the cluster nodes (for `make clean`), and clones the
repository to `/root/thesis`. The versions are pinned once: a re-run skips anything already
installed, even if its version in `deployments/ansible/lg_bootstrap.yml` changed (delete the
binary on `lg` first to change it).

Scripts that work on `lg`: `run_phaseA_Core.sh`, `../phaseB/run_phaseB.sh` and
`../phaseB/timeseries/capture_run.sh` (plus the collectors they call). Workstation only: the
legacy `<Service>/run_phaseA_S1.sh`, `../phaseB/ai_probe/run_ai_probe.sh` (legacy) and
`../ai_capacity/run_ai_capacity.sh` (it also samples the GPU on the AI host over SSH).

Once per `lg` (besides the bootstrap): `git checkout studies_lg_based` in `/root/thesis`, a git
identity (`git config --global user.name ...` / `user.email ...`), and write access to the
repository for `lg` (the bootstrap clones over anonymous https, which can only pull).

The easiest way is the **campaign scheduler**: open http://10.29.20.130:8080, pick the phase,
configuration and scenario, and add the job to the queue. Jobs run one after another, each as one
`lg_campaign.sh` call; see [`../lg_ui/README.md`](../lg_ui/README.md).

The same campaign from a terminal on `lg`:

```bash
ssh root@10.29.20.130
tmux new -s campaign                      # survives the SSH session and VPN drops
cd /root/thesis
loadGenTests/common/lg_campaign.sh -d baseline -- loadGenTests/phaseA/run_phaseA_Core.sh -s fibonacci -m baseline -t na
loadGenTests/common/lg_campaign.sh -d istio-mtls -G -- loadGenTests/phaseA/run_phaseA_Core.sh -s fibonacci -m istio -t on
# detach with Ctrl-b d; re-attach later with: tmux attach -t campaign
```

`lg_campaign.sh` refuses to start unless the clone is on `studies_lg_based` (`-b` for another
branch) with no local changes, a git identity is set and `lg` can push. It then pulls the branch
(fast-forward only), deploys with `make -C deployments <target>` when given `-d <target>` (a failed
deploy stops it before the runner), appends `-u http://10.29.20.113:<gateway NodePort>` to the
runner arguments when given `-G` (Istio ingress gateway or Consul API Gateway, whichever is
deployed), runs the runner given after `--`, commits everything new
under `*/results/` and pushes; `-n` commits without pushing. Results are committed even if the
runner fails (its exit code is in the commit message); a campaign stopped with Ctrl-C is not
committed. On the workstation the results arrive with `git pull` of the branch. k6 `*.log` files
are gitignored and stay on `lg`.

Only one campaign runs at a time: `lg_campaign.sh` holds `/run/lock/thesis-campaign.lock` for the
whole run, deploy included, and a second one (from the scheduler or a terminal) waits or refuses
to start. A bare `make <config>` typed by hand does not take the lock — do not deploy by hand while
a campaign is running.

Without the wrapper a runner on `lg` still works, but its results only land in the clone
uncommitted. `LG_LOCAL=1|0` forces either mode; `RESULTS_ROOT` overrides where results are
written.

---

## Quick start

```bash
cd loadGenTests/phaseA

# Validate first: one repetition at the highest level, then check fail_rate in the output.
./run_phaseA_Core.sh -s fibonacci -r 1 -l high

# Full campaign for one scenario on baseline
./run_phaseA_Core.sh -s fibonacci

# Linkerd with mTLS
./run_phaseA_Core.sh -s video -m linkerd -t on

# Istio — the gateway NodePort changes on every install, so resolve it and pass -u
GWPORT=$(kubectl --context projekt-badawchy-cluster -n istio-system get svc istio-ingressgateway \
  -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}')
./run_phaseA_Core.sh -s integration -m istio -t on -u http://10.29.20.113:$GWPORT

# Consul (C-S, make consul) — the API Gateway NodePort is dynamic too
CPORT=$(kubectl --context projekt-badawchy-cluster -n thesis-test get svc api-gateway \
  -o jsonpath='{.spec.ports[?(@.port==8080)].nodePort}')
./run_phaseA_Core.sh -s video -m consul -t on -u http://10.29.20.113:$CPORT
```

---

## Setups: deploy, verify, run

Each configuration of the study is deployed from `deployments/` with one `make` target, verified,
and then measured with the Core. Every `make` target first tears down whatever is running and
cleans the worker nodes, so switching setups is always one command. Deploying takes ~5–10 min.

| ID | Setup | Deploy (`cd deployments`) | Core flags | Default label | Ingress |
|----|-------|---------------------------|------------|---------------|---------|
| B   | no mesh               | `make baseline`     | *(none)*                        | `baseline`       | `:30080`, static |
| L-S | Linkerd, mTLS         | `make linkerd`      | `-m linkerd -t on`              | `linkerd_mtls`   | `:30080`, static |
| L-P | Linkerd, proxy bypass | `make linkerd-nomtls` | `-m linkerd -t off`           | `linkerd_nomtls` | `:30080`, static |
| I-S | Istio, STRICT         | `make istio-mtls`   | `-m istio -t on -u …`           | `istio_mtls`     | **dynamic**, pass `-u` |
| I-P | Istio, DISABLE        | `make istio-nomtls` | `-m istio -t off -u …`          | `istio_nomtls`   | **dynamic**, pass `-u` |

All commands below assume the repo root as the starting directory, and `SVC` is any scenario key
from [Scenarios](#scenarios--s).

### B — baseline (no mesh)

```bash
(cd deployments && make baseline)
cd loadGenTests/phaseA && ./run_phaseA_Core.sh -s "$SVC"
```

Nothing to verify by hand: the Core's preflight refuses `-m baseline` if any pod carries a sidecar.

### L-S — Linkerd with mTLS

```bash
(cd deployments && make linkerd)

# Verify: the app proxies report TLS on inbound traffic after a few requests.
P=$(kubectl --context projekt-badawchy-cluster -n thesis-test get pods -l app=permutation-service \
      -o jsonpath='{.items[0].metadata.name}')
linkerd diagnostics proxy-metrics -n thesis-test po/$P | grep -c 'direction="inbound".*tls="true"'   # > 0

cd loadGenTests/phaseA && ./run_phaseA_Core.sh -s "$SVC" -m linkerd -t on
```

Linkerd's mTLS is always on; the ingress-nginx controller is meshed too, so north–south traffic is
encrypted as well.

### L-P — Linkerd, proxy bypass

```bash
(cd deployments && make linkerd-nomtls)

# Verify: requests succeed, but the app proxies record NO traffic at all. Port 4191 is the
# proxy's own admin port (kubelet probes, metrics scrapes), not application traffic.
P=$(kubectl --context projekt-badawchy-cluster -n thesis-test get pods -l app=permutation-service \
      -o jsonpath='{.items[0].metadata.name}')
linkerd diagnostics proxy-metrics -n thesis-test po/$P \
  | grep -E '^(request_total|tcp_open_total)\{' | grep -v 'srv_port="4191"'   # empty

cd loadGenTests/phaseA && ./run_phaseA_Core.sh -s "$SVC" -m linkerd -t off
```

> **This is not "Linkerd without encryption".** Linkerd cannot turn mTLS off. `linkerd-nomtls`
> keeps every proxy injected but excludes the application ports from interception
> (`config.linkerd.io/skip-inbound-ports` / `skip-outbound-ports`, also on the ingress controller),
> so requests bypass the proxy entirely. The L-S vs L-P difference is *proxy vs no proxy*, not
> *encryption vs none* — report it that way (`docs/test-scenario.typ`, L-P). The default label
> `linkerd_nomtls` matches Phase B; pass `-c linkerd_bypass` if you want the label to say so.

### I-S — Istio with mTLS STRICT

```bash
(cd deployments && make istio-mtls)      # make istio + PeerAuthentication STRICT; prints the mode and the gateway NodePort
```

Then resolve the gateway port, verify and run — see [Running against Istio](#running-against-istio)
below, with `-t on`. `make istio` alone leaves Istio in its default PERMISSIVE mode, which is
**not** a measured configuration.

### I-P — Istio with mTLS DISABLE

```bash
(cd deployments && make istio-nomtls)    # prints the mode and the gateway NodePort at the end
```

Then resolve the gateway port, verify and run as below, with `-t off`. The Envoy proxies stay in
the path; only encryption is removed, so I-S vs I-P is the one clean measure of the mTLS cost.

### Running against Istio

```bash
GWPORT=$(kubectl --context projekt-badawchy-cluster -n istio-system get svc istio-ingressgateway \
  -o jsonpath='{.spec.ports[?(@.port==80)].nodePort}')

# Verify on the wire: send a few requests, then count them by security policy on one app pod.
# I-S must show connection_security_policy="mutual_tls" only; I-P must show "none" only.
P=$(kubectl --context projekt-badawchy-cluster -n thesis-test get pods -l app=permutation-service \
      -o jsonpath='{.items[0].metadata.name}')
kubectl --context projekt-badawchy-cluster -n thesis-test exec "$P" -c istio-proxy -- \
  pilot-agent request GET stats/prometheus \
  | grep '^istio_requests_total' | grep 'reporter="destination"' \
  | grep -o 'connection_security_policy="[a-z_]*"' | sort | uniq -c

cd loadGenTests/phaseA
./run_phaseA_Core.sh -s "$SVC" -m istio -t on  -u http://10.29.20.113:$GWPORT   # I-S
./run_phaseA_Core.sh -s "$SVC" -m istio -t off -u http://10.29.20.113:$GWPORT   # I-P
```

- **The gateway NodePort changes on every Istio install.** Re-resolve `GWPORT` after each `make`.
- **Switching between I-S and I-P needs no redeploy**: `kubectl apply` the other file from
  `deployments/k8s/istio/`. Istio pushes the policy to the proxies within seconds and the port stays
  the same — verify on the wire before running.
- For S2-int (`-s differential`) check the internal hop too: run the same count on an
  `integration-service` pod after sending requests to `/api/differential/solve`.

### Scenarios that need the AI host

`ai`, `permutation_ai` and `digital_ai` reach the external AI machine (10.29.20.121). It is outside
the mesh in every setup (plaintext egress), and the Core refuses to start if the `ai-service`
Service has no endpoints. Everything else runs entirely in the cluster.

---

## Scenarios (`-s`)

| `-s` key | Endpoint | Type | k6 script | Work unit | Rates low / med / high (req/s) | `-R` |
|----------|----------|------|-----------|-----------|-------------------------------|------|
| `permutation` | `POST /api/permutation/generate` | S1 | `PermutationService/permutation-test.js` | set `[1..7]` (5040 permutations) | 100 / 200 / 300 | yes |
| `fibonacci` | `POST /api/fibonacci/calculate` | S1 | `FibonacciService/fibonacci-test.js` | `n` from `-N` (default 20000) | 40 / 80 / 120 | yes |
| `integration` | `POST /api/integration/calculate` | S1 | `IntegrationService/integration-test.js` | `x^2` on [0,1], 20000 steps | 200 / 400 / 800 | yes |
| `digital` | `POST /api/filters/apply-image` | S1 | `DigitalFiltersService/filters-test.js` | fixed 128×128 PNG, `blur` | 50 / 100 / 150 | yes |
| `video` | `POST /api/video/compress` | S1 | `VideoService/video-test.js` | fixed 360p / 1 s MP4 | 6 / 12 / 18 | yes |
| `ai` | `POST /api/Ai/generate` | S1 | `AiService/ai-test.js` | seeded prompt: 10 numbers, seed 42 | 3 / 6 / 12 | yes |
| `permutation_ai` | `POST /api/permutation/generate-from-ai` | S2-ext | `PermutationService/permutation-ai-test.js` | AI returns a 7-element set (seed 42), then permuted | 3 / 6 / 12 | yes |
| `digital_ai` | `POST /api/filters/apply-ai-matrix` | S2-ext | `DigitalFiltersService/filters-ai-test.js` | AI returns a 3×3 matrix, `blur` applied | 3 / 6 / 12 | yes |
| `differential` | `POST /api/differential/solve` | S2-int | `DifferentialEquationsService/differential-test.js` | `x^2`, `initialConditionY` 1, `steps` 5 → exactly one call to integration | 200 / 400 / 800 | yes |

**Rates of the in-cluster scenarios (raised 28.11.2026).** Until then permutation, fibonacci,
integration, digital and differential ran at 25 / 50 / 100 req/s; the November 2026 matrix showed
that even "high" used at most half of a service's CPU limit (fibonacci 50 %, filters 41 %,
permutation 23 %, integration and differential ~7 % of 3 × 500m) and latency did not rise with load,
so the three levels were one operating point. The new rates were sized from the measured CPU per
request (fibonacci ~7.2m, filters ~6.2m, permutation ~3.4m, integration ~0.9m) and calibrated on
28.11.2026 on the flat network (1 rep at high, baseline / L-S / I-S): the first proposal of
fibonacci 150 and filters 180 req/s throttled the pods in 26-57 % of CFS periods (CPU use is
bursty, so ~70 % average already saturates 3 × 500m) with p95 of hundreds of ms, so they stop at
120 and 150. Permutation 300 and integration / differential 800 held 99-100 % of the target with
p95 mostly below 6 ms; integration and differential stop at 800 because beyond it the ingress and
the proxies, not the service, would be the bottleneck. Video and the AI scenarios are unchanged: video already shows rising tail
latency at 18 req/s, the AI host is GPU-bound near 12-13 req/s. Results at the old rates are not
comparable with the new ones (`measurements_11_11_26/`).

**S2-int** is the in-cluster chain differential → integration. Both services are meshed and the call
goes to `http://integration-service/` directly, not back through the ingress, so under a mesh **both
hops carry mTLS**: this is the study's sidecar-to-sidecar encryption benchmark, and the cleanest mTLS
cost is its Istio `on` vs `off` delta. A function without `y` makes exactly one downstream call, so at
R req/s the integration service receives R req/s as well; its CPU/RAM rows belong to the scenario.

**S1** is a single hop: ingress → one service. **S2-ext** is a chain from a meshed service to the
external AI host (10.29.20.121). Only the ingress→service hop is inside the mesh; the service→AI
leg is plaintext in every configuration, because the AI host has no sidecar. S2-ext therefore
measures sidecar *egress* cost, not east–west encryption cost.

**AI scenarios reach the host through the cluster**, never directly: ingress → `Service ai-service`
→ its manually defined Endpoints (`deployments/k8s/ai-service/ai-service-external.yaml`). The AI host
sustains roughly **12–13 req/s** in total (measured with `../ai_capacity/run_ai_capacity.sh`), so
the 3/6/12 defaults are close to its ceiling at `high`. **Never run two AI-using scenarios at the same
time** — their rates add up on the same host.

Not yet available: `differential/solve` as S2-amp (a `y` function, fan-out N = 5/10/20), and the
idle-overhead capture.

---

## Arguments

Every flag is optional except `-s`. The flags that decide *what the data means* — `-s`, `-m`, `-t`,
`-c`, `-N`, `-R`, and `-u` for Istio — are validated before anything touches the cluster or the load
generator, so a typo fails immediately instead of producing mislabelled data. `-l`, `-r`, `-W`, `-S`,
`-C` and `-n` are passed through as given: a bad value there shows up as failed or missing runs,
not as an early error, so double-check them.

### What to run

#### `-s SERVICE` — scenario key *(required)*
One of the keys in the [Scenarios](#scenarios--s) table. An unknown key fails with the list of
valid ones.

#### `-l "LEVELS"` — load levels
Space-separated, in the order they run. Default `"low med high"`.
Names must be exactly `low`, `med` or `high`; they select the per-level rate inside the k6 script,
and an unknown name makes k6 fail for every run of that level.

```bash
-l high            # only the high level
-l "low high"      # skip med
```

#### `-r REPS` — repetitions per level
Positive integer. Default `10`. Runs are ordered level by level: all repetitions of the first
level, then all of the next. A non-number is not rejected — the loop simply runs nothing and the
script still prints `DONE`.

#### `-N N` — Fibonacci work-unit size
Positive integer. Default `20000`. Only affects `-s fibonacci`; accepted and ignored for the others.
The computation is O(n²), so `n` sets per-request CPU cost. 20000 costs ~7.2m CPU per request (measured
11.2026); the default 40 / 80 / 120 req/s stay below the pods' 1.5-core budget, 150 req/s already
saturated it (calibration 28.11.2026). `n ≥ 30000` saturates the CPU limit and masks mesh overhead. The
value is expanded on the workstation and sent to k6 as a literal.

```bash
./run_phaseA_Core.sh -s fibonacci -N 30000 -r 1 -l high    # calibration run at another size
```

#### `-R "LOW MED HIGH"` — per-level request rates
Exactly three positive integers, in req/s, quoted as one argument. Every scenario accepts it (the
k6 scripts read `RATE_LOW/MED/HIGH`). Without `-R` the defaults from the table above apply.

```bash
./run_phaseA_Core.sh -s digital_ai -R "2 4 8"
```

Rates must be integers because k6's `constant-arrival-rate` executor accepts no fractional rate.
**Changing rates changes the experiment** — every configuration of a comparison must use the same
values.

### How rows are labelled

The Core never detects the configuration on its own. These three flags **label** the rows it writes;
they must describe what is actually deployed.

#### `-m MESH` — deployed mesh
`baseline`, `istio`, `linkerd` or `consul`. Default `baseline`.

Besides labelling, it selects the sidecar container whose CPU/RAM is collected (`istio-proxy`,
`linkerd-proxy`, `consul-dataplane`, none for baseline) and the control-plane namespace
(`istio-system`, `linkerd`, `consul`). A preflight check compares it
with the sidecars actually present in `thesis-test` and **refuses to start on a mismatch** — for
example `-m baseline` while pods carry `linkerd-proxy`.

#### `-t MTLS` — mTLS state
- `-m baseline`: must be `na`, or omitted (it defaults to `na`).
- `-m istio` / `-m linkerd`: required, `on` or `off`.
- `-m consul`: required, `on` only (C-S: Consul has no mTLS switch, no C-P variant is defined).

The flag is a label: it does not switch mTLS. Set the state first — Istio `PeerAuthentication`
`STRICT` or `DISABLE`; for Linkerd, `off` means the proxy-bypass deployment, see
`docs/test-scenario.typ` §2 — and verify it before running.

#### `-c LABEL` — configuration label
Letters, digits, `_` and `-`. Defaults to the same labels Phase B uses:

| `-m` | `-t` | default label |
|------|------|---------------|
| `baseline` | `na` | `baseline` |
| `istio` / `linkerd` / `consul` | `on` | `<mesh>_mtls` |
| `istio` / `linkerd` | `off` | `<mesh>_nomtls` |

Pass `-c` only when the defaults cannot distinguish two configurations, e.g. `-c linkerd_bypass`.

From the label the Core builds **`CONFIG`**, the run label written to the `config` column, to every
`run_id` and to the time-series filename:

```
CONFIG = <label>_<service slug>_<S1|S2ext>
run_id = <CONFIG>_<level>_r<rep>

baseline_fibonacci_S1                 # -s fibonacci
linkerd_mtls_video_S1                 # -s video -m linkerd -t on
istio_nomtls_permutation_S2ext        # -s permutation_ai -m istio -t off -u ...
istio_mtls_differential_S2int         # -s differential -m istio -t on -u ...
baseline_fibonacci_S1_high_r3         # one run
```

### Where to send load

#### `-u URL` — ingress base URL
Full base URL, without a trailing path, e.g. `http://10.29.20.113:31245`. Overrides `-n`.
**Required with `-m istio` and `-m consul`**: the Istio ingress gateway's and the Consul API
Gateway's NodePorts are dynamic and change on every install, so re-resolve them each time (commands
in [Quick start](#quick-start)). Under Consul the API Gateway routes only to services in the Consul
catalog, so `-s ai` (`/api/Ai`) needs the AI host in the mesh (`make consul AI_MESH=1`); the S2-ext
chains reach the AI host through the pods' sidecars and work either way.

#### `-n NODE_IP` — worker node
Used only to build the default URL `http://<NODE_IP>:30080` (the NGINX ingress NodePort for baseline
and Linkerd). Default `10.29.20.113`; any worker node works.

### Timing of each run

#### `-P PRIME` — one-off priming
k6 duration in `s` or `m`, or `0` to disable. Default `120s`. Drives the first level once, before
the first run's own warm-up, with all data discarded. Right after a deploy the pods are cold, and the
per-run warm-up alone was not enough: in the 28-30.11 campaigns every first run (low r1) had single
requests of 60-900 ms, p99 up to 18x that of the other repetitions (baseline fibonacci 280 ms vs
16 ms) and baseline fibonacci missed 2.4 % of its requests. r1 of med and high, which follow the
low runs, were clean, so one priming per invocation is enough. Costs 2 min per invocation.

#### `-W WARMUP` — warm-up duration
k6 duration string. Default `30s`. Drives the target rate with all data discarded, so JIT, connection
pools and sidecars reach steady state before measuring.

#### `-S STEADY` — measured duration
k6 duration string. Default `120s`. The only window used for analysis: its UTC start/end are recorded
and scope every Prometheus query. `60s` is the protocol's "express" setting; like rates, it must
be the same across every configuration being compared.

#### `-C SECONDS` — cooldown
Integer seconds. Default `30`. Idle time after each measured window, before metrics are collected.

---

## What one invocation does

1. **Validates flags** and builds `CONFIG`, the rates and the CSV path. Prints a banner with all of them.
2. **Preflight:**
   - `k6` present on `lg`;
   - kube context reachable;
   - deployed sidecars match `-m`;
   - for AI scenarios: prints the IP behind `ai-service` and fails if it has no endpoints;
   - one smoke request to the target endpoint (printed; a non-200 does not stop the run).
3. **Syncs** the k6 script, plus its asset if any, to `lg:/root/thesis-tests/phaseA/`.
4. **Opens a Prometheus port-forward** to `svc/cluster-monitor-kube-prome-prometheus`; it is
   health-checked and restarted between runs if it dies.
5. **Priming** (`-P`, once): k6 at the first level for 120 s, discarded.
6. **For every level, for every repetition:**
   1. warm-up (discarded);
   2. steady window, recording UTC start and end; k6 stdout goes to `k6_<run_id>.log`;
   3. fetch the per-scenario k6 summary to `k6_<run_id>.json`;
   4. cooldown;
   5. `collect_metrics.py` appends this run's rows to the master CSV;
   6. `extract_timeseries.py` appends this run's CPU/RAM curves **immediately** — Prometheus keeps
      only 1 h of data on tmpfs, so extracting at the end of a 1.75 h campaign would lose the first runs.
7. **Exits**, killing the port-forward and deleting the temp SSH key (also on Ctrl+C or error).

A failing k6 run does not stop the campaign: that run's rows come out empty or partial, and the loop
continues. Check the output before moving to the next configuration.

---

## Output

Everything lands in `<ServiceDir>/results/`.

| File | Content |
|------|---------|
| `master.csv` | S1 rows (every configuration of that service's S1 scenario). |
| `master_S2int.csv` | S2-int rows (`DifferentialEquationsService`). |
| `master_S2ext.csv` | S2-ext rows, so a service's two scenarios never share a CSV. |
| `timeseries_<CONFIG>.csv` | CPU/RAM curves of every run of one configuration. |
| `k6_<run_id>.json` | Per-scenario k6 summary of one run. |
| `k6_<run_id>.log` | k6 stdout of one run. |

### Master CSV (long format)

Every run appends two kinds of rows, joined on `run_id`:

- **`row_type=resource`** — one row per in-cluster service, plus `_controlplane` (meshes only) and
  `_ingress`. Columns `app_cpu_milli_mean/p95`, `app_mem_mib_mean/max`, and the same for `sidecar_*`
  (empty on baseline). All services are recorded on every run, not only the one under test, so
  spill-over onto neighbours is visible.

  `_ingress` is the configuration's entry point: NGINX on baseline and Linkerd (there with its
  `linkerd-proxy` in the sidecar columns), the Envoy ingress gateway on Istio, the API Gateway on
  Consul (both in the `app_*` columns, no sidecar). The Istio gateway lives in `istio-system`, so it
  is **also** counted inside `_controlplane`: subtract `_ingress` there to get istiod alone. Istio
  and Consul rows taken before 03.12.2026 have an empty `_ingress` row, and NGINX rows before that
  date have only the mean columns. Every ingress runs as one replica; the Istio and Consul gateways
  are limited to 2000m CPU / 1Gi, NGINX has no limit.
- **AI host rows** (when Prometheus scrapes the bare-metal AI host: `make ai-monitoring`; otherwise
  the collector prints a note and skips them). Same columns, from cAdvisor/node_exporter on the host
  (`common/ai_host_metrics.py`):
  - `_ai_host` — `app_*` = the AI containers (`ai-load-balancer`, `ai-service-N`), `sidecar_*` =
    the host's mesh proxy (systemd unit `istio` / `consul-envoy` / `linkerd-proxy`). The sidecar
    columns are empty with the AI host outside the mesh (`AI_MESH=0`).
  - `_ai_host_meshinfra` — only with the AI host in the mesh, mesh agents the pods do not have:
    the Consul client agent, or SPIRE server + agent for Linkerd. Count it as mesh cost on the host.
  - `_ai_host_total` — the whole host: busy CPU (all modes but idle/iowait/steal) and memory in use.
- **`row_type=latency`** — one row per k6 scenario: `rps_target`, `reqs`, `fail_rate`,
  `lat_avg/p50/p90/p95/p99/max_ms`.

Identity columns on both: `run_id, config, mesh, mtls, level, rep, steady_start_utc, steady_end_utc,
service, scenario`.

`ai_generate` additionally reports `wrong_answer_rate` in its k6 JSON — a 200 whose numbers differ
from the known seeded answer. It is not written to the master CSV.

### Time-series CSV

`run_id, config, mesh, level, rep, t_rel_s, kind (cpu_cores|mem_mib|gpu_util_pct), service, container, value`.
The AI host rows have the same services as above; `gpu_util_pct` is the host GPU (`_ai_host_total`, container `gpu`).
Resolution is ~15 s, bounded by cAdvisor's housekeeping interval, not by the query step.

---

## Running a whole configuration

Deploy once, verify the mTLS state, then run every scenario back to back. Scenarios run
sequentially, so AI scenarios never overlap:

```bash
cd loadGenTests/phaseA
for s in permutation fibonacci integration digital video differential ai permutation_ai digital_ai; do
  ./run_phaseA_Core.sh -s "$s" -m linkerd -t on
done
```

For Istio, resolve `GWPORT` once after the `make` and add `-u http://10.29.20.113:$GWPORT` to the
loop; for L-P use `-t off`. Flags per setup are in [Setups](#setups-deploy-verify-run). With the defaults this is about 16 h for nine scenarios, so run it from a stable machine —
a VPN drop breaks the SSH sessions and the port-forward mid-run.

---

## Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| `ERROR: -m baseline, but thesis-test pods carry a mesh sidecar` | A mesh is still deployed. Pass the real `-m/-t`, or finish the teardown. |
| `ERROR: -m istio requires -u` / `-m consul requires -u` | Resolve the gateway NodePort (see Quick start) and pass `-u`. |
| `ERROR: -s ai under consul needs the AI host in the mesh` | Deploy with `make consul AI_MESH=1`; without it the API Gateway has no `/api/Ai` route. |
| `ERROR: SSH key not found` | Set `SSH_PRIVATE_KEY` or add it to the repo-root `.env`. |
| `k6 missing on lg` / SSH hangs | VPN down, or `k6` not installed on the load generator. |
| `kube context unreachable` | VPN down, or context `projekt-badawchy-cluster` not configured. |
| `service thesis-test/ai-service has no endpoints` | `kubectl apply -f deployments/k8s/ai-service/ai-service-external.yaml`. |
| Preflight smoke shows `http=000` or `502/503` | Target endpoint unhealthy; the campaign would produce failed runs. Stop and fix before running. |
| Empty sidecar columns under a mesh | Sidecar not injected into the pods, or wrong `-m`. |
| `[prom] port-forward down, restarting…` repeating | Prometheus pod restarting, which also wipes its tmpfs data — check `kubectl -n monitoring get pods`. |
| Duplicate `run_id`s in a master CSV | The same configuration was run twice; rows are always appended. Move the old CSV aside before re-running a configuration, or deduplicate by `run_id`. |
