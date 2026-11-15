#!/usr/bin/env bash
# Запуск нагрузочного теста k6 в контейнере внутри сети edge.
#   loadtest/run.sh read.js                 — просмотр афиши, до 200 пользователей
#   loadtest/run.sh race.js                 — гонка 15 покупателей за одно место
#   loadtest/run.sh --limited ratelimit.js  — флуд с одного IP (проверка rate limit)
# По умолчанию генератор получает IP 10.10.1.99, который nginx не ограничивает
# (чтобы мерить производительность системы, а не срабатывание защиты).
set -euo pipefail
cd "$(dirname "$0")"
IP_ARGS=(--ip 10.10.1.99)
if [[ ${1:-} == --limited ]]; then IP_ARGS=(); shift; fi
SCRIPT=${1:-read.js}; shift || true

cleanup_users() {
  # тестовые аккаунты не оставляем в системе (DELETE выполнится на текущем мастере)
  for n in pg1 pg2; do
    docker exec "$n" psql -U postgres -d tickets -qc \
      "DELETE FROM users WHERE email LIKE 'loadtest%@example.com' AND id NOT IN (SELECT user_id FROM bookings)" \
      2>/dev/null && break
  done
}

if [[ $SCRIPT == race.js ]]; then
  # 15 тестовых покупателей со случайным паролем на один прогон
  LT_PASS=$(openssl rand -hex 12)
  cleanup_users
  docker exec -e LOADTEST_PASSWORD="$LT_PASS" api-1 python -m app.manage create-loadtest-users 15 >/dev/null
  trap cleanup_users EXIT
  # случайное место в большом зале (событие 4: 12 рядов x 20 мест)
  set -- -e PASSWORD="$LT_PASS" -e ROW=$((RANDOM % 12 + 1)) -e SEAT=$((RANDOM % 20 + 1)) "$@"
fi

docker run --rm -i --network tickets_edge "${IP_ARGS[@]}" -v "$PWD":/scripts:ro \
  "$@" grafana/k6:1.8.3@sha256:2cd9cd09e4119340a122aaf06f30cf3009c19db23b87954909fba0d3eda58e08 run --quiet /scripts/"$SCRIPT"
