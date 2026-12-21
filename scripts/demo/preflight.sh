#!/usr/bin/env bash
# На VPS из /opt/tickets или с ноутбука через ssh hlsec 'bash -s' < scripts/demo/preflight.sh
# Только чтение состояния и GET-запросы. Не печатаем окружение и содержимое журналов.
set -euo pipefail
cd /opt/tickets
failed=0
check() {
  local title=$1
  shift
  if "$@" </dev/null; then
    printf ' OK  %s\n' "$title"
  else
    printf 'FAIL %s\n' "$title"
    failed=1
  fi
}

containers() {
  docker compose ps -a --format json | jq -se '
    length == 27 and
    ([.[] | select(.Service == "rmq-init" and .State == "exited" and .ExitCode == 0)] | length == 1) and
    ([.[] | select(.Service != "rmq-init" and .State == "running" and
      ((.Health // "") == "" or .Health == "healthy"))] | length == 26)
  ' >/dev/null
}
targets() {
  curl -fsS --max-time 8 http://127.0.0.1:9090/api/v1/targets |
    jq -e '.data.activeTargets | length == 20 and all(.[]; .health == "up")' >/dev/null
}
profile() {
  docker exec frontend printenv WAF_PROFILE | grep -qx normal
}
hello() {
  local domain
  domain=$(sed -n 's/^DOMAIN=//p' .env | tr -d "\"'") || return 1
  [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ ]] || return 1
  curl -fsS --max-time 8 --resolve "$domain:443:127.0.0.1" "https://$domain/api/hello" |
    jq -e '.instance | IN("api-1","api-2","api-3")' >/dev/null
}
check 'Compose: 26 running, rmq-init exited 0' containers
check 'nginx: WAF_PROFILE=normal' profile
check 'HTTPS /api/hello via local nginx' hello
check 'Firewall' systemctl is-active --quiet tickets-firewall.service
check 'Log collector' systemctl is-active --quiet tickets-stream.service
check 'Prometheus: 20/20 UP' targets
check 'Grafana HTTP' curl -fsS -o /dev/null --max-time 8 http://127.0.0.1:3000/api/health
check 'Splunk Web HTTP' curl -fsS -o /dev/null --max-time 8 http://127.0.0.1:8000/
exit "$failed"
