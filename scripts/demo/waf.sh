#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
url=https://$DOMAIN/api/hello
expect() {
  local expected=$1
  shift
  code=$(curl -sS --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' --max-time 10 "$@" "$url")
  echo "expected=$expected actual=$code"
  [[ $code == "$expected" ]]
}
expect 200
expect 403 -X PATCH
expect 403 -H 'Content-Type: text/plain' --data 'demo'
normal() { WAF_PROFILE=normal docker compose up -d --no-deps frontend; sleep 3; }
trap normal EXIT
WAF_PROFILE=strict docker compose up -d --no-deps frontend
sleep 3
for i in {1..10}; do expect 200; done
expect 429
# Let the host collector persist the event before Compose removes this container.
sleep 8
