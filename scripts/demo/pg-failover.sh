#!/usr/bin/env bash
# =====================================================================
#  Этап 5.1: отказоустойчивость PostgreSQL (Patroni + etcd)
#   1. кластер работает: мастер + синхронная реплика, приложение пишет в мастер
#   2. аварийно убиваем мастер (SIGKILL — "выдернули питание")
#   3. Patroni автоматически повышает реплику до мастера; меряем время
#   4. приложение продолжает работать (запись идёт в новый мастер)
#   5. возвращаем старый узел — он сам становится репликой (pg_rewind)
#  Запуск: bash scripts/demo/pg-failover.sh   (NO_PAUSE=1 — без пауз)
# =====================================================================
source "$(dirname "$0")/lib.sh"
admin_login
reset_demo_bookings 4      # прошлые демо-брони не копятся (лимит 6 мест на событие)

step "1. Исходное состояние кластера PostgreSQL"
pgctl list
LEADER=$(pg_leader)
note "мастер сейчас: $LEADER"
note "приложение: $(api_status)"
note "брони в БД: $(bookings_by_status | tr '\n' ' ')"
pause

step "2. Создаём бронь — запись идёт в мастер $LEADER"
make_bookings 1
pause

step "3. Аварийно останавливаем мастер: docker kill $LEADER  (SIGKILL, без корректного завершения)"
T0=$(now)
[[ "$LEADER" == pg1 || "$LEADER" == pg2 ]]
trap 'docker start "$LEADER" >/dev/null' EXIT
docker kill "$LEADER" >/dev/null
note "мастер убит в $(date +%T)"

step "4. Ждём, пока Patroni переключит роль мастера на реплику"
while :; do
  NEW=$(pg_leader || true)
  if [[ -n $NEW && $NEW != "$LEADER" ]]; then break; fi
  printf '.'; sleep 0.5
done
T1=$(now)
echo
note "новый мастер: $NEW, переключение заняло $(elapsed "$T0" "$T1") с (это и есть MTTR для отказа БД)"
pgctl list

step "5. Приложение продолжает работать: снова создаём бронь"
for _ in $(seq 1 20); do
  st=$(api_status)
  [[ $st == *'"role":"primary"'* ]] && break
  sleep 1
done
note "приложение: $st"
make_bookings 1
note "брони в БД: $(bookings_by_status | tr '\n' ' ')"
pause

step "6. Возвращаем старый узел: docker start $LEADER — он станет репликой нового мастера"
docker start "$LEADER" >/dev/null
for _ in $(seq 1 60); do
  role=$(pgctl list -f json | jq -r --arg m "$LEADER" '.[] | select(.Member == $m) | "\(.Role) \(.State)"')
  [[ $role == *"streaming"* ]] && break
  sleep 2
done
pgctl list
note "кластер снова из двух узлов: мастер $NEW, реплика $LEADER"
