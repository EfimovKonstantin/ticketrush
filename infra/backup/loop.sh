#!/bin/bash
# Планировщик резервного копирования: первая копия через 2 минуты после старта,
# затем каждые BACKUP_INTERVAL_SEC секунд.
echo "backup scheduler started: every ${BACKUP_INTERVAL_SEC:-21600}s, keep ${BACKUP_KEEP:-14}"
sleep 120
while true; do
  bash /opt/backup/backup.sh || echo "[$(date -Is)] backup FAILED"
  sleep "${BACKUP_INTERVAL_SEC:-21600}"
done
