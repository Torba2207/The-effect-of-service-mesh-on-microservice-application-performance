// Phase A — isolated load for FibonacciService (fibonacci_calculate).
// Endpoint: POST /api/fibonacci/calculate  body { n: <int> }  (ASP.NET binds n->N case-insensitively)
// Env:
//   BASE_URL        required, e.g. http://10.29.20.113:30080
//   LEVEL           low | med | high           (default low)
//   DURATION        steady/warmup length        (default 120s)
//   FIB_N           work-unit size (n)          (default 3000; the Core passes -N, default 20000)
//   RATE_LOW/MED/HIGH  per-level arrival rate, req/s (default 40 / 80 / 120; the Core's -R sets them)
//   K6_SUMMARY_OUT  per-scenario JSON out path  (default phaseA_summary.json)

import http from 'k6/http';
import { check } from 'k6';
import { Trend, Rate } from 'k6/metrics';

const BASE = __ENV.BASE_URL;
const LEVEL = (__ENV.LEVEL || 'low').toLowerCase();
const DURATION = __ENV.DURATION || '120s';
const FIB_N = parseInt(__ENV.FIB_N || '3000', 10);
const SUMMARY_OUT = __ENV.K6_SUMMARY_OUT || 'phaseA_summary.json';

if (!BASE) { throw new Error('BASE_URL env is required'); }

// Isolated target rates for fibonacci_calculate at n=20000 (~7.2m CPU per request). Calibrated
// 28.11.2026: 150 req/s already throttled the pods 30-52 % of CFS periods (p99 2-2.7 s), so high
// stops at 120 (~60 % of the 3x500m limit on average; the CPU use is bursty).
const RATES = {
  fibonacci_calculate: { low:  parseInt(__ENV.RATE_LOW  || '40', 10),
    med:  parseInt(__ENV.RATE_MED  || '80', 10),
    high: parseInt(__ENV.RATE_HIGH || '120', 10) }
};

const SCENARIOS = ['fibonacci_calculate'];

const lat = { fibonacci_calculate: new Trend('lat_fibonacci_calculate', true) };
const okr = { fibonacci_calculate: new Rate('ok_fibonacci_calculate') };

const JSON_HEADERS = { headers: { 'Content-Type': 'application/json' } };
function rate(s) { return RATES[s][LEVEL]; }

export const options = {
  discardResponseBodies: true,
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  scenarios: {
    fibonacci_calculate: {
      executor: 'constant-arrival-rate',
      rate: rate('fibonacci_calculate'),
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: 20,
      maxVUs: 120,
      gracefulStop: '15s',
      exec: 'fibonacci_calculate',
      tags: { scenario: 'fibonacci_calculate' },
    }
  },
};

function record(s, res) {
  const ok = res.status === 200;
  okr[s].add(ok);
  lat[s].add(res.timings.duration);

  check(res, {
    'status is 200': (r) => r.status === 200,
  });
}

export function fibonacci_calculate() {
  record('fibonacci_calculate',
    http.post(BASE + '/api/fibonacci/calculate',
      JSON.stringify({ n: FIB_N }), JSON_HEADERS));
}

function val(o, k) { return (o && o[k] !== undefined && o[k] !== null) ? o[k] : null; }

export function handleSummary(data) {
  const out = { level: LEVEL, duration: DURATION, include_ai: false, scenarios: {} };

  const s = 'fibonacci_calculate';
  const t = (data.metrics['lat_' + s] || {}).values || {};
  const r = (data.metrics['ok_' + s] || {}).values || {};
  const passes = r.passes || 0;
  const fails = r.fails || 0;
  const reqs = passes + fails;

  out.scenarios[s] = {
    rps_target: rate(s),
    reqs: reqs,
    fail_rate: reqs ? fails / reqs : null,
    lat_avg_ms: val(t, 'avg'),
    lat_p50_ms: val(t, 'med'),
    lat_p90_ms: val(t, 'p(90)'),
    lat_p95_ms: val(t, 'p(95)'),
    lat_p99_ms: val(t, 'p(99)'),
    lat_max_ms: val(t, 'max'),
  };

  const ret = {};
  ret[SUMMARY_OUT] = JSON.stringify(out, null, 2);
  ret['stdout'] = 'Phase A [' + LEVEL + '] Isolated FibonacciService -> ' + SUMMARY_OUT + '\n';
  return ret;
}
