#!/bin/sh
# Все узлы кластера RabbitMQ должны иметь одинаковый Erlang cookie (общий секрет
# межузлового взаимодействия). Берём его из переменной окружения, кладём в файл с правами 400.
set -eu
umask 077
printf '%s' "${RABBITMQ_COOKIE}" > /var/lib/rabbitmq/.erlang.cookie
chown rabbitmq:rabbitmq /var/lib/rabbitmq/.erlang.cookie
chmod 400 /var/lib/rabbitmq/.erlang.cookie
printf '%s\n' '[rabbitmq_management,rabbitmq_prometheus].' > /etc/rabbitmq/enabled_plugins
chown rabbitmq:rabbitmq /etc/rabbitmq/enabled_plugins
chmod 644 /etc/rabbitmq/enabled_plugins
exec docker-entrypoint.sh rabbitmq-server
