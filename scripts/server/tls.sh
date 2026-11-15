#!/usr/bin/env bash
# Сертификат Let's Encrypt для домена из .env (DOMAIN).
#
#   bash scripts/server/tls.sh           выпустить (или продлить, если пора) и установить в nginx
#   bash scripts/server/tls.sh install   только установить уже выпущенный (вызывается хуком certbot)
#
# Владение доменом подтверждается по HTTP-01: certbot кладёт файл в ./acme, nginx отдаёт его
# по http://<домен>/.well-known/acme-challenge/. Продление — systemd-таймер certbot (2 раза в сутки,
# за 30 дней до истечения); после продления хук копирует сертификат в ./certs и перечитывает
# конфигурацию nginx (SIGHUP) без разрыва соединений.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT=$(pwd)
set -a; . ./.env; set +a
: "${DOMAIN:?в .env не задан DOMAIN}"
LIVE=/etc/letsencrypt/live/$DOMAIN

install_cert() {
  [[ -f $LIVE/fullchain.pem ]] || { echo "    сертификата для $DOMAIN ещё нет"; return 1; }
  if ! cmp -s "$LIVE/fullchain.pem" certs/server.crt; then
    install -m 644 -o root -g root "$LIVE/fullchain.pem" certs/server.crt
    install -m 600 -o 101 -g 101 "$LIVE/privkey.pem" certs/server.key   # 101 = nginx
    if [[ -n $(docker ps -q -f name='^frontend$') ]]; then
      docker kill -s HUP frontend >/dev/null                              # nginx перечитывает сертификат
    fi
  fi
  echo "    сертификат Let's Encrypt для $DOMAIN, действует до $(openssl x509 -enddate -noout -in certs/server.crt | cut -d= -f2)"
}

if [[ ${1:-} == install ]]; then install_cert; exit; fi

if ! command -v certbot >/dev/null; then
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot >/dev/null 2>&1
fi

mkdir -p acme /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/tickets.sh <<EOF
#!/bin/sh
exec /usr/bin/bash $ROOT/scripts/server/tls.sh install
EOF
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/tickets.sh

# --keep-until-expiring: если действующий сертификат ещё не пора продлевать — ничего не делает
certbot certonly --webroot -w "$ROOT/acme" -d "$DOMAIN" \
  --non-interactive --agree-tos --register-unsafely-without-email \
  --key-type ecdsa --keep-until-expiring -q
install_cert
