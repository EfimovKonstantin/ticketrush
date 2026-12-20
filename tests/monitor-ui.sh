#!/usr/bin/env bash
set +x
set -euo pipefail
cd "$(dirname "$0")/.."

out=/opt/tickets/evidence-final/images
mkdir -p "$out"

# Install dependencies before enabling host networking or passing credentials.
image=$(docker build -q - <<'DOCKERFILE'
FROM mcr.microsoft.com/playwright/python:v1.65.1-noble@sha256:0ab41a37431309d72b7a26f40ef1fdb464a62740196b2143965a2f59dc090409
RUN python -m pip install --no-cache-dir playwright==1.65.1
DOCKERFILE
)

source ./.env
[[ -n ${GRAFANA_PASSWORD:-} && -n ${SPLUNK_PASSWORD:-} ]] || {
  echo 'Missing monitoring credentials in .env' >&2
  exit 1
}
export GRAFANA_PASSWORD SPLUNK_PASSWORD
docker run --rm --network host \
  -e GRAFANA_PASSWORD -e SPLUNK_PASSWORD \
  -v "$PWD/tests/monitor_ui.py:/monitor_ui.py:ro" \
  -v "$PWD/infra/grafana/dashboards:/dashboards:ro" \
  -v "$out:/out" "$image" python /monitor_ui.py
