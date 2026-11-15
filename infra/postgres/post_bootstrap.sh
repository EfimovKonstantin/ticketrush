#!/bin/bash
# Выполняется Patroni ОДИН раз — сразу после initdb на первом мастере кластера.
# Создаёт роли с минимальными правами, базу tickets, схему (db/schema.sql) и демо-данные.
set -euo pipefail

psql_su() { psql -v ON_ERROR_STOP=1 -h /var/run/postgresql -U postgres "$@"; }

echo "post_bootstrap: creating roles and database"
psql_su -d postgres <<SQL
CREATE ROLE tickets_owner  LOGIN PASSWORD '${PG_OWNER_PASSWORD}'  CONNECTION LIMIT 5;
CREATE ROLE tickets_api    LOGIN PASSWORD '${PG_API_PASSWORD}'    CONNECTION LIMIT 40;
CREATE ROLE tickets_worker LOGIN PASSWORD '${PG_WORKER_PASSWORD}' CONNECTION LIMIT 15;
CREATE ROLE tickets_backup LOGIN PASSWORD '${PG_BACKUP_PASSWORD}' CONNECTION LIMIT 3;
GRANT pg_read_all_data TO tickets_backup;
-- защита от "зависших" запросов, которые держат соединения и блокировки
ALTER ROLE tickets_api    SET statement_timeout = '5s';
ALTER ROLE tickets_worker SET statement_timeout = '5s';
ALTER ROLE tickets_api    SET idle_in_transaction_session_timeout = '10s';
ALTER ROLE tickets_worker SET idle_in_transaction_session_timeout = '10s';
CREATE DATABASE tickets OWNER tickets_owner;
REVOKE ALL ON DATABASE tickets FROM PUBLIC;
GRANT CONNECT ON DATABASE tickets TO tickets_api, tickets_worker, tickets_backup;
SQL

psql_su -d tickets <<SQL
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO tickets_owner;
SQL

echo "post_bootstrap: applying schema.sql and seed.sql as tickets_owner"
psql_su -d tickets -c "SET ROLE tickets_owner" -f /opt/db/schema.sql -f /opt/db/seed.sql
echo "post_bootstrap: done"
