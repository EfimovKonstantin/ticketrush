#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

url="https://${DOMAIN:?Задайте DOMAIN в .env}/api/hello"
step "Балансировка запросов GET $url"
for i in {1..9}; do
  instance=$(curl -fsS --resolve "$DOMAIN:443:127.0.0.1" --max-time 10 "$url" | jq -er '.instance')
  printf '%2d  %s\n' "$i" "$instance"
done
