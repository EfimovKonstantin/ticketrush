#!/usr/bin/env bash
set -euo pipefail
umask 077
for key in GRAFANA_PASSWORD SPLUNK_PASSWORD REDIS_MONITOR_PASSWORD PG_MONITOR_PASSWORD; do
  grep -q "^${key}=" .env || echo "$key=S$(openssl rand -hex 20)a9" >> .env
done
grep -q '^SPLUNK_HEC_TOKEN=' .env || echo SPLUNK_HEC_TOKEN=$(cat /proc/sys/kernel/random/uuid) >> .env
