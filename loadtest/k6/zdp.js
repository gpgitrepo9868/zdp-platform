// k6 load profiles for the ZDP evidence runs. Runs INSIDE the cluster (k8s Job)
// against the shared Envoy Gateway, Host header = <stack>.zdp.local.
//
//   PROFILE=baseline  constant baseline load                       (sanity)
//   PROFILE=peak      baseline -> 15x in 60 s -> hold -> back down  (autoscaling)
//   PROFILE=deploy    steady 2x baseline for DURATION while a release rolls out
//   PROFILE=synthetic tiny constant load forever (keeps gates/analysis fed)
//
// SCALE multiplies every rate. SCALE=1 is the assignment's numbers
// (150 rps baseline, 2,250 rps peak, 20,000 jobs/h at peak). On a laptop use
// e.g. SCALE=0.2 (30 -> 450 rps) - the 15x RATIO is what is being proven.
import http from 'k6/http';
import { check } from 'k6';

const PROFILE = __ENV.PROFILE || 'baseline';
const SCALE = parseFloat(__ENV.SCALE || '1');
const TARGET = __ENV.TARGET || 'http://localhost:8080';
const HOSTS = (__ENV.HOSTS || 'prod-shared.zdp.local').split(',');
const BASE = Math.max(1, Math.round(150 * SCALE));
const PEAK = BASE * 15;
const JOBS_PER_SEC_PEAK = Math.max(1, Math.round((20000 / 3600) * SCALE));
const JOB_MS_MAX = parseInt(__ENV.JOB_MS_MAX || '20000', 10);
const DURATION = __ENV.DURATION || '15m';

function readScenario(rateCfg) {
  return Object.assign({ exec: 'read', preAllocatedVUs: 50, maxVUs: 2000, timeUnit: '1s' }, rateCfg);
}
function jobScenario(rateCfg) {
  return Object.assign({ exec: 'enqueue', preAllocatedVUs: 10, maxVUs: 200, timeUnit: '1s' }, rateCfg);
}

const profiles = {
  baseline: {
    reads: readScenario({ executor: 'constant-arrival-rate', rate: BASE, duration: DURATION }),
    jobs: jobScenario({ executor: 'constant-arrival-rate', rate: Math.max(1, Math.round(JOBS_PER_SEC_PEAK / 15)), duration: DURATION }),
  },
  peak: {
    reads: readScenario({
      executor: 'ramping-arrival-rate', startRate: BASE,
      stages: [
        { target: BASE, duration: '2m' },   // baseline
        { target: PEAK, duration: '1m' },   // 15x surge in 60 s
        { target: PEAK, duration: '8m' },   // hold peak
        { target: BASE, duration: '1m' },   // drop
        { target: BASE, duration: '8m' },   // observe scale-in (no dropped jobs)
      ],
    }),
    jobs: jobScenario({
      executor: 'ramping-arrival-rate', startRate: 1,
      stages: [
        { target: 1, duration: '2m' },
        { target: JOBS_PER_SEC_PEAK, duration: '1m' },
        { target: JOBS_PER_SEC_PEAK, duration: '8m' },
        { target: 1, duration: '1m' },
        { target: 1, duration: '8m' },
      ],
    }),
  },
  deploy: {
    reads: readScenario({ executor: 'constant-arrival-rate', rate: BASE * 2, duration: DURATION }),
    jobs: jobScenario({ executor: 'constant-arrival-rate', rate: Math.max(1, Math.round(JOBS_PER_SEC_PEAK / 5)), duration: DURATION }),
  },
  synthetic: {
    reads: readScenario({ executor: 'constant-arrival-rate', rate: 2 * HOSTS.length, duration: '720h', preAllocatedVUs: 5, maxVUs: 50 }),
    jobs: jobScenario({ executor: 'constant-arrival-rate', rate: 1, timeUnit: '5s', duration: '720h', preAllocatedVUs: 2, maxVUs: 20 }),
  },
};

export const options = {
  scenarios: profiles[PROFILE],
  discardResponseBodies: true,
  thresholds: {
    // deploy-under-load evidence demands ZERO failed requests
    http_req_failed: PROFILE === 'deploy' ? ['rate==0'] : ['rate<0.001'],
    'http_req_duration{kind:read}': ['p(95)<400'],
    checks: PROFILE === 'deploy' ? ['rate==1'] : ['rate>0.999'],
  },
  summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'],
};

function host() {
  return HOSTS[Math.floor(Math.random() * HOSTS.length)];
}

export function read() {
  const res = http.get(`${TARGET}/api/jobs`, { headers: { Host: host() }, tags: { kind: 'read' }, timeout: '10s' });
  check(res, { 'read 200': (r) => r.status === 200 });
}

export function enqueue() {
  const ms = 1000 + Math.floor(Math.random() * JOB_MS_MAX);
  const res = http.post(`${TARGET}/api/jobs`, JSON.stringify({ duration_ms: ms }), {
    headers: { Host: host(), 'Content-Type': 'application/json' }, tags: { kind: 'enqueue' }, timeout: '10s',
  });
  check(res, { 'enqueue 202': (r) => r.status === 202 });
}
