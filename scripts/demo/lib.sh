#!/usr/bin/env bash
# Общие функции демонстрационных скриптов (запускаются на сервере из /opt/tickets).
set -euo pipefail
umask 077          # файлы с cookie сессии (токеном) — только для владельца
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
set -a; . ./.env; set +a

BASE=https://127.0.0.1
JAR=/tmp/tickets-demo.cookies
B=$'\e[1m'; G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'

step() { echo; echo "${B}${C}==> $*${N}"; }
note() { echo "${Y}    $*${N}"; }
pause() { [[ ${NO_PAUSE:-0} == 1 ]] || read -rp "    [Enter — дальше] " _; }
now() { date +%s.%N; }
elapsed() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }

# HTTP-запросы к API через nginx от имени администратора
api() { curl -sk -b "$JAR" -c "$JAR" -H 'Content-Type: application/json' "$@"; }
admin_login() {
  rm -f "$JAR"   # новый файл создаётся с правами 600 (у существующего curl сохранил бы старые права)
  # пароль идёт через stdin, а не аргументом curl: аргументы процессов видны в списке процессов
  jq -nc '{email: env.ADMIN_EMAIL, password: env.ADMIN_PASSWORD}' \
    | api --fail -o /dev/null -X POST "$BASE/api/auth/login" --data-binary @-
}
api_status() { api "$BASE/api/status" | jq -c .; }

# patronictl из любого живого узла PostgreSQL
pgctl() {
  local n
  for n in pg1 pg2; do
    if docker exec "$n" patronictl -c /etc/patroni/patroni.yml "$@" 2>/dev/null; then return 0; fi
  done
  return 1
}
pg_leader() { pgctl list -f json | jq -r '.[] | select(.Role == "Leader" and .State == "running") | .Member'; }

# rabbitmqctl из любого живого узла
rmqctl() {
  local n
  for n in rmq1 rmq2 rmq3; do
    if docker exec "$n" "$@" 2>/dev/null; then return 0; fi
  done
  return 1
}
# Точное состояние quorum-очереди (rabbitmqctl спрашивает сам процесс очереди,
# а не статистику management-плагина, которая обновляется раз в 5 с)
queue_info() { # $1 — имя очереди
  local n
  for n in rmq1 rmq2 rmq3; do
    [[ $(docker inspect -f '{{.State.Running}}' "$n" 2>/dev/null) == true ]] || continue
    timeout 20 docker exec "$n" rabbitmqctl list_queues -q -p tickets name messages leader members online \
      --formatter json 2>/dev/null | jq -ce --arg q "$1" '.[] | select(.name == $q)' && return 0
  done
  return 1
}

# Демо-брони администратора не должны копиться: иначе лимит «6 мест на событие» остановит
# следующую демонстрацию. Вызывается в начале каждого демо-скрипта, который создаёт брони.
reset_demo_bookings() { # $1 — событие
  local event=${1:-4} round ids id
  for round in 1 2 3 4 5 6 7 8 9 10; do            # API отдаёт последние 50 броней — повторяем
    ids=$(api "$BASE/api/bookings" | jq -r --argjson e "$event" \
      '.[] | select(.event_id == $e and (.status == "PENDING" or .status == "CONFIRMED")) | .id')
    [[ -z $ids ]] && return 0
    for id in $ids; do api -o /dev/null -X DELETE "$BASE/api/bookings/$id"; done
  done
}

# Создать N броней по одному месту (от имени администратора) в событии $2
make_bookings() {
  local count=$1 event=${2:-4} made=0 tries=0 row seat
  while (( made < count )); do
    if (( ++tries > 200 )); then               # не зацикливаемся, если удержать место невозможно
      echo "${R}    не удалось создать бронь: $(api -X POST "$BASE/api/events/$event/holds" -d '{"row":1,"seat":1}' | jq -r .detail)${N}"
      return 1
    fi
    row=$((RANDOM % 12 + 1)); seat=$((RANDOM % 20 + 1))
    if [[ $(api -o /dev/null -w '%{http_code}' -X POST "$BASE/api/events/$event/holds" -d "{\"row\":$row,\"seat\":$seat}") == 201 ]]; then
      api --fail -o /dev/null -X POST "$BASE/api/bookings" \
        -d "{\"booking_id\":\"$(cat /proc/sys/kernel/random/uuid)\",\"event_id\":$event,\"seats\":[{\"row\":$row,\"seat\":$seat}]}"
      made=$((made + 1))
      echo "    бронь: событие $event, ряд $row, место $seat"
    fi
  done
}

bookings_by_status() {
  docker exec pg1 psql -U postgres -d tickets -Atc \
    "select status, count(*) from bookings group by 1 order by 1" 2>/dev/null \
  || docker exec pg2 psql -U postgres -d tickets -Atc "select status, count(*) from bookings group by 1 order by 1"
}
