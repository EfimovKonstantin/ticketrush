#!/usr/bin/env bash
# Сборка и запуск всей системы на сервере. Идемпотентно — можно запускать повторно
# (так же выполняется обновление после изменения кода).
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT=$(pwd)

echo "==> [1/7] Секреты (.env)"
if [[ ! -f .env ]]; then
  bash scripts/server/gen-env.sh > .env
  echo "    создан новый .env со случайными паролями"
fi
chmod 600 .env
bash scripts/server/monitor-env.sh
set -a; . ./.env; set +a

echo "==> [2/7] TLS-сертификат"
if [[ ! -f certs/server.crt ]]; then
  # временный самоподписанный — чтобы nginx стартовал; на шаге 7 его заменит Let's Encrypt
  mkdir -p certs
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
    -subj "/CN=${DOMAIN:-$PUBLIC_HOST}" -addext "subjectAltName=IP:${PUBLIC_HOST}${DOMAIN:+,DNS:$DOMAIN}" \
    -keyout certs/server.key -out certs/server.crt 2>/dev/null
  echo "    выпущен самоподписанный сертификат для ${DOMAIN:-$PUBLIC_HOST}"
fi
chown 101:101 certs/server.key && chmod 600 certs/server.key && chmod 644 certs/server.crt   # 101 = nginx
mkdir -p acme && chmod 755 acme

echo "==> [3/7] Каталог резервных копий"
mkdir -p backups && chown 999:999 backups && chmod 700 backups   # 999 = postgres

echo "==> [4/7] Firewall между сервисами"
bash firewall/fw.sh apply
cat > /etc/systemd/system/tickets-firewall.service <<EOF
[Unit]
Description=TicketRush microsegmentation firewall (MICROSEG chain)
# Правила должны появиться ДО запуска контейнеров (Docker поднимает их сразу при старте),
# иначе после перезагрузки было бы окно, когда сервисы работают без микросегментации
Before=docker.service
After=systemd-modules-load.service systemd-sysctl.service

[Service]
Type=oneshot
ExecStart=/usr/bin/bash ${ROOT}/firewall/fw.sh apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now tickets-firewall.service >/dev/null 2>&1   # --now: юнит активен сразу, а не только после перезагрузки

echo "==> [5/7] Сборка образов"
docker compose build

echo "==> [6/7] Запуск контейнеров"
bash scripts/server/install-splunk.sh
docker compose up -d --remove-orphans
bash scripts/server/access.sh
bash scripts/server/logs.sh

echo "==> Ожидание готовности сервисов (healthcheck)"
for _ in $(seq 1 60); do
  pending=$(docker compose ps --format json | jq -r 'select(.Health != "" and .Health != "healthy") | .Name' | tr '\n' ' ')
  [[ -z $pending ]] && break
  echo "    ещё не готовы: $pending"
  sleep 5
done
[[ -z $pending ]] || { echo "Healthcheck timeout: $pending" >&2; exit 1; }
docker compose ps --format 'table {{.Name}}\t{{.Status}}'

echo "==> [7/7] Сертификат Let's Encrypt"
if [[ -n ${DOMAIN:-} ]]; then
  bash scripts/server/tls.sh || echo "    ВНИМАНИЕ: сертификат не получен (DNS указывает на сервер?), работает самоподписанный"
else
  echo "    DOMAIN не задан в .env — остаётся самоподписанный сертификат"
fi
echo
echo "Готово: https://${DOMAIN:-$PUBLIC_HOST}/"
