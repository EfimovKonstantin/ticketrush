# Замена и отзыв сертификата Let’s Encrypt

Выполняйте команды в одной сессии Bash от root из каталога с `docker-compose.yml`. При утечке ключа сначала закройте посторонний доступ и работайте с доверенного хоста. До запуска скрипта сохраните старый сертификат по инструкции ниже.

## Подготовка

```bash
set -o pipefail
. ./.env
LIVE="/etc/letsencrypt/live/${DOMAIN:?Задайте DOMAIN в .env}"
docker compose ps frontend
docker exec frontend nginx -t
```

Для HTTP-01 домен должен вести на сервер, а порт 80 быть доступен из интернета. Compose публикует только IPv4. Проверьте также запись AAAA, если она есть. nginx на порту 8080 отдаёт `/.well-known/acme-challenge/` из каталога `./acme`, смонтированного в `/var/www/acme`. Остальные HTTP-запросы получают перенаправление на HTTPS (443 → 8443).

## Плановая замена

```bash
mkdir -p certs
bash scripts/server/tls.sh
```

Скрипт устанавливает Certbot при необходимости, создаёт обработчик продления и запрашивает сертификат ECDSA. Флаг `--keep-until-expiring` сохраняет действующий сертификат, пока не подошёл срок продления. Для досрочной замены выполните процедуру ниже без шага отзыва, если ключ в безопасности.

Если сертификат уже выпущен, для установки достаточно `bash scripts/server/tls.sh install`. Скрипт сравнивает только `fullchain.pem` и `certs/server.crt`. При различии он копирует цепочку в `server.crt` (root:root, 0644), а `privkey.pem` в `certs/server.key` (101:101, 0600) и отправляет HUP работающему контейнеру `frontend`. nginx читает оба файла из `/etc/nginx/certs`.

## Досрочная замена и отзыв при утечке ключа

1. Выполните `certbot certificates`. Убедитесь, что имя сертификата совпадает с `$DOMAIN`, а путь ведёт в `$LIVE`. При суффиксе вроде `-0001` остановитесь и согласуйте пути со скриптом. Сохраните отдельную копию публичного сертификата, поскольку при продлении ссылки в `live` изменятся.

```bash
OLD=$(mktemp -d) && cp -L "$LIVE/cert.pem" "$OLD/old.pem"
openssl x509 -in "$OLD/old.pem" -noout -subject -serial -fingerprint -sha256
```

2. Убедитесь, что сохранён именно затронутый сертификат. Запросите новый ключ и установите новую пару. При ошибке выпуска не запускайте установку старой пары.

```bash
certbot renew --cert-name "$DOMAIN" --webroot -w "$PWD/acme" \
  --force-renewal --new-key --key-type ecdsa &&
  bash scripts/server/tls.sh install
```

3. Проверьте HTTPS по разделу ниже. Убедитесь, что хеши публичных ключей различаются и обе команды завершились успешно.

```bash
openssl x509 -in "$OLD/old.pem" -pubkey -noout | openssl dgst -sha256
openssl x509 -in "$LIVE/cert.pem" -pubkey -noout | openssl dgst -sha256
```

4. При компрометации без промедления отзовите старый сертификат через учётную запись Certbot, которая его выпустила. Если замена затягивается, отзовите скомпрометированный сертификат сразу, даже если HTTPS временно станет недоступен. Используйте сохранённый файл. После замены `--cert-name "$DOMAIN"` для отзыва укажет на новый сертификат.

```bash
certbot revoke --cert-path "$OLD/old.pem" --reason keycompromise --no-delete-after-revoke
```

Проверьте подтверждение отзыва от Certbot. Повторите отзыв для остальных действующих сертификатов с тем же скомпрометированным ключом. Сохраните конфигурацию продления нового сертификата.

## Проверка после замены

```bash
docker exec frontend nginx -t
cmp "$LIVE/fullchain.pem" certs/server.crt
cmp -s "$LIVE/privkey.pem" certs/server.key && echo 'Ключ совпадает'
openssl x509 -in certs/server.crt -noout -serial -dates -fingerprint -sha256
openssl s_client -connect "$DOMAIN:443" -servername "$DOMAIN" \
  -verify_hostname "$DOMAIN" -verify_return_error </dev/null |
  openssl x509 -noout -serial -dates -fingerprint -sha256
```

Ожидаются успешная проверка конфигурации, совпадение файлов и отсутствие ошибок проверки цепочки и имени. Серийный номер и отпечаток с порта 443 должны совпадать с локальными, а после перевыпуска отличаться от старых.

Если цепочка совпадает, повторный `install` пропустит и ключ, и HUP. При несовпадении ключа восстановите его из проверенного нового выпуска. Если nginx продолжает отдавать старый сертификат, проверьте журналы и повторите перезагрузку после исправления.

```bash
install -m 600 -o 101 -g 101 "$LIVE/privkey.pem" certs/server.key  # только при несовпадении
docker logs --tail 50 frontend
docker exec frontend nginx -t && docker kill -s HUP frontend
```

Повторите проверку HTTPS. При ошибке применения конфигурации nginx может продолжить работу со старым сертификатом.

## Автообновление

Проверки запускает системный таймер Certbot. Скрипт сам таймер не включает. Расписание смотрите на хосте, срок продления определяет Certbot.

```bash
systemctl list-timers --all certbot.timer
systemctl is-active certbot.timer
cat /etc/letsencrypt/renewal-hooks/deploy/tickets.sh
certbot renew --cert-name "$DOMAIN" --dry-run
journalctl -u certbot.service -n 50 --no-pager
```

Если установленный таймер выключен, выполните `systemctl enable --now certbot.timer`. После успешного продления обработчик `tickets.sh` запускает `tls.sh install` по абсолютному пути. После переноса проекта заново запустите `bash scripts/server/tls.sh`. Пробное продление по умолчанию пропускает обработчики установки. После реального продления проверьте сертификат на порту 443.

## Официальные источники

- [Certbot — выпуск, продление, обработчики и параметры отзыва](https://eff-certbot.readthedocs.io/en/stable/using.html)
- [Let’s Encrypt — отзыв при компрометации ключа](https://letsencrypt.org/docs/revoking/)
- [nginx — проверка конфигурации](https://nginx.org/en/docs/switches.html) и [обработка HUP](https://nginx.org/en/docs/control.html)
- [OpenSSL — проверка TLS через s_client](https://docs.openssl.org/3.0/man1/openssl-s_client/)
