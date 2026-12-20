#!/usr/bin/env bash
# =====================================================================
#  Этап 5.2: отказоустойчивость брокера сообщений (кластер RabbitMQ, quorum-очереди)
#   1. кластер из 3 узлов, очередь bookings.process реплицирована на все три
#   2. останавливаем воркер — новые брони копятся в очереди
#   3. аварийно убиваем узел-лидер очереди (SIGKILL)
#   4. оставшиеся 2 узла (большинство) выбирают нового лидера; сообщения не потеряны,
#      приложение продолжает принимать брони (переподключается к живому узлу)
#   5. запускаем воркер — он разбирает накопившуюся очередь
#   6. возвращаем убитый узел — он снова входит в кластер
#  Запуск: bash scripts/demo/mq-failover.sh   (NO_PAUSE=1 — без пауз)
# =====================================================================
source "$(dirname "$0")/lib.sh"
admin_login
reset_demo_bookings 4      # прошлые демо-брони не копятся (лимит 6 мест на событие)

leader_container() { queue_info bookings.process | jq -r '.leader' | sed 's/rabbit@//'; }
queue_line() {
  queue_info bookings.process | jq -r \
    '"очередь bookings.process: сообщений=\(.messages // 0), лидер=\(.leader), реплики=\(.members | join(", ")), в строю=\(.online | join(", "))"'
}

step "1. Кластер RabbitMQ и quorum-очередь"
rmqctl rabbitmqctl cluster_status --formatter json | jq -r '"узлы кластера: \(.disk_nodes | join(", "))\nработают:      \(.running_nodes | join(", "))"'
queue_line
pause

step "2. Останавливаем воркер — сообщения будут накапливаться в очереди"
trap 'docker start worker >/dev/null' EXIT
docker stop worker >/dev/null
make_bookings 3
sleep 1
queue_line
LEADER=$(leader_container)
pause

step "3. Аварийно убиваем узел-лидер очереди: docker kill $LEADER"
T0=$(now)
[[ "$LEADER" =~ ^rmq[123]$ ]]
trap 'docker start "$LEADER" worker >/dev/null' EXIT
docker kill "$LEADER" >/dev/null
note "узел $LEADER убит в $(date +%T)"

step "4. Ждём выбора нового лидера среди оставшихся узлов"
while :; do
  NEW=$(leader_container 2>/dev/null || true)
  if [[ -n $NEW && $NEW != "$LEADER" && $NEW != null ]]; then break; fi
  printf '.'; sleep 0.5
done
T1=$(now)
echo
note "новый лидер: $NEW, переключение заняло $(elapsed "$T0" "$T1") с"
queue_line
note "все 3 сообщения на месте — они были записаны на большинство узлов ДО подтверждения издателю"

step "5. Приложение продолжает принимать брони (API переподключается к живому узлу)"
make_bookings 2
sleep 1
queue_line
pause

step "6. Запускаем воркер — он разбирает накопившуюся очередь"
docker start worker >/dev/null
for _ in $(seq 1 30); do
  left=$(queue_info bookings.process | jq -r '.messages // 0')
  [[ $left == 0 ]] && break
  echo "    в очереди осталось: $left"; sleep 2
done
queue_line
note "брони в БД: $(bookings_by_status | tr '\n' ' ')"
docker logs --since 60s worker 2>&1 | grep -E 'CONFIRMED|consuming' | tail -6
pause

step "7. Возвращаем узел $LEADER — он снова входит в кластер и догоняет реплику очереди"
docker start "$LEADER" >/dev/null
for _ in $(seq 1 40); do
  online=$(queue_info bookings.process | jq -r '.online | length')
  [[ $online == 3 ]] && break
  sleep 3
done
queue_line
