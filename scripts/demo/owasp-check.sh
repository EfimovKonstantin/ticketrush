#!/usr/bin/env bash
# =====================================================================
#  Проверка исправлений по итогам ревью OWASP Top 10: каждая находка — атака
#  на живую систему и ожидаемый безопасный результат.
#  Запуск на сервере: bash scripts/demo/owasp-check.sh
#  (проверки «снаружи» — вход администратора с чужого адреса, CSRF — делаются с ноутбука)
# =====================================================================
source "$(dirname "$0")/lib.sh"
admin_login
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ${G}OK${N}   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  ${R}FAIL${N} $*"; }
check() { if [[ $1 == "$2" ]]; then ok "$3 → $1"; else bad "$3 → $1 (ожидалось $2)"; fi; }
rc() { docker exec -e REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis redis-cli --user admin "$@"; }
psql_leader() { docker exec pg1 psql -U postgres -d tickets -Atc "$1" 2>/dev/null || docker exec pg2 psql -U postgres -d tickets -Atc "$1"; }
U=/tmp/owasp-user.cookies; rm -f "$U"
user() { curl -sk -b "$U" -c "$U" -H 'Content-Type: application/json' "$@"; }
jq -nc '{email: "ui-boris@example.com", password: env.UI_TEST_PASSWORD}' | user -o /dev/null -X POST "$BASE/api/auth/login" --data-binary @-
EV=3   # зал 6 x 10

step "A06 Insecure Design: лимит «6 мест на покупателя» нельзя обойти"
note "30 ПАРАЛЛЕЛЬНЫХ запросов на удержание разных мест от одного покупателя:"
codes=$(seq 1 30 | xargs -P 30 -I{} sh -c 'r=$(( ({} - 1) / 10 + 1 )); s=$(( ({} - 1) % 10 + 1 )); curl -sk -o /dev/null -w "%{http_code}\n" -b '"$U"' -H "Content-Type: application/json" -X POST '"$BASE"'/api/events/'"$EV"'/holds -d "{\"row\":$r,\"seat\":$s}"' | sort | uniq -c | tr '\n' ' ')
echo "    ответы: $codes"
held=$(user "$BASE/api/events/$EV/seats" | jq '.mine | length')
check "$held" 6 "удержано мест"
note "цикл «удержал 6 → купил → удерживаю ещё»:"
SEATS=$(user "$BASE/api/events/$EV/seats" | jq -c '[.mine[] | {row: .[0], seat: .[1]}]')
BID=$(cat /proc/sys/kernel/random/uuid)
check "$(user -o /dev/null -w '%{http_code}' -X POST "$BASE/api/bookings" -d "{\"booking_id\":\"$BID\",\"event_id\":$EV,\"seats\":$SEATS}")" 202 "бронь на 6 мест"
check "$(user -o /dev/null -w '%{http_code}' -X POST "$BASE/api/events/$EV/holds" -d '{"row":6,"seat":10}')" 409 "ещё одно место на то же событие"
sleep 2; user -o /dev/null -X DELETE "$BASE/api/bookings/$BID"      # отменяем тестовую бронь

step "A07: перебор пароля блокирует только атакующий адрес, а не владельца аккаунта"
note "атакующий (адрес 10.10.1.99) подбирает пароль покупателя ui-anna — 7 попыток:"
codes=$(docker run --rm --network tickets_edge --ip 10.10.1.99 --entrypoint sh tickets/tools:latest -c \
  'for i in 1 2 3 4 5 6 7; do curl -sk -o /dev/null -w "%{http_code} " -H "Content-Type: application/json" -X POST https://10.10.1.10:8443/api/auth/login -d "{\"email\":\"ui-anna@example.com\",\"password\":\"wrong-$i-password\"}"; done')
check "$codes" "401 401 401 401 401 429 429 " "ответы атакующему"
A=/tmp/owasp-anna.cookies; rm -f "$A"
check "$(jq -nc '{email: "ui-anna@example.com", password: env.UI_TEST_PASSWORD}' | curl -sk -c "$A" -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -X POST "$BASE/api/auth/login" --data-binary @-)" 200 "владелец аккаунта со своего адреса входит"
note "вход администратора с чужого адреса проверяется отдельно — с ноутбука"
rc --scan --pattern 'rl:fail:ui-anna*' | xargs -r docker exec -e REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis redis-cli --user admin DEL >/dev/null

step "A10 / DoS: огромные id и утечка памяти через несуществующие события"
check "$(curl -sk -o /dev/null -w '%{http_code}' "$BASE/api/events/99999999999999999999")" 422 "id больше int64 (раньше 500)"
curl -sk -o /dev/null "$BASE/api/events/999999"
check "$(rc TTL cache:event:999999 | awk '$1 > 0 && $1 <= 5 {print "кэш на 5 с"}')" "кэш на 5 с" "«не найдено» кэшируется коротко"

step "A07: абсолютный срок жизни сессии (12 ч), даже если её «подогревать»"
S="sess:$(awk '$6 == "__Host-sid" {printf "%s", $7}' "$U" | sha256sum | cut -d' ' -f1)"   # ключ именно этой сессии
rc HSET "$S" created $(( $(date +%s) - 13 * 3600 )) >/dev/null
check "$(user "$BASE/api/auth/me")" null "сессия, созданная 13 ч назад"

step "A01: защита от CSRF (mooo.com нет в Public Suffix List — SameSite недостаточно)"
jq -nc '{email: "ui-boris@example.com", password: env.UI_TEST_PASSWORD}' | user -o /dev/null -X POST "$BASE/api/auth/login" --data-binary @-
check "$(user -o /dev/null -w '%{http_code}' -H 'Origin: https://evil.mooo.com' -X POST "$BASE/api/events/$EV/holds" -d '{"row":1,"seat":1}')" 403 "Origin: https://evil.mooo.com"
check "$(user -o /dev/null -w '%{http_code}' -H 'Sec-Fetch-Site: same-site' -X POST "$BASE/api/events/$EV/holds" -d '{"row":1,"seat":1}')" 403 "Sec-Fetch-Site: same-site (соседний поддомен)"
check "$(curl -sk -b "$U" -o /dev/null -w '%{http_code}' -H 'Content-Type: text/plain' -X POST "$BASE/api/events/$EV/holds" -d '{"row":1,"seat":1}')" 415 "тело text/plain (no-cors fetch с чужой страницы)"
check "$(user -o /dev/null -w '%{http_code}' -H 'Origin: https://127.0.0.1' -H 'Sec-Fetch-Site: same-origin' -X POST "$BASE/api/events/$EV/holds" -d '{"row":1,"seat":1}')" 201 "свой Origin + same-origin (обычная работа сайта)"
user -o /dev/null -X DELETE "$BASE/api/events/$EV/holds/1/1"

step "A04 / бизнес-логика: продажа на прошедшее событие закрыта"
PAST=$(api -X POST "$BASE/api/admin/events" -d '{"title":"Прошедший концерт","venue":"Зал","starts_at":"2020-01-01T19:00:00+03:00","price_rub":1,"rows":1,"seats_per_row":1}' | jq -r .id)
check "$(user -o /dev/null -w '%{http_code}' -X POST "$BASE/api/events/$PAST/holds" -d '{"row":1,"seat":1}')" 409 "удержание места на прошедшее событие"
api -o /dev/null -X DELETE "$BASE/api/admin/events/$PAST"

step "A10: «застрявшая» бронь (PENDING дольше 15 мин) освобождает места"
UID_=$(psql_leader "select id from users where email = 'ui-boris@example.com'")
SB=$(cat /proc/sys/kernel/random/uuid)
psql_leader "insert into bookings (id, user_id, event_id, status, seats, total_rub, created_at) values ('$SB', $UID_, $EV, 'PENDING', 'тест', 0, now() - interval '20 minutes'); insert into booking_seats values ('$SB', $EV, 6, 9)" >/dev/null
note "бронь вставлена в обход очереди, ждём фоновую проверку (раз в минуту)…"
for _ in $(seq 1 70); do [[ $(psql_leader "select status from bookings where id = '$SB'") == FAILED ]] && break; sleep 1; done
check "$(psql_leader "select status || ', мест: ' || (select count(*) from booking_seats where booking_id = '$SB') from bookings where id = '$SB'")" "FAILED, мест: 0" "застрявшая бронь"
psql_leader "delete from bookings where id = '$SB'" >/dev/null

step "A05 Security Misconfiguration: TLS, HSTS, IPv6, Redis ACL"
check "$(echo | timeout 5 openssl s_client -connect 127.0.0.1:443 -servername ticketrush.mooo.com -tls1_2 -cipher ECDHE-ECDSA-AES128-GCM-SHA256 2>&1 | grep -c 'Cipher is ECDHE-ECDSA-AES128-GCM-SHA256')" 1 "TLS 1.2 с современным шифром (контроль)"
check "$(echo | timeout 5 openssl s_client -connect 127.0.0.1:443 -servername ticketrush.mooo.com -tls1_2 -cipher ECDHE-ECDSA-AES128-SHA 2>&1 | grep -c 'Cipher is ECDHE-ECDSA-AES128-SHA$')" 0 "TLS 1.2 с устаревшим CBC-шифром"
check "$(curl -skI "$BASE/" | grep -ci 'strict-transport-security: max-age=31536000; includeSubDomains')" 1 "HSTS с includeSubDomains"
check "$(ss -tlnH | awk '{print $4}' | grep -cE '^\[::\]:(80|443)$')" 0 "порты 80/443 на IPv6"
check "$(docker exec -e REDISCLI_AUTH="$REDIS_APP_PASSWORD" redis redis-cli --user app GET some:other:key 2>&1 | grep -c NOPERM)" 1 "пользователь app читает чужой ключ"
check "$(docker exec -e REDISCLI_AUTH="$REDIS_APP_PASSWORD" redis redis-cli --user app SCAN 0 2>&1 | grep -c NOPERM)" 1 "пользователь app перечисляет ключи (SCAN)"

step "A02/A04: секреты не лежат там, где не нужны"
check "$(docker exec backup env | grep -c OWNER)" 0 "пароль владельца БД в контейнере backup"
check "$(stat -c %a "$JAR")" 600 "права cookie-файла демо-скриптов"

step "A03 Supply Chain: зависимости по хэшам, образы по дайджестам"
check "$(grep -c -- '--hash=sha256' services/api/requirements.txt | awk '$1 > 100 {print "есть"}')" есть "хэши в lock-файле API"
check "$(grep -hc '^FROM .*@sha256:' services/*/Dockerfile infra/*/Dockerfile | awk '{s += $1} END {print s}')" 6 "базовых образов закреплено по sha256 (из 6)"

echo
echo "${B}итого: ${G}$PASS проверок пройдено${N}${B}, ${R}$FAIL не пройдено${N}"
