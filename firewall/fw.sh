#!/usr/bin/env bash
# =====================================================================
#  Firewall между микросервисами (микросегментация), этап 4.
#
#  Как это работает: весь трафик между контейнерами проходит через цепочку
#  FORWARD ядра Linux (модуль br_netfilter включает это даже внутри одной
#  docker-сети). Docker первым делом передаёт его в цепочку DOCKER-USER,
#  а оттуда — в нашу цепочку MICROSEG:
#     1. ответы на уже разрешённые соединения          -> ACCEPT
#     2. правила из rules.conf (белый список)          -> ACCEPT
#     3. любой другой трафик 10.10.0.0/16 -> 10.10.0.0/16 -> LOG + DROP
#
#  Команды:
#    fw.sh apply        применить все правила (или восстановить после break)
#    fw.sh show         показать все правила со счётчиками пакетов
#    fw.sh break <id>   удалить одно разрешающее правило (демонстрация отказа)
#    fw.sh off          временно отключить firewall (для сравнения)
#    fw.sh log [мин]    показать заблокированные пакеты за N минут
# =====================================================================
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
RULES="$DIR/rules.conf"
CHAIN=MICROSEG
NET=10.10.0.0/16

rules() { grep -vE '^[[:space:]]*(#|$)' "$RULES"; }

# адрес -> аргументы iptables (диапазон через модуль iprange)
match() { # $1 = src|dst, $2 = адрес
  if [[ $2 == *-* ]]; then
    echo "-m iprange --$1-range $2"
  elif [[ $1 == src ]]; then
    echo "-s $2"
  else
    echo "-d $2"
  fi
}

expand() { # диапазон -> список IP (для conntrack)
  if [[ $1 == *-* ]]; then
    local start=${1%-*} end=${1#*-} base i
    base=${start%.*}
    for ((i = ${start##*.}; i <= ${end##*.}; i++)); do echo "$base.$i"; done
  else
    echo "${1%/*}"
  fi
}

cmd_apply() {
  # при загрузке сервера правила ставятся ДО запуска Docker — цепочки DOCKER-USER ещё нет, создаём её сами
  # (Docker при старте её не очищает, а только добавляет переход в неё из FORWARD)
  iptables -N DOCKER-USER 2>/dev/null || true
  iptables -N "$CHAIN" 2>/dev/null || true
  iptables -F "$CHAIN"
  iptables -A "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED \
    -m comment --comment "established: ответы на разрешённые соединения" -j ACCEPT
  local n=0
  while read -r id src dst ports desc; do
    # shellcheck disable=SC2046
    iptables -A "$CHAIN" -p tcp $(match src "$src") $(match dst "$dst") \
      -m multiport --dports "$ports" -m conntrack --ctstate NEW \
      -m comment --comment "$id: $desc" -j ACCEPT
    n=$((n + 1))
  done < <(rules)
  iptables -A "$CHAIN" -s "$NET" -d "$NET" -m limit --limit 30/min --limit-burst 20 \
    -j LOG --log-prefix "MICROSEG-DROP: " --log-level warning
  iptables -A "$CHAIN" -s "$NET" -d "$NET" \
    -m comment --comment "default-deny: всё остальное между сервисами запрещено" -j DROP
  iptables -A "$CHAIN" -j RETURN    # остальной трафик (интернет <-> nginx) — дальше по правилам Docker
  iptables -C DOCKER-USER -j "$CHAIN" 2>/dev/null || iptables -I DOCKER-USER 1 -j "$CHAIN"
  echo "firewall applied: $n allow rules + default deny"
}

cmd_show() {
  iptables -L DOCKER-USER -n -v --line-numbers
  echo
  iptables -L "$CHAIN" -n -v --line-numbers
}

cmd_break() {
  local id=${1:?usage: fw.sh break <rule-id>}
  local line src dst ports
  line=$(rules | awk -v id="$id" '$1 == id') || true
  [[ -n $line ]] || { echo "unknown rule id: $id"; rules | awk '{print "  " $1}'; exit 1; }
  read -r _ src dst ports _ <<<"$line"
  local spec
  spec=$(iptables -S "$CHAIN" | grep -F -- "--comment \"$id:") || { echo "rule $id is not active"; exit 1; }
  eval "iptables ${spec/-A /-D }"
  # Уже установленные соединения пропускает правило ESTABLISHED — удаляем их из таблицы
  # conntrack, чтобы запрет подействовал сразу, а не только на новые соединения.
  local s d p
  for s in $(expand "$src"); do for d in $(expand "$dst"); do for p in ${ports//,/ }; do
    conntrack -D -p tcp -s "$s" -d "$d" --dport "$p" >/dev/null 2>&1 || true
  done; done; done
  echo "rule '$id' removed: $src -> $dst:$ports is now BLOCKED (restore: fw.sh apply)"
}

cmd_off() {
  while iptables -D DOCKER-USER -j "$CHAIN" 2>/dev/null; do :; done
  echo "firewall DISABLED (enable: fw.sh apply)"
}

cmd_log() {
  local minutes=${1:-10}
  # подставляем имена контейнеров вместо IP — так лог читается проще
  local map
  map=$(docker ps -q | xargs -r docker inspect -f '{{.Name}}{{range .NetworkSettings.Networks}} {{.IPAddress}}{{end}}' \
        | awk '{name=substr($1,2); for (i=2;i<=NF;i++) print $i, name}')
  journalctl -k --since "-${minutes}min" --no-pager -o short-iso 2>/dev/null | grep 'MICROSEG-DROP' | tail -n 40 \
    | awk -v map="$map" '
        BEGIN { n = split(map, lines, "\n"); for (i = 1; i <= n; i++) { split(lines[i], kv, " "); names[kv[1]] = kv[2] } }
        { src = dst = dpt = ""
          for (i = 1; i <= NF; i++) {
            if ($i ~ /^SRC=/) src = substr($i, 5)
            if ($i ~ /^DST=/) dst = substr($i, 5)
            if ($i ~ /^DPT=/) dpt = substr($i, 5)
          }
          printf "%s  DROP  %-15s (%-8s) -> %-15s (%-8s) port %s\n", $1, src, names[src], dst, names[dst], dpt }'
}

case "${1:-}" in
  apply) cmd_apply ;;
  show) cmd_show ;;
  break) shift; cmd_break "$@" ;;
  off) cmd_off ;;
  log) shift; cmd_log "$@" ;;
  *) sed -n '2,22p' "$0"; exit 1 ;;
esac
