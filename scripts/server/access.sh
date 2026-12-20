#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
for i in {1..60}; do
  for node in pg1 pg2; do
    if docker exec "$node" curl -fs -o /dev/null http://127.0.0.1:8008/primary; then
      docker exec -i "$node" psql -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres -d tickets -c 'SET ROLE tickets_owner' -f - < db/access.sql
      set -a; source .env; set +a
      docker exec -i -e PG_MONITOR_PASSWORD "$node" psql -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres -d tickets <<'SQL'
\getenv pass PG_MONITOR_PASSWORD
SELECT 'CREATE ROLE tickets_monitor LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='tickets_monitor') \gexec
ALTER ROLE tickets_monitor PASSWORD :'pass';
GRANT CONNECT ON DATABASE tickets TO tickets_monitor;
GRANT pg_monitor TO tickets_monitor;
SQL
      exit 0
    fi
  done
  sleep 2
done
echo 'PostgreSQL leader unavailable' >&2
exit 1
