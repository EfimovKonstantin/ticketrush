#!/usr/bin/env bash
# Генерирует .env со случайными секретами (выполняется на сервере один раз).
# Каждому сервису — свой пароль: компрометация одного не даёт доступа к остальным.
set -euo pipefail
secret() { openssl rand -hex 24; }
cat <<EOF
# Сгенерировано $(date -Is). Хранить в секрете (chmod 600), в git не коммитить!
PUBLIC_HOST=${PUBLIC_HOST:-83.141.89.52}
# домен для сертификата Let's Encrypt (пусто — только самоподписанный)
DOMAIN=${DOMAIN-ticketrush.mooo.com}

ADMIN_EMAIL=admin@example.com
ADMIN_PASSWORD=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-16)
# администрирование — только с самого сервера / через SSH-туннель (10.10.1.0/24) и с адреса сервера;
# свой адрес можно добавить через запятую, например: ,203.0.113.7/32
ADMIN_ALLOWED_NETWORKS=10.10.1.0/24,${PUBLIC_HOST:-83.141.89.52}/32

PG_SUPERUSER_PASSWORD=$(secret)
PG_REPLICATION_PASSWORD=$(secret)
PATRONI_API_PASSWORD=$(secret)
PG_OWNER_PASSWORD=$(secret)
PG_API_PASSWORD=$(secret)
PG_WORKER_PASSWORD=$(secret)
PG_BACKUP_PASSWORD=$(secret)

REDIS_ADMIN_PASSWORD=$(secret)
REDIS_APP_PASSWORD=$(secret)

RMQ_ERLANG_COOKIE=$(secret)
RMQ_ADMIN_PASSWORD=$(secret)
RMQ_API_PASSWORD=$(secret)
RMQ_WORKER_PASSWORD=$(secret)
RMQ_NOTIFIER_PASSWORD=$(secret)

CACHE_ENABLED=true
EOF
