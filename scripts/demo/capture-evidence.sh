#!/usr/bin/env bash
# =====================================================================
#  Снимает настоящий вывод всех сценариев для презентации и отчёта:
#  этапы 2–5, проверки безопасности, нагрузочные тесты.
#  Результат: /opt/tickets/evidence/<сценарий>.txt (с цветами терминала).
#  Запуск на сервере: bash scripts/demo/capture-evidence.sh   (≈ 15 минут)
#
#  ВНИМАНИЕ: выполняет отказ мастера БД и узла RabbitMQ, временно ломает
#  правило firewall и восстанавливает БД из копии — не запускать во время показа.
# =====================================================================
cd "$(dirname "$0")/../.."
set -a; . ./.env; set +a
umask 077                 # cookie-файлы с токенами — только для владельца
export NO_PAUSE=1
OUT=$PWD/evidence
# Можно переснять только отдельные сценарии: bash scripts/demo/capture-evidence.sh sec-10-injection sec-11-sqlmap
ONLY=" $* "
[[ $ONLY == "  " ]] && rm -rf "$OUT"
mkdir -p "$OUT"
PROMPT=$'\e[1;32mroot@ticketrush\e[0m:\e[1;34m/opt/tickets\e[0m# '
D=https://ticketrush.mooo.com

# cap ИМЯ <<'EOF' … EOF — каждая строка печатается с приглашением и выполняется в этой же оболочке
# (переменные сохраняются между строками). Строка с @ в начале выполняется, но не показывается.
cap() {
  local name=$1 f="$OUT/$1.txt" line
  if [[ $ONLY != "  " && $ONLY != *" $name "* ]]; then cat > /dev/null; return; fi
  : > "$f"
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    if [[ $line == @* ]]; then eval "${line:1}" < /dev/null >/dev/null 2>&1; continue; fi
    printf '%s%s\n' "$PROMPT" "$line" >> "$f"
    eval "$line" < /dev/null >> "$f" 2>&1
  done
  echo "[$(date +%T)] $name"
}

login() { # $1 — файл cookie, $2 — email, $3 — пароль (через окружение и stdin, не аргументами процессов)
  LOGIN_PW="$3" jq -nc --arg e "$2" '{email: $e, password: env.LOGIN_PW}' \
    | curl -s -o /dev/null -c "$1" -H 'Content-Type: application/json' -X POST "$D/api/auth/login" --data-binary @-
}
login /tmp/admin.jar "$ADMIN_EMAIL" "$ADMIN_PASSWORD"

# ------------------------------------------------------------------ этап 2
cap 2.1-hello <<'EOF'
for i in 1 2 3 4; do curl -s https://ticketrush.mooo.com/api/hello; echo; done
EOF

cap 2.2-services <<'EOF'
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
EOF

cap 2.3-compose <<'EOF'
docker compose config --services | paste -sd' '
docker compose config --format json | jq -r '.services | to_entries[] | "\(.key | . + " " * (10 - length)) сети: \(.value.networks | keys | join(", "))"' | sort
EOF

cap 2.4-db-cache-broker <<'EOF'
docker exec pg1 patronictl -c /etc/patroni/patroni.yml list
docker exec pg1 psql -U postgres -Atc 'select version()'
docker exec redis redis-server --version
docker exec rmq1 rabbitmqctl -q cluster_status | head -24
EOF

# ------------------------------------------------------------------ этап 3
cap 3.1-crud <<'EOF'
curl -s -b /tmp/admin.jar -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/admin/events -d '{"title":"Демо: камерный концерт","venue":"Малый зал","starts_at":"2027-04-01T19:00:00+03:00","price_rub":1000,"rows":5,"seats_per_row":8}' | tee /tmp/ev.json | jq -c
ID=$(jq .id /tmp/ev.json)
docker exec pg1 psql -U postgres -d tickets -c "select id, title, price_rub from events where id = $ID"
curl -s -b /tmp/admin.jar -H 'Content-Type: application/json' -X PUT https://ticketrush.mooo.com/api/admin/events/$ID -d '{"title":"Демо: камерный концерт","venue":"Малый зал","starts_at":"2027-04-01T19:00:00+03:00","price_rub":1500}' | jq -c '{id, title, price_rub}'
curl -s https://ticketrush.mooo.com/api/events/$ID | jq -c '{id, title, venue, price_rub}'
curl -s -o /dev/null -w 'DELETE -> HTTP %{http_code}\n' -b /tmp/admin.jar -X DELETE https://ticketrush.mooo.com/api/admin/events/$ID
docker exec pg1 psql -U postgres -d tickets -c "select count(*) from events where id = $ID"
docker exec pg1 psql -U postgres -d tickets -c "select action, details from audit_log where action like 'event_%' order by at desc limit 3"
EOF

cap 3.2-schema <<'EOF'
grep -E '^(CREATE|GRANT)' db/schema.sql
docker exec pg1 psql -U postgres -d tickets -c '\dt'
docker exec pg1 psql -U postgres -d tickets -c '\d booking_seats'
EOF

cap 3.3-cache <<'EOF'
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis-cli --user admin DEL cache:events'
curl -s -o /dev/null -D - -w 'время ответа: %{time_total} с\n' https://ticketrush.mooo.com/api/events | grep -iE 'x-cache|время'
curl -s -o /dev/null -D - -w 'время ответа: %{time_total} с\n' https://ticketrush.mooo.com/api/events | grep -iE 'x-cache|время'
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis-cli --user admin TTL cache:events'
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis-cli --user admin --scan' | cut -d: -f1 | sort | uniq -c
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis-cli --user admin --scan --pattern "cache:*"'
EOF

cap 3.4-broker <<'EOF'
docker exec rmq1 rabbitmqctl -q list_exchanges -p tickets name type | grep -v amq
docker exec rmq1 rabbitmqctl -q list_queues -p tickets name type messages consumers
BID=$(cat /proc/sys/kernel/random/uuid)
curl -s -b /tmp/admin.jar -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/events/3/holds -d '{"row":3,"seat":5}' | jq -c
curl -s -b /tmp/admin.jar -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/bookings -d "{\"booking_id\":\"$BID\",\"event_id\":3,\"seats\":[{\"row\":3,\"seat\":5}]}" | jq -c '{id, status, seats, ticket_code}'
sleep 3
docker logs --since 10s worker 2>&1 | tail -2
docker logs --since 10s notifier 2>&1 | tail -2
curl -s -b /tmp/admin.jar https://ticketrush.mooo.com/api/bookings/$BID | jq -c '{id, status, seats, ticket_code}'
@curl -s -b /tmp/admin.jar -X DELETE https://ticketrush.mooo.com/api/bookings/$BID
EOF

# ------------------------------------------------------------------ безопасность
cap sec-1-https <<'EOF'
curl -sI http://ticketrush.mooo.com/bookings | grep -iE '^(HTTP|location)'
curl -sI https://ticketrush.mooo.com/ | grep -iE '^(HTTP|server|strict-transport|content-security|x-frame|x-content|referrer|permissions|cross-origin)'
echo | openssl s_client -connect ticketrush.mooo.com:443 -servername ticketrush.mooo.com 2>/dev/null | grep -E '^(New|Verify return)'
echo | openssl s_client -connect ticketrush.mooo.com:443 -servername ticketrush.mooo.com 2>/dev/null | openssl x509 -noout -subject -issuer -enddate
EOF

cap sec-2-auth <<'EOF'
curl -s -w '   HTTP %{http_code}, %{time_total} с\n' -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/login -d '{"email":"nobody@example.com","password":"wrong-password"}'
curl -s -w '   HTTP %{http_code}, %{time_total} с\n' -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/login -d '{"email":"admin@example.com","password":"wrong-password"}'
@BODY=$(jq -nc '{email: "ui-boris@example.com", password: env.UI_TEST_PASSWORD}')
curl -si -c /tmp/user.jar -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/login -d "$BODY" | grep -iE '^(HTTP|set-cookie)' | sed -E 's/(__Host-sid=)[^;]+/\1<случайный токен>/'
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis-cli --user admin --scan --pattern "sess:*"' | head -3
curl -s -w '   HTTP %{http_code}\n' https://ticketrush.mooo.com/api/status
curl -s -w '   HTTP %{http_code}\n' -b /tmp/user.jar https://ticketrush.mooo.com/api/status
EOF

cap sec-3-input <<'EOF'
curl -s -w '   HTTP %{http_code}\n' -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/register -d '{"email":"hacker@example.com","password":"password123","role":"admin"}'
@SQLI='{"email":"admin@example.com'"'"' OR '"'"'1'"'"'='"'"'1","password":"anything123"}'
echo "$SQLI"
curl -s -w '   HTTP %{http_code}\n' -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/login -d "$SQLI"
curl -s -w '   HTTP %{http_code}\n' "https://ticketrush.mooo.com/api/events/1%20OR%201=1"
curl -s -w '   HTTP %{http_code}\n' -b /tmp/user.jar -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/events/1/holds -d '{"row":999,"seat":1}'
EOF

cap sec-4-idor <<'EOF'
OTHER=$(docker exec pg1 psql -U postgres -d tickets -Atc "select b.id from bookings b join users u on u.id = b.user_id where u.email = 'ui-anna@example.com' order by b.created_at desc limit 1")
echo "чужая бронь (покупатель ui-anna): $OTHER"
curl -s -w '   HTTP %{http_code}\n' -b /tmp/user.jar https://ticketrush.mooo.com/api/bookings/$OTHER
curl -s -w '   HTTP %{http_code}\n' -b /tmp/user.jar -X DELETE https://ticketrush.mooo.com/api/bookings/$OTHER
docker exec pg1 psql -U postgres -d tickets -c "select b.id, u.email, b.status from bookings b join users u on u.id = b.user_id where b.id = '$OTHER'"
EOF

cap sec-5-db-privileges <<'EOF'
@L=$(docker exec pg1 patronictl -c /etc/patroni/patroni.yml list -f json | jq -r '.[] | select(.Role == "Leader") | .Member'); IP=$([[ $L == pg1 ]] && echo 10.10.3.41 || echo 10.10.3.42)
echo "мастер БД сейчас: $L ($IP)"
docker exec -e PGHOST=$IP $L sh -c 'PGPASSWORD=$PG_WORKER_PASSWORD psql -U tickets_worker -d tickets -c "BEGIN" -c "DELETE FROM bookings" -c "ROLLBACK"'
docker exec -e PGHOST=$IP $L sh -c 'PGPASSWORD=$PG_WORKER_PASSWORD psql -U tickets_worker -d tickets -c "SELECT password_hash FROM users LIMIT 1"'
docker exec -e PGHOST=$IP $L sh -c 'PGPASSWORD=$PG_API_PASSWORD psql -U tickets_api -d tickets -c "BEGIN" -c "DROP TABLE bookings" -c "ROLLBACK"'
docker exec -e PGHOST=$IP $L sh -c 'PGPASSWORD=$PG_API_PASSWORD psql -U tickets_api -d tickets -c "SELECT * FROM audit_log LIMIT 1"'
docker exec $L psql -U postgres -c 'select type, database, user_name, address, auth_method from pg_hba_file_rules'
EOF

cap sec-6-redis-rabbitmq-acl <<'EOF'
docker exec redis redis-cli PING
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_APP_PASSWORD" redis-cli --user app KEYS "*"'
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_APP_PASSWORD" redis-cli --user app CONFIG GET maxmemory'
docker exec redis sh -c 'REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" redis-cli --user admin ACL DRYRUN app FLUSHALL'
docker exec rmq1 rabbitmqctl -q list_users
docker exec rmq1 rabbitmqctl -q list_permissions -p tickets
EOF

cap sec-7-containers <<'EOF'
for c in $(docker ps --format '{{.Names}}' | sort); do p=$(docker inspect -f '{{.State.Pid}}' $c); printf '%-9s uid=%-6s %s\n' $c $(awk '/^Uid/{print $3}' /proc/$p/status) "$(docker inspect -f 'read_only={{.HostConfig.ReadonlyRootfs}} cap_drop={{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}} mem={{.HostConfig.Memory}}' $c)"; done
docker exec worker python -c "import socket; socket.create_connection(('1.1.1.1', 443), timeout=3)" 2>&1 | tail -1
EOF

cap sec-8-host <<'EOF'
ufw status verbose | sed -n '1,14p'
sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|maxauthtries) '
ss -tlnH | awk '{print $4}' | sort -u
systemctl is-active unattended-upgrades certbot.timer tickets-firewall docker
stat -c '%a %u:%g %n' .env certs/server.key
EOF

# ------------------------------------------------------------------ нагрузка
cap hl-1-balance <<'EOF'
for i in $(seq 1 10); do curl -s https://ticketrush.mooo.com/api/hello | jq -r .instance; done | sort | uniq -c
EOF

cap hl-2-read <<'EOF'
bash loadtest/run.sh read.js
EOF

cap hl-3-stress <<'EOF'
bash loadtest/run.sh stress.js
EOF

# тот же стресс-тест с выключенным кэшем — для сравнения (переменная окружения важнее .env)
cap hl-3b-stress-nocache <<'EOF'
CACHE_ENABLED=false docker compose up -d --wait api-1 api-2 2>&1 | grep -E 'Healthy|Started' | tail -2
bash loadtest/run.sh stress.js
CACHE_ENABLED=true docker compose up -d --wait api-1 api-2 2>&1 | grep -E 'Healthy|Started' | tail -2
EOF

cap hl-4-race <<'EOF'
bash loadtest/run.sh race.js
EOF

cap hl-5-ratelimit <<'EOF'
bash loadtest/run.sh --limited ratelimit.js
EOF

cap hl-6-resources <<'EOF'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}'
free -h
EOF

# ------------------------------------------------------------------ политика паролей и инъекции
# (@sleep — пауза, чтобы не упереться в лимит nginx на вход: 10 запросов/мин с IP, всплеск 5)
cap sec-3b-password-policy <<'EOF'
@sleep 40
docker exec api-1 python -m app.passwords anna@example.com 12345678 123456789012 password1234 'Password123!' qwertyuiop12 1qaz2wsx3edc aaaaaaaaaaaa ticketrush2026 anna2026anna 'лампа-кактус-самокат' 'Kinoteatr-Orion-77'
curl -s -w '   HTTP %{http_code}\n' -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/register -d '{"email":"policy-demo@example.com","password":"Password123!"}'
curl -s -w '   HTTP %{http_code}\n' -c /tmp/policy.jar -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/register -d '{"email":"policy-demo@example.com","password":"лампа-кактус-самокат"}'
@curl -s -o /dev/null -b /tmp/policy.jar -X POST https://ticketrush.mooo.com/api/auth/logout
@for n in pg1 pg2; do docker exec $n psql -U postgres -d tickets -qc "DELETE FROM users WHERE email = 'policy-demo@example.com'" && break; done
EOF

cap sec-10-injection <<'EOF'
@sleep 40
bash scripts/demo/injection-test.sh
EOF

cap sec-12-owasp-fixes <<'EOF'
@sleep 45
bash scripts/demo/owasp-check.sh
EOF

cap sec-11-sqlmap <<'EOF'
@sleep 45
bash scripts/demo/sqlmap-test.sh
EOF

# ------------------------------------------------------------------ этап 4
cap 4.1-segments <<'EOF'
for n in edge app data mq dbcluster; do docker network inspect -f '{{.Name}}  {{(index .IPAM.Config 0).Subnet}}  internal={{.Internal}}' tickets_$n; done
for n in edge app data mq dbcluster; do echo "$n: $(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' tickets_$n | tr ' ' '\n' | sort | paste -sd' ')"; done
EOF

cap 4.2-firewall-rules <<'EOF'
iptables -S DOCKER-USER
bash firewall/fw.sh show
EOF

cap 4.4-firewall-test <<'EOF'
bash firewall/test.sh
EOF

cap 4.5-firewall-break <<'EOF'
bash scripts/demo/firewall-break.sh
bash firewall/fw.sh log 5
EOF

# ------------------------------------------------------------------ этап 5
cap 5.1-pg-failover <<'EOF'
bash scripts/demo/pg-failover.sh
EOF

cap 5.2-mq-failover <<'EOF'
bash scripts/demo/mq-failover.sh
EOF

cap 5.3-backup-restore <<'EOF'
bash scripts/demo/backup-restore.sh
EOF

cap 5.4-crash-restart <<'EOF'
bash scripts/demo/crash-restart.sh
EOF

# последним: перебор пароля упирается в лимит (блокирует вход с этого IP на минуту)
cap sec-9-bruteforce <<'EOF'
for i in $(seq 1 12); do curl -s -o /dev/null -w '%{http_code} ' -H 'Content-Type: application/json' -X POST https://ticketrush.mooo.com/api/auth/login -d '{"email":"victim@example.com","password":"guess-'$i'-password"}'; done; echo
docker exec pg1 psql -U postgres -d tickets -c "select to_char(at, 'HH24:MI:SS') as time, action, ip, details from audit_log order by at desc limit 8"
EOF

# в выводе не должно оказаться ни одного секрета из .env
LEAKS=0
while IFS='=' read -r k v; do
  [[ $k =~ ^[A-Z_]+$ && ${#v} -ge 8 && $k == *PASSWORD* || $k == *COOKIE* ]] || continue
  [[ -n $v ]] && grep -rlF -- "$v" "$OUT" && { echo "!!! секрет $k найден в выводе"; LEAKS=1; }
done < .env
(( LEAKS == 0 )) && echo "секретов в выводе нет"
echo "готово: $OUT"
