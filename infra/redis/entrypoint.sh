#!/bin/sh
# Генерирует ACL-файл Redis из переменных окружения и запускает сервер.
#   default — отключён (анонимный доступ запрещён)
#   app     — пользователь приложения: только свои ключи (cache/hold/uholds/sess/rl) и обычные команды, КРОМЕ опасных
#             (FLUSHALL, CONFIG, KEYS, DEBUG, SHUTDOWN ...) и административных
#   admin   — администратор (healthcheck, обслуживание)
#
# Контейнер запускается сразу от пользователя redis (без root и без capabilities),
# файл пишется в /tmp (tmpfs, в памяти) — он принадлежит redis и при перезапуске
# спокойно перезаписывается.
#
# default: «off» — войти под ним нельзя, любое соединение без AUTH получает NOAUTH.
# Права (+@all) ему всё равно нужны: Redis 7.4 восстанавливает данные из AOF от имени
# default и при EXEC проверяет его права. Без прав каждая транзакция MULTI/EXEC
# (создание сессии, счётчики лимитов) молча отбрасывалась бы при восстановлении после сбоя —
# пользователи разлогинивались, а счётчики лимитов оставались без срока жизни.
set -eu
umask 077
cat > /tmp/users.acl <<EOF
user default off ~* &* +@all
user app on >${REDIS_APP_PASSWORD} ~cache:* ~hold:* ~uholds:* ~sess:* ~rl:* resetchannels +@all -@dangerous -@admin -scan
user monitor on >${REDIS_MONITOR_PASSWORD} -@all +ping +info +client|setname +slowlog|len +latency|latest +latency|histogram +config|get +memory|stats
user admin on >${REDIS_ADMIN_PASSWORD} ~* &* +@all
EOF
exec redis-server /usr/local/etc/redis/redis.conf --aclfile /tmp/users.acl
