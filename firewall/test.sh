#!/usr/bin/env bash
# Проверка работы firewall: из сетевого пространства (network namespace) каждого
# контейнера пробуем открыть TCP-соединение и сравниваем результат с ожиданием.
# Используется nsenter + nc хоста, поэтому внутри контейнеров ничего ставить не нужно,
# а пакет уходит ровно с IP-адреса проверяемого контейнера.
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
CHECKS="$DIR/checks.conf"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'

i=0
while read -r src ip port expect desc; do
  i=$((i + 1))
  (
    pid=$(docker inspect -f '{{.State.Pid}}' "$src" 2>/dev/null || echo 0)
    if [[ $pid == 0 || -z $pid ]]; then
      got=n/a
    elif nsenter -t "$pid" -n nc -z -w 2 "$ip" "$port" >/dev/null 2>&1; then
      got=allow
    else
      got=deny
    fi
    printf '%s|%s|%s|%s|%s|%s\n' "$src" "$ip" "$port" "$expect" "$got" "$desc" > "$TMP/$(printf %03d "$i")"
  ) &
done < <(grep -vE '^[[:space:]]*(#|$)' "$CHECKS")
wait

ok=0; bad=0
printf "${B}%-9s %-13s %-6s %-8s %-8s %-6s %s${N}\n" FROM TO PORT EXPECT RESULT CHECK DESCRIPTION
for f in "$TMP"/*; do
  IFS='|' read -r src ip port expect got desc < "$f"
  [[ $got == allow ]] && color=$G || color=$R
  [[ $got == n/a ]] && color=$Y
  if [[ $got == "$expect" ]]; then verdict="${G}OK${N}"; ok=$((ok + 1)); else verdict="${R}FAIL${N}"; bad=$((bad + 1)); fi
  printf "%-9s %-13s %-6s %-8s ${color}%-8s${N} %-15s %s\n" "$src" "$ip" "$port" "$expect" "$got" "$verdict" "$desc"
done
echo
echo "${B}итого: ${G}${ok} совпало с ожиданием${N}${B}, ${R}${bad} не совпало${N}"
[[ $bad -eq 0 ]]
