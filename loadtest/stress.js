// Стресс-тест: 100 пользователей без пауз 30 секунд — ищем предельную пропускную способность.
// Запускается дважды: с кэшем Redis и без (CACHE_ENABLED=false), чтобы показать эффект кэша.
import http from 'k6/http';
import { check } from 'k6';

const BASE = __ENV.BASE_URL || 'https://10.10.1.10:8443';

export const options = {
  insecureSkipTLSVerify: true,
  scenarios: {
    stress: { executor: 'constant-vus', vus: 100, duration: '30s' },
  },
  summaryTrendStats: ['avg', 'med', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const id = 1 + Math.floor(Math.random() * 4);
  const r = http.get(`${BASE}/api/events/${id}/seats`);
  check(r, { 'seats: 200': (res) => res.status === 200 });
}
