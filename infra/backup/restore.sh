#!/bin/bash
# Восстановление БД tickets из резервной копии.
#   restore.sh                      — из последней копии
#   restore.sh /backups/<файл>.dump — из указанной
# Восстановление идёт на текущего МАСТЕРА (target_session_attrs=read-write) от имени
# владельца схемы tickets_owner, одной транзакцией: либо всё, либо ничего.
set -euo pipefail

FILE="${1:-$(ls -1t /backups/tickets_*.dump | head -1)}"
[ -f "$FILE" ] || { echo "backup file not found: $FILE"; exit 1; }

echo "verifying checksum..."
sha256sum -c "${FILE}.sha256"

export PGPASSWORD="$PG_OWNER_PASSWORD"
CONN="host=pg1,pg2 port=5432 dbname=tickets user=tickets_owner target_session_attrs=read-write connect_timeout=5"

started=$(date +%s)
pg_restore --dbname="$CONN" --clean --if-exists --no-owner --single-transaction --exit-on-error "$FILE"
echo "[$(date -Is)] restore OK from $FILE in $(( $(date +%s) - started ))s"
psql "$CONN" -Atc "select 'events: ' || count(*) from events union all select 'bookings: ' || count(*) from bookings union all select 'users: ' || count(*) from users"
echo "NB: кэш Redis обновится сам по TTL (30 c)."
