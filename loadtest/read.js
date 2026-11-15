// Нагрузочный тест "просмотр афиши и схемы зала" — самый частый сценарий при старте продаж.
// До 200 одновременных виртуальных пользователей; проверяем задержку и долю ошибок.
import http from 'k6/http';
import { check, sleep } from 'k6';

const BASE = __ENV.BASE_URL || 'https://10.10.1.10:8443';

export const options = {
  insecureSkipTLSVerify: true,           // самоподписанный сертификат
  scenarios: {
    browse: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: '15s', target: 100 },
        { duration: '30s', target: 200 },
        { duration: '10s', target: 0 },
      ],
      gracefulRampDown: '5s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],      // ошибок < 1 %
    http_req_duration: ['p(95)<500'],    // 95 % ответов быстрее 500 мс
  },
};

export default function () {
  const list = http.get(`${BASE}/api/events`, { tags: { name: 'GET /api/events' } });
  check(list, { 'events: 200': (r) => r.status === 200 });
  const id = 1 + Math.floor(Math.random() * 4);
  const seats = http.get(`${BASE}/api/events/${id}/seats`, { tags: { name: 'GET /api/events/:id/seats' } });
  check(seats, { 'seats: 200': (r) => r.status === 200 });
  sleep(0.5);
}
