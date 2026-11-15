// Защита от перегрузки одним клиентом: 200 запросов/с с ОДНОГО IP.
// nginx пропускает ~30 запросов/с (+ всплеск 60), остальным отвечает 429 Too Many Requests,
// и до API/БД лишняя нагрузка не доходит.
import http from 'k6/http';
import { Counter } from 'k6/metrics';

const BASE = __ENV.BASE_URL || 'https://10.10.1.10:8443';
const passed = new Counter('passed_200');
const limited = new Counter('rejected_429');

export const options = {
  insecureSkipTLSVerify: true,
  scenarios: {
    flood: {
      executor: 'constant-arrival-rate',
      rate: 200, timeUnit: '1s', duration: '10s',
      preAllocatedVUs: 50, maxVUs: 100,
    },
  },
};

export default function () {
  const r = http.get(`${BASE}/api/events`, { responseCallback: http.expectedStatuses(200, 429) });
  if (r.status === 200) passed.add(1);
  if (r.status === 429) limited.add(1);
}
