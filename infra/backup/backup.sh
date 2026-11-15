#!/bin/bash
# Резервная копия БД tickets: pg_dump в custom-формате (сжатый, восстанавливается pg_restore).
# Снимается с РЕПЛИКИ (target_session_attrs=prefer-standby), чтобы не нагружать мастер.
set -euo pipefail

TS=$(date -u +%Y%m%dT%H%M%SZ)
FILE="/backups/tickets_${TS}.dump"
export PGPASSWORD="$PG_BACKUP_PASSWORD"
CONN="host=pg1,pg2 port=5432 dbname=tickets user=tickets_backup target_session_attrs=prefer-standby connect_timeout=5"

SOURCE=$(psql "$CONN" -Atc "select host(inet_server_addr()) || case when pg_is_in_recovery() then ' (replica)' else ' (primary)' end")
started=$(date +%s)
pg_dump "$CONN" --format=custom --compress=6 --file="${FILE}.part"
mv "${FILE}.part" "$FILE"

pg_restore --list "$FILE" > /dev/null          # проверка: архив читается
sha256sum "$FILE" > "${FILE}.sha256"           # контрольная сумма для проверки целостности при восстановлении

echo "[$(date -Is)] backup OK: $FILE, $(du -h "$FILE" | cut -f1), $(( $(date +%s) - started ))s, source: $SOURCE"

# Ротация: оставляем BACKUP_KEEP последних копий
ls -1t /backups/tickets_*.dump 2>/dev/null | tail -n +$(( ${BACKUP_KEEP:-14} + 1 )) | while read -r old; do
  rm -f "$old" "${old}.sha256"
  echo "removed old backup: $old"
done
