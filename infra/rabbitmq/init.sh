#!/bin/sh
# Однократная настройка RabbitMQ через HTTP API (контейнер rmq-init):
#   - виртуальный хост tickets
#   - отдельный пользователь для каждого сервиса с минимальными правами
#   - exchanges, quorum-очереди, dead-letter очередь, привязки
set -eu
API="http://rmq1:15672/api"
AUTH="admin:${RMQ_ADMIN_PASSWORD}"
VH=tickets

req() { # метод путь [json]
  if [ $# -ge 3 ]; then
    curl -fsS -u "$AUTH" -X "$1" -H 'content-type: application/json' -d "$3" "$API$2"
  else
    curl -fsS -u "$AUTH" -X "$1" "$API$2"
  fi
}

echo "rmq-init: waiting for 3 running cluster nodes"
i=0
while :; do
  n=$(curl -fsS -u "$AUTH" "$API/nodes" 2>/dev/null | jq '[.[] | select(.running)] | length' 2>/dev/null || echo 0)
  [ "${n:-0}" -ge 3 ] && break
  i=$((i + 1)); [ $i -ge 90 ] && { echo "cluster not ready"; exit 1; }
  echo "  nodes running: ${n:-0}/3"; sleep 2
done

echo "rmq-init: vhost and users"
req PUT "/vhosts/$VH" '{"description":"TicketRush"}'
req PUT /users/api      "{\"password\":\"${RMQ_API_PASSWORD}\",\"tags\":\"\"}"
req PUT /users/worker   "{\"password\":\"${RMQ_WORKER_PASSWORD}\",\"tags\":\"\"}"
req PUT /users/notifier "{\"password\":\"${RMQ_NOTIFIER_PASSWORD}\",\"tags\":\"\"}"
req PUT "/permissions/$VH/admin" '{"configure":".*","write":".*","read":".*"}'
# Права: configure — создавать/удалять объекты, write — публиковать, read — читать из очереди
#   api      может ТОЛЬКО публиковать в exchange bookings
#   worker   читает bookings.process, публикует в notifications
#   notifier только читает notifications.email
req PUT "/permissions/$VH/api"      '{"configure":"^$","write":"^bookings$","read":"^$"}'
req PUT "/permissions/$VH/worker"   '{"configure":"^$","write":"^notifications$","read":"^bookings\\.process$"}'
req PUT "/permissions/$VH/notifier" '{"configure":"^$","write":"^$","read":"^notifications\\.email$"}'

echo "rmq-init: exchanges, queues, bindings"
req PUT "/exchanges/$VH/bookings"      '{"type":"direct","durable":true}'
req PUT "/exchanges/$VH/notifications" '{"type":"fanout","durable":true}'
req PUT "/exchanges/$VH/dlx"           '{"type":"fanout","durable":true}'

# quorum-очереди: реплики на 3 узлах; после 5 неудачных доставок сообщение уходит в dead-letters
req PUT "/queues/$VH/bookings.process" \
  '{"durable":true,"arguments":{"x-queue-type":"quorum","x-quorum-initial-group-size":3,"x-delivery-limit":5,"x-dead-letter-exchange":"dlx"}}'
req PUT "/queues/$VH/notifications.email" \
  '{"durable":true,"arguments":{"x-queue-type":"quorum","x-quorum-initial-group-size":3,"x-delivery-limit":5,"x-dead-letter-exchange":"dlx"}}'
req PUT "/queues/$VH/dead-letters" \
  '{"durable":true,"arguments":{"x-queue-type":"quorum","x-quorum-initial-group-size":3}}'

req POST "/bindings/$VH/e/bookings/q/bookings.process"         '{"routing_key":"booking.created"}'
req POST "/bindings/$VH/e/notifications/q/notifications.email" '{"routing_key":""}'
req POST "/bindings/$VH/e/dlx/q/dead-letters"                  '{"routing_key":""}'

# Встроенного пользователя guest не оставляем
curl -s -o /dev/null -u "$AUTH" -X DELETE "$API/users/guest" || true
echo "rmq-init: done"
