# Measurements 28.11–30.11.2026 (flat network, trial campaign)

Every result in a `results/` directory on 30.11.2026, moved here so that the flat-network campaign
restarts from zero with fresh CSVs and never shares a file or a `run_id` with these runs. The
layout mirrors `loadGenTests/`.

**Why these runs are not campaign data.** They were taken with the lg_ui campaign server before
three fixes that change what a run measures:

- **No priming after a deploy.** Every first run (`low_r1`) after `make` was measured on cold
  pods: single requests of 60–900 ms and a p99 up to 18× that of the other repetitions (baseline
  fibonacci 280 ms against 16 ms, 97.6 % of the target achieved). The runners now drive the first
  level for 120 s and discard it (`-P`, default `120s`).
- **Baseline balanced per connection.** The shared ingress has `service-upstream: "true"` (needed
  by Linkerd), so on baseline nginx sent everything to the ClusterIP and IPVS pinned each
  keepalive connection to one pod: traffic split 39 / 33 / 28 %, and at high a p99 2–5× the
  meshes' (digital filters 55.6 ms against ~10 ms). `phase_baseline.yml` now sets
  `service-upstream=false`, so nginx balances every request over the pod endpoints.
- **Repetitions.** The in-cluster cells were run with `-r 6`, the AI cells with the default 10.

**Network:** flat Calico (BGP, no encapsulation, MTU 1500, no NAT towards the AI host). In every
mesh configuration the AI host `ai_rtx` was a mesh member (`make <target> AI_MESH=1`), hence the
`_aimesh` labels on the AI cells. Rates are the recalibrated ones of 28.11.2026
(`phaseA/README.md`).

| Directory | Contents |
|-----------|----------|
| `phaseA/PermutationService/results` | permutation S1, 100 / 200 / 300 req/s, r6: `baseline`, `linkerd_mtls`, `istio_mtls`, `consul_mtls` (28–29.11). |
| `phaseA/DigitalFiltersService/results` | digital filters S1, 50 / 100 / 150 req/s, r6: the same four configurations (30.11). |
| `phaseA/FibonacciService/results` | fibonacci S1, n = 20000, 40 / 80 / 120 req/s, r6: the same four configurations (30.11). |
| `phaseA/AiService/results` | ai S1, 3 / 6 / 12 req/s, r10: `baseline` (external AI host), `linkerd_mtls_aimesh`, `istio_mtls_aimesh`, `consul_mtls_aimesh` (29.11). Not affected by either fix (no app pod on the path, one AI endpoint), and `low_r1` was clean, but filed here with the rest so the campaign starts from one point. |

Each directory holds `master.csv`, `timeseries_<config>.csv` and the k6 summaries
`k6_<run_id>.json`. Every run had 0 failed requests and ≥ 99 % of its target rate except
baseline fibonacci `low_r1` (97.6 %).

Not moved, still in their original places (as for the earlier snapshots): the `aborted_*` folders
in `phaseA/*/results`, `phaseB/results/archive_v1_withAI`, `phaseB/results/archive_v2_vpndrop`
and `phaseB/results/plots`. All of them are September overlay data.

The k6 logs (`*.log`) are gitignored: they were moved here too on lg, where the runs took place.
