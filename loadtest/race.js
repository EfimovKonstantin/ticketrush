// "Гонка за место": N покупателей В ОДИН МОМЕНТ пытаются занять одно и то же место.
// Ожидание: ровно один получает 201, остальные — 409 "место уже выбрал другой покупатель".
// Проверяет атомарность SET NX в Redis под конкурентной нагрузкой.
import http from 'k6/http';
import { check } from 'k6';
import { Counter } from 'k6/metrics';

const BASE = __ENV.BASE_URL || 'https://10.10.1.10:8443';
const USERS = Number(__ENV.USERS || 15);
const EVENT = Number(__ENV.EVENT_ID || 4);
const ROW = Number(__ENV.ROW || 1);
const SEAT = Number(__ENV.SEAT || 1);
const PASSWORD = __ENV.PASSWORD;   // случайный, генерирует loadtest/run.sh

const won = new Counter('seat_won');
const conflict = new Counter('seat_conflict');

export const options = {
  insecureSkipTLSVerify: true,
  scenarios: {
    race: { executor: 'per-vu-iterations', vus: USERS, iterations: 1, maxDuration: '30s' },
  },
  thresholds: {
    seat_won: ['count==1'],                 // место досталось РОВНО одному
    seat_conflict: [`count==${USERS - 1}`], // остальные получили отказ
  },
};

export function setup() {
  const tokens = [];
  for (let i = 1; i <= USERS; i += 1) {
    const email = `loadtest${String(i).padStart(3, '0')}@example.com`;
    const res = http.post(`${BASE}/api/auth/login`, JSON.stringify({ email, password: PASSWORD }),
      { headers: { 'Content-Type': 'application/json' } });
    check(res, { 'login: 200': (r) => r.status === 200 });
    const c = res.cookies['__Host-sid'];
    tokens.push(c && c.length ? c[0].value : '');
  }
  console.log(`race for event ${EVENT}, row ${ROW}, seat ${SEAT} between ${USERS} users`);
  return { tokens };
}

export default function (data) {
  const res = http.post(`${BASE}/api/events/${EVENT}/holds`, JSON.stringify({ row: ROW, seat: SEAT }), {
    headers: { 'Content-Type': 'application/json', Cookie: `__Host-sid=${data.tokens[__VU - 1]}` },
    responseCallback: http.expectedStatuses(201, 409),   // 409 здесь — ожидаемый ответ, а не ошибка
  });
  if (res.status === 201) won.add(1);
  if (res.status === 409) conflict.add(1);
  check(res, { '201 (занял) или 409 (занято)': (r) => r.status === 201 || r.status === 409 });
}
