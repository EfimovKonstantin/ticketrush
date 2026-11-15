#!/usr/bin/env bash
# =====================================================================
#  Этап 5.3: резервное копирование и восстановление PostgreSQL
#   1. делаем резервную копию (pg_dump с реплики)
#   2. "катастрофа": удаляем все брони и события
#   3. восстанавливаем из копии и проверяем, что данные вернулись
#  Запуск: bash scripts/demo/backup-restore.sh   (NO_PAUSE=1 — без пауз)
# =====================================================================
source "$(dirname "$0")/lib.sh"

counts() {
  docker exec backup bash -c 'PGPASSWORD=$PG_BACKUP_PASSWORD psql "host=pg1,pg2 dbname=tickets user=tickets_backup target_session_attrs=read-write" -Atc \
    "select format(\$\$events=%s bookings=%s booking_seats=%s users=%s\$\$, (select count(*) from events), (select count(*) from bookings), (select count(*) from booking_seats), (select count(*) from users))"'
}

step "1. Текущие данные"
note "$(counts)"
pause

step "2. Резервная копия: docker exec backup bash /opt/backup/backup.sh"
docker exec backup bash /opt/backup/backup.sh
ls -lh backups/ | tail -n 4
FILE=$(ls -1t backups/tickets_*.dump | head -1)
pause

step "3. Катастрофа: ошибочный запрос удалил все брони и события"
docker exec -e PG_OWNER_PASSWORD backup bash -c 'PGPASSWORD=$PG_OWNER_PASSWORD psql "host=pg1,pg2 dbname=tickets user=tickets_owner target_session_attrs=read-write" -c "TRUNCATE booking_seats, bookings, events CASCADE"'
note "$(counts)"
pause

step "4. Восстановление: docker exec -e PG_OWNER_PASSWORD backup bash /opt/backup/restore.sh /backups/$(basename "$FILE")"
T0=$(now)
docker exec -e PG_OWNER_PASSWORD backup bash /opt/backup/restore.sh "/backups/$(basename "$FILE")"
T1=$(now)
note "восстановление заняло $(elapsed "$T0" "$T1") с"

step "5. Данные снова на месте"
note "$(counts)"
