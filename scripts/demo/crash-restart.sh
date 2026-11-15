#!/usr/bin/env bash
# =====================================================================
#  Этап 5: сбой процесса и автоматический перезапуск.
#  Процесс убивается с хоста через kill -9 — как при настоящем падении
#  (docker stop/kill Docker считает ручной остановкой и не перезапускает).
#  Docker поднимает контейнер по политике restart: unless-stopped; меряем время.
#  Запуск: bash scripts/demo/crash-restart.sh [сервисы]   (NO_PAUSE=1 — без пауз)
# =====================================================================
source "$(dirname "$0")/lib.sh"
SERVICES=${*:-redis worker notifier api-1 frontend etcd3}

step "Аварийно завершаем главный процесс сервиса (kill -9) и ждём, пока Docker его поднимет"
note "«запущен» — процесс снова работает; «healthcheck» — Docker подтвердил готовность (проверка раз в 5–10 с)"
printf '    %-10s %-10s %s\n' "сервис" "запущен" "healthcheck"
for c in $SERVICES; do
  before=$(docker inspect -f '{{.RestartCount}}' "$c")
  t0=$(now)
  kill -9 "$(docker inspect -f '{{.State.Pid}}' "$c")"
  until [[ $(docker inspect -f '{{.RestartCount}} {{.State.Running}}' "$c") == "$((before + 1)) true" ]]; do sleep 0.1; done
  t1=$(now)
  ready="—"
  if [[ -n $(docker inspect -f '{{if .State.Health}}yes{{end}}' "$c") ]]; then
    until [[ $(docker inspect -f '{{.State.Health.Status}}' "$c") == healthy ]]; do sleep 0.2; done
    ready="$(elapsed "$t0" "$(now)") с"
  fi
  printf '    %-10s %-10s %s\n' "$c" "$(elapsed "$t0" "$t1") с" "$ready"
done
pause

step "Все сервисы снова в строю"
docker compose ps --format 'table {{.Name}}\t{{.Status}}' | grep -E "^NAME|^($(echo $SERVICES | tr ' ' '|')) "
