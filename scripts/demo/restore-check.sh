#!/usr/bin/env bash
# Restore into an isolated temporary database. The live database is never truncated.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
leader=$(pg_leader)
[[ $leader == pg1 || $leader == pg2 ]]
name="restore_$(openssl rand -hex 6)"
docker exec backup bash /opt/backup/backup.sh
file=$(ls -t backups/*.dump | head -1)
docker exec backup sha256sum -c "/$file.sha256"
docker exec "$leader" createdb -U postgres -O tickets_owner "$name"
trap 'docker exec "$leader" dropdb -U postgres --if-exists "$name"' EXIT
start=$(now)
docker exec -i "$leader" pg_restore -U postgres --role=tickets_owner --no-owner --single-transaction --exit-on-error -d "$name" < "$file"
echo "Restore into $name: $(elapsed "$start" "$(now)") seconds"
sql='select (select count(*) from events),(select count(*) from users),(select count(*) from bookings),(select count(*) from booking_seats),(select count(*) from roles)'
echo "events|users|bookings|seats|roles"
live=$(docker exec "$leader" psql -U postgres -d tickets -Atc "$sql")
copy=$(docker exec "$leader" psql -U postgres -d "$name" -Atc "$sql")
echo "live $live"
echo "copy $copy"
[[ $live == "$copy" ]]
