#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
docker volume create tickets_splunketc >/dev/null
docker volume create tickets_splunkvar >/dev/null
dest="$(docker volume inspect tickets_splunketc -f '{{.Mountpoint}}')/apps/ticketrush"
# On first boot let the image initialize the empty etc volume before installing the app.
if [[ ! -d "$(dirname "$dest")/../system" ]]; then
  docker compose up -d --no-deps splunk
  for i in {1..100}; do
    if [[ $(docker inspect --format '{{.State.Health.Status}}' splunk) == healthy ]]; then break; fi
    sleep 3
  done
  [[ -d "$dest/../../system" ]] || [[ -d "$(dirname "$dest")/../system" ]]
fi
if ! diff -qr infra/splunk "$dest" >/dev/null 2>&1; then
  mkdir -p "$dest"
  cp -r infra/splunk/. "$dest/"
  chown -R 41812:41812 "$dest"
  docker compose restart splunk
fi
