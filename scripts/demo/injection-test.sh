#!/usr/bin/env bash
# =====================================================================
#  Проверка защиты от инъекций на живой системе.
#  Атакуем каждый параметр, который принимает API: тело JSON, путь, cookie.
#  Ожидание: ни одного ответа 500, ни одного «успеха» атаки, данные в БД целы,
#  полезная нагрузка, если сохранена, хранится как обычный текст.
#  Запуск: bash scripts/demo/injection-test.sh
#  (автоматический сканер — scripts/demo/sqlmap-test.sh)
# =====================================================================
source "$(dirname "$0")/lib.sh"
admin_login
STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
PASS=0; FAIL=0

# probe ОЖИДАЕМЫЙ_КОД МЕТОД ПУТЬ [ТЕЛО] — описание
probe() {
  local expect=$1 method=$2 path=$3 body=${4:-} desc=$5 code resp
  if [[ -n $body ]]; then resp=$(api -w '\n%{http_code}' -X "$method" "$BASE$path" -d "$body")
  else resp=$(api -w '\n%{http_code}' -X "$method" "$BASE$path"); fi
  code=${resp##*$'\n'}; resp=${resp%$'\n'*}
  if [[ $code == "$expect" ]]; then PASS=$((PASS + 1)); mark="${G}OK${N}"; else FAIL=$((FAIL + 1)); mark="${R}FAIL${N}"; fi
  printf '  %-4b %s  %-44s %s\n' "$mark" "$code" "$desc" "$(echo "$resp" | jq -r '.detail // empty' 2>/dev/null | cut -c1-70)"
}

step "1. SQL-инъекции во входе и регистрации"
probe 422 POST /api/auth/login '{"email":"admin@example.com'"'"' OR '"'"'1'"'"'='"'"'1","password":"anything123"}' "email: admin@example.com' OR '1'='1"
probe 422 POST /api/auth/login '{"email":"x'"'"' UNION SELECT 1,email,role,password_hash FROM users--@a.ru","password":"anything123"}' "email: ' UNION SELECT … FROM users--"
probe 401 POST /api/auth/login '{"email":"ui-boris@example.com","password":"'"'"' OR '"'"'1'"'"'='"'"'1'"'"' --"}' "пароль: ' OR '1'='1' -- (обход входа)"
probe 422 POST /api/auth/register '{"email":"a@b.ru'"'"'); DROP TABLE users;--","password":"anything12345"}' "email: '); DROP TABLE users;--"
note "пароль никогда не попадает в SQL: в БД ищется только email, пароль сверяется с хэшем argon2"

step "2. Инъекции в путь и в типы JSON"
probe 422 GET "/api/events/1%20OR%201=1" "" "путь: /events/1 OR 1=1"
probe 422 GET "/api/events/1;DROP%20TABLE%20events" "" "путь: /events/1;DROP TABLE events"
probe 422 GET "/api/bookings/x'%20OR%20'1'='1" "" "путь: /bookings/x' OR '1'='1"
probe 422 POST /api/events/1/holds '{"row":"1 OR 1=1","seat":1}' "row: \"1 OR 1=1\" (строка вместо числа)"
probe 422 POST /api/events/1/holds '{"row":{"$gt":0},"seat":1}' 'row: {"$gt":0} (NoSQL-инъекция)'
probe 422 POST /api/bookings '{"booking_id":"x'"'"' OR 1=1--","event_id":1,"seats":[{"row":1,"seat":1}]}' "booking_id: x' OR 1=1--"

step "3. Инъекция команд Redis через перевод строки (CRLF)"
probe 422 POST /api/auth/login '{"email":"a@b.ru\r\nFLUSHALL","password":"anything123"}' 'email: "a@b.ru\r\nFLUSHALL"'
note "ключи Redis строятся из проверенных значений, протокол Redis передаёт аргументы с длиной — команду не внедрить"

step "4. Хранимая инъекция: администратор сохраняет SQL и HTML/JS в названии события"
TITLE="Концерт'); DROP TABLE events; --"
VENUE="<script>alert('XSS')</script><img src=x onerror=alert(1)>"
BEFORE=$(docker exec pg1 psql -U postgres -d tickets -Atc "select count(*) from events" 2>/dev/null || docker exec pg2 psql -U postgres -d tickets -Atc "select count(*) from events")
EV=$(api -X POST "$BASE/api/admin/events" -d "$(jq -nc --arg t "$TITLE" --arg v "$VENUE" \
  '{title: $t, venue: $v, starts_at: "2027-06-01T19:00:00+03:00", price_rub: 1, rows: 1, seats_per_row: 1}')" | jq -r .id)
echo "    событие #$EV создано, в БД сохранено:"
docker exec pg1 psql -U postgres -d tickets -c "select id, title, venue from events where id = $EV" 2>/dev/null \
  || docker exec pg2 psql -U postgres -d tickets -c "select id, title, venue from events where id = $EV"
echo "    через API отдаётся как обычная строка:"
api "$BASE/api/events/$EV" | jq -c '{id, title, venue}'
AFTER=$(docker exec pg1 psql -U postgres -d tickets -Atc "select count(*) from events" 2>/dev/null || docker exec pg2 psql -U postgres -d tickets -Atc "select count(*) from events")
api -o /dev/null -X DELETE "$BASE/api/admin/events/$EV"
note "событий было $BEFORE, после атаки $AFTER (+1 тестовое, удалено) — таблица events цела"
note "в браузере такая строка выводится через textContent как текст (проверка — tests/ui_test.py, шаг XSS)"

step "5. Ошибки сервера за время проверки"
E500=$(( $(docker logs --since "$STARTED" api-1 2>&1 | grep -c ' -> 5[0-9][0-9] ' || true) + $(docker logs --since "$STARTED" api-2 2>&1 | grep -c ' -> 5[0-9][0-9] ' || true) ))   # grep -c при 0 совпадений возвращает код 1
echo "    ответов 5xx в логах API: $E500"

echo
echo "${B}итого: ${G}$PASS атак отбито как ожидалось${N}${B}, ${R}$FAIL неожиданных ответов${N}"
