#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

url="https://${DOMAIN:?Задайте DOMAIN в .env}/api/hello"
hello() {
  curl -fsS --resolve "$DOMAIN:443:127.0.0.1" --max-time 2.5 "$url" | jq -er '.instance'
}

wait_for_three() {
  local instance deadline=$((SECONDS + 60))
  local -A seen=()
  while (( SECONDS < deadline )); do
    if instance=$(hello) && [[ $instance =~ ^api-[123]$ ]]; then
      seen[$instance]=1
      if (( ${#seen[@]} == 3 )); then
        echo "    /api/hello ответили api-1, api-2 и api-3"
        return 0
      fi
    else
      seen=()
    fi
    sleep 1
  done
  echo "Не удалось подтвердить ответы всех трёх реплик за 60 с" >&2
  return 1
}

restore() {
  trap '' HUP INT TERM
  docker start api-3
}

step "Проверяем все три реплики перед показом"
wait_for_three
step "Штатно останавливаем api-3 на 25 секунд"
trap restore EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
docker stop api-3
sleep 25 &
timer=$!

# HAProxy исключает реплику после двух неудачных проверок с интервалом 1 с.
sleep 7
failed=0
for i in {1..6}; do
  if instance=$(hello) && [[ $instance == api-1 || $instance == api-2 ]]; then
    echo "    $i/6  $instance"
  else
    echo "    $i/6  ошибка /api/hello (${instance:-нет ответа})" >&2
    failed=1
  fi
done

wait "$timer"
docker start api-3
trap - EXIT HUP INT TERM
step "Ждём возврата api-3 в балансировку"
wait_for_three
exit "$failed"
