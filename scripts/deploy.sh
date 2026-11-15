#!/usr/bin/env bash
# =====================================================================
#  Деплой с ноутбука на сервер (запускать из Git Bash / Linux / macOS):
#     ./scripts/deploy.sh [ssh-хост]        (по умолчанию — хост hlsec из ~/.ssh/config)
#
#  1. упаковывает исходники (без секретов, сертификатов и бэкапов)
#  2. передаёт их на сервер по SSH в /opt/tickets
#  3. запускает на сервере scripts/server/up.sh: сборка образов,
#     firewall, docker compose up, ожидание healthcheck
# =====================================================================
set -euo pipefail
HOST="${1:-hlsec}"
DEST=/opt/tickets
cd "$(dirname "$0")/.."

echo "==> Отправка исходников на ${HOST}:${DEST}"
tar -czf - \
  --exclude=./.git --exclude=./.env --exclude=./certs --exclude=./acme --exclude=./backups \
  --exclude='__pycache__' --exclude='*.md' --exclude=./docs \
  . | ssh "$HOST" "mkdir -p ${DEST} && tar -xzf - --no-same-owner -C ${DEST}"

echo "==> Сборка и запуск на сервере"
ssh "$HOST" "bash ${DEST}/scripts/server/up.sh"
