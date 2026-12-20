#!/usr/bin/env bash
# =====================================================================
#  Этап 4.5: что будет, если запретить нужное легитимное правило.
#  Удаляем правило worker-mq (worker -> RabbitMQ):
#    - воркер теряет связь с брокером, в логах ошибки подключения;
#    - новые брони остаются в статусе PENDING и копятся в очереди;
#    - пакеты видны в журнале firewall как MICROSEG-DROP.
#  Затем возвращаем правило — воркер переподключается и обрабатывает очередь.
#  Запуск: bash scripts/demo/firewall-break.sh   (NO_PAUSE=1 — без пауз)
# =====================================================================
source "$(dirname "$0")/lib.sh"
admin_login
reset_demo_bookings 4      # прошлые демо-брони не копятся (лимит 6 мест на событие)

step "1. Сейчас всё работает: создаём бронь, воркер подтверждает её"
make_bookings 1
sleep 3
note "брони в БД: $(bookings_by_status | tr '\n' ' ')"
pause

step "2. Запрещаем легитимный поток worker -> RabbitMQ: firewall/fw.sh break worker-mq"
BROKEN_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
trap "bash firewall/fw.sh apply" EXIT
bash firewall/fw.sh break worker-mq
pause

step "3. Создаём новые брони — они остаются в статусе PENDING"
make_bookings 2
sleep 5
note "брони в БД: $(bookings_by_status | tr '\n' ' ')"
note "очередь: $(queue_info bookings.process | jq -r '"сообщений в bookings.process: \(.messages)"')"

step "4. Ошибки в логах воркера (обрыв обнаруживается по таймауту heartbeat, ~30 с)"
for _ in $(seq 1 45); do
  docker logs --since "$BROKEN_AT" worker 2>&1 | grep -qE 'lost|unavailable|error' && break
  printf '.'; sleep 2
done
echo
docker logs --since "$BROKEN_AT" worker 2>&1 | tail -n 6

step "5. Журнал firewall: заблокированные пакеты"
bash firewall/fw.sh log 2 | tail -n 8
pause

step "6. Возвращаем правило: firewall/fw.sh apply"
bash firewall/fw.sh apply
for _ in $(seq 1 30); do
  left=$(queue_info bookings.process | jq -r '.messages // 0')
  [[ $left == 0 ]] && break
  sleep 2
done
note "брони в БД: $(bookings_by_status | tr '\n' ' ')"
docker logs --since 60s worker 2>&1 | grep -E 'consuming|CONFIRMED' | tail -n 4
