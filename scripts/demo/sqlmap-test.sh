#!/usr/bin/env bash
# =====================================================================
#  Автоматический поиск SQL-инъекций: sqlmap (sqlmap.org) против своего же API.
#  Запускается в контейнере в сети edge с IP тестового стенда 10.10.1.99
#  (nginx не ограничивает его частоту запросов — иначе сканер упрётся в 429).
#  Проверяются все параметры, которые доходят до SQL: путь, JSON-тело
#  (включая свободный текст title/venue), cookie сессии, заголовки.
#  Вход и регистрацию sqlmap не проверить — их защищают лимиты по аккаунту
#  (почти каждый запрос получит 429); они проверены вручную в injection-test.sh.
#  Cookie сессии (--skip) не атакуется: её значение хэшируется SHA-256 и в SQL не попадает,
#  а подмена только выбивает сканер из сессии (401).
#  Запуск: bash scripts/demo/sqlmap-test.sh   (≈ 3–5 минут)
# =====================================================================
source "$(dirname "$0")/lib.sh"
admin_login
TOKEN=$(awk '$6 == "__Host-sid" {print $7}' "$JAR")
T=https://10.10.1.10:8443

# тестовое событие (его поля title/venue sqlmap будет атаковать через PUT) и бронь администратора
EV=$(api -X POST "$BASE/api/admin/events" \
  -d '{"title":"Тест sqlmap","venue":"Зал","starts_at":"2027-05-01T19:00:00+03:00","price_rub":100,"rows":1,"seats_per_row":1}' | jq -r .id)
BID=$(api "$BASE/api/bookings" | jq -r '.[0].id // empty')
[[ -n $BID ]] || BID=00000000-0000-0000-0000-000000000000

step "sqlmap 1.10.11: --level=3 (параметры + cookie + User-Agent/Referer), --risk=1 (без разрушающих проверок), СУБД PostgreSQL"
note "цели: GET /api/events/{id}, GET /api/events/{id}/seats, PUT /api/admin/events/{id} (JSON), GET /api/bookings/{id}"

docker run --rm --network tickets_edge --ip 10.10.1.99 -e TOKEN="$TOKEN" -e T="$T" -e EV="$EV" -e BID="$BID" \
  python:3.13.18-slim-trixie@sha256:e48f59cdba69a3cbd9ed2cf0f348d90d45a8d350d98134cf1070bc106ee9ed90 bash -c '
  pip install -q --root-user-action=ignore sqlmap==1.10.11 >/dev/null 2>&1
  S="sqlmap --batch --flush-session --dbms=PostgreSQL --level=3 --risk=1 --threads=4 --disable-coloring"
  echo "### GET /api/events/1   (точка инъекции — id в пути)"
  $S -u "$T/api/events/1*"
  echo "### GET /api/events/1/seats   (id в пути, гость)"
  $S -u "$T/api/events/1*/seats"
  echo "### PUT /api/admin/events/$EV   (JSON: title, venue, starts_at, price_rub; cookie администратора)"
  $S -u "$T/api/admin/events/$EV" --method PUT -H "Content-Type: application/json" \
     --cookie "__Host-sid=$TOKEN" --skip=__Host-sid \
     --data "{\"title\":\"Тест sqlmap\",\"venue\":\"Зал\",\"starts_at\":\"2027-05-01T19:00:00+03:00\",\"price_rub\":100}"
  echo "### GET /api/bookings/<uuid>   (uuid в пути; cookie)"
  $S -u "$T/api/bookings/$BID*" --cookie "__Host-sid=$TOKEN" --skip=__Host-sid
' 2>&1 | sed "s/$TOKEN/<токен>/g" \
  | grep -E '^###|sqlmap/|testing (URL|connection)|heuristic|does not seem to be injectable|is vulnerable|appears to be .*injectable|might be injectable|all tested parameters|CRITICAL|identified the following'

api -o /dev/null -X DELETE "$BASE/api/admin/events/$EV"
api -o /dev/null -X POST "$BASE/api/auth/logout"      # сессия, переданная сканеру, больше не действует
note "тестовое событие удалено, сессия сканера закрыта"
