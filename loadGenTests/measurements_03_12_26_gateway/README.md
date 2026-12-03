# Measurements 30.11–03.12.2026 replaced because of the ingress gateway settings

Part of the flat-network campaign (Phase A and Phase B, 6 repetitions): every **C-S** and every
**I-S** cell. They were moved here on 03.12.2026 so that the re-runs start with fresh rows and never
share a `run_id` with these. The layout mirrors `loadGenTests/`. All runs are complete (18 per cell,
CSV equal to the k6 summaries); they are set aside for what they measured, not for missing data.

## C-S: all ten cells

`managedGatewayClass.resources` was not set, so the Consul API Gateway ran with the chart default
limit of **100m CPU / 100Mi** (Istio's gateway: 2000m / 1Gi; NGINX: none). Seen in the data:

- Phase B med / high: p50 of 1.0–1.3 s in the in-cluster scenarios other than video; integration and
  differential got 52–55 % / 23 % of the target rate. 391 failed requests, nearly all `connection
  refused`, while the gateway's readiness probe timed out (no container restarts).
- Phase B low: p99 of 53–60 ms in the fast scenarios, against 3–13 ms elsewhere.
- Phase A high: integration 88 %, differential 81 % of the target rate. Med: p99 20–24 ms.

The other C-S cells look normal, but are replaced too so that C-S has one gateway setting. CPU
throttling itself was not recorded (Prometheus keeps 1 h); it is inferred from the limit and the
symptoms.

## I-S: all ten cells

The default Istio profile autoscales the ingress gateway (1–5 replicas, 80 % of a 100m CPU request).
Replicas at low / med / high, from the kubelet journals: integration 1 / 2 / 4, differential
1 / 2 / 3, permutation 1 / 1 / 2, Phase B 2 / 4 / 5. The extra replicas are also in `_controlplane`.
The other six I-S cells ran with one replica throughout and their latencies are sound. They are
replaced too because their `_ingress` row is empty (the gateway was not measured on its own), and so
that I-S has one configuration.

## Fixed in the configuration before the re-runs

Consul gateway at 2000m / 1Gi, Istio HPAs off, and `_ingress` rows now measure the Istio and Consul
gateways (here those rows are empty).

Not moved: the `aborted_*` folders and phaseB `archive_v1_withAI`, `archive_v2_vpndrop`, `plots`.
The k6 logs (`*.log`) are gitignored: they were moved on lg, where the runs took place.
