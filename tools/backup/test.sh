#!/usr/bin/env bash
# Integration test in a disposable, password-protected PostgreSQL cluster.
# Run as a non-root user with PostgreSQL 17 server and client tools on PATH.
# Add --stress to exercise simultaneous sync retries before the backup.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
scratch="$(mktemp -d)"
export PGDATA="$scratch/data" PGHOST=127.0.0.1 PGUSER=postgres
export PGPORT=$((30000 + RANDOM % 20000))
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS PGDATABASE PGPASSFILE
cleanup() {
  if [[ -f "$PGDATA/postmaster.pid" ]]; then
    pg_ctl -D "$PGDATA" stop -m fast -w || return
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
openssl rand -hex 24 > "$scratch/password"
PGPASSWORD="$(cat "$scratch/password")"
export PGPASSWORD
# This cluster only lives for this test. Avoid flushing the empty cluster.
initdb --no-sync -U "$PGUSER" --auth=scram-sha-256 --pwfile="$scratch/password" \
  --encoding=UTF8 --locale=C > "$scratch/init.log"
# All clients use loopback TCP. A Unix socket path in the server options
# is not portable across Git Bash and native Windows PostgreSQL.
pg_ctl -D "$PGDATA" -l "$scratch/postgres.log" \
  -o "-p $PGPORT -h 127.0.0.1 -c unix_socket_directories= -c wal_level=logical" start -w || {
    tail -n 10 "$scratch/postgres.log" >&2
    exit 1
  }
createdb original
createdb restored
sql() { psql -XqAt -v ON_ERROR_STOP=1 "$@"; }

sql -d original -f tools/db-test/supabase-shim.sql
# Simulate a source project with automatic grants. The restore target
# starts with plain PostgreSQL defaults so the dump must preserve the ACLs.
sql -d original -f tools/db-test/hosted-grants.sql
# Roles are global to this cluster.
sed '/^create role /d' tools/db-test/supabase-shim.sql | sql -d restored
for file in supabase/migrations/*.sql supabase/seed.sql; do
  sql -d original -1 -f "$file"
done
# Keep the POS fixture's orders and payments for the duration of this test.
{
  echo 'set search_path to public, extensions;'
  cat tools/db-test/pgtap-shim.sql
  sed '/^create extension if not exists pgtap/d' supabase/tests/database/000_setup_helpers.test.sql
  if [[ "${1:-}" == --stress ]]; then
    # Run the rollback-only tests on native Postgres before retaining the POS
    # fixture. Any SQL error stops psql and any failed TAP line fails below.
    for suite in supabase/tests/database/*.test.sql; do
      [[ "$suite" == */000_* ]] && continue
      sed '/^create extension if not exists pgtap/d' "$suite"
      echo
    done
  fi
  sed '/^create extension if not exists pgtap/d; /^rollback;[[:space:]]*$/c commit;' supabase/tests/database/130_pos.test.sql
  echo 'create table auth.excluded_test(id int);'
} | sql -d original > "$scratch/fixture.tap"
if grep '^not ok ' "$scratch/fixture.tap"; then exit 1; fi
if [[ "${1:-}" == --stress ]]; then
  echo "Native PostgreSQL checks including retained POS fixture: $(grep -c '^ok ' "$scratch/fixture.tap")"
fi
[[ "$(sql -d original -c 'select count(*) from public.payments')" -gt 0 ]]

if [[ "${1:-}" == --stress ]]; then
  # Use only the disposable cluster above. All clients replay the same first
  # 25 sales, then each submits 25 of its own. Freeze the payloads up front.
  sql -d original <<'SQL'
create table tests.burst as
select i, tests.uuid('burst:queue:' || i) as request,
       tests.order_payload(tests.uuid('burst:order:' || i), tests.id('store.pst'),
         tests.uuid('130:shift'), tests.id('emp.eko'), 'PST-T1-SIM-' || lpad(i::text, 4, '0'),
         '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1,
         '{"payments":[{"method":"cash","tendered":5000}]}') as bill
from generate_series(1,225) i;
create table tests.outcomes (i int, status text not null);
grant select on tests.burst to authenticated;
grant insert on tests.outcomes to authenticated;
SQL
  cat > "$scratch/sync.sql" <<'SQL'
\set n :n + 1
\set sale case when :n <= 25 then :n else :n + 25 * :client_id end
begin;
select tests.act_as(tests.id('user.device_pst'));
insert into tests.outcomes select i, public.sync_push(request, 'order', 'upsert', bill) ->> 'status'
  from tests.burst where i = :sale;
commit;
SQL
  pgbench -n -c 8 -j 2 -t 50 -D n=0 -f "$scratch/sync.sql" original
  sql -d original <<'SQL'
do $$
begin
  if (select count(*) from tests.outcomes) <> 400
     or (select count(*) from tests.outcomes where status = 'duplicate') <> 175
     or (select count(distinct i) from tests.outcomes where status = 'applied') <> 225
     or (select count(*) from public.orders where order_number like 'PST-T1-SIM-%') <> 225
     or exists (
       select 1 from tests.burst b
       left join public.orders o on o.id = (b.bill ->> 'id')::uuid
       where o.status is distinct from 'completed' or o.change_total <> 1000
          or (select count(*) from public.payments p where p.order_id = o.id) <> 1
          or (select sum(amount) from public.payments p where p.order_id = o.id) <> 4000
          or (select count(*) from public.stock_movements m where m.reference_id = o.id and m.movement_type = 'sale') <> 1
     ) then raise exception 'Unexpected sale, retry, payment or inventory totals'; end if;
end;
$$;
SQL
  echo 'Verified 225 unique sales and 175 duplicates from 8 concurrent clients.'
fi

export BACKUP_DIR="$scratch/backups"
export SUPABASE_DB_URL="postgresql://postgres@127.0.0.1:$PGPORT/original"
export RESTORE_DB_URL="postgresql://postgres@127.0.0.1:$PGPORT/restored"

# Verify backup.sh rejects insecure TLS modes on remote hosts and password/key=value bypasses.
if SUPABASE_DB_URL="postgresql://postgres:secret@db.example.com:5432/postgres" PGSSLMODE=disable tools/backup/backup.sh; then
  exit 1
else
  test $? -eq 2
fi
if SUPABASE_DB_URL="postgresql://postgres:secret@db.example.com:5432/postgres?sslmode=prefer" tools/backup/backup.sh; then
  exit 1
else
  test $? -eq 2
fi
if SUPABASE_DB_URL="postgresql://postgres@127.0.0.1:$PGPORT/original?password=secret" tools/backup/backup.sh; then
  exit 1
else
  test $? -eq 2
fi
if SUPABASE_DB_URL="host=127.0.0.1 port=$PGPORT user=postgres password=secret dbname=original" tools/backup/backup.sh; then
  exit 1
else
  test $? -eq 2
fi

tools/backup/backup.sh
dumps=("$BACKUP_DIR"/*.dump)
dump="${dumps[0]}"
# Exercise the host and checksum checks before importing any rows.
if RESTORE_DB_URL="$RESTORE_DB_URL?test=1" tools/backup/restore-drill.sh "$dump"; then
  exit 1
else
  test $? -eq 2
fi
cp "$dump" "$BACKUP_DIR/bad.dump"
printf '%064d  bad.dump\n' 0 > "$BACKUP_DIR/bad.dump.sha256"
if tools/backup/restore-drill.sh "$BACKUP_DIR/bad.dump"; then exit 1; fi
# Sidecar referencing a different valid filename must be rejected.
cp "$dump" "$BACKUP_DIR/spoof.dump"
cp "$dump.sha256" "$BACKUP_DIR/spoof.dump.sha256"
if tools/backup/restore-drill.sh "$BACKUP_DIR/spoof.dump"; then exit 1; fi
rm -f "$BACKUP_DIR/spoof.dump" "$BACKUP_DIR/spoof.dump.sha256"
tools/backup/restore-drill.sh "$dump"
# Confirm that the restored database also enforces the payment and
# staff RPC boundaries and the terminal's QRIS column permissions.
{
  echo 'set search_path to public, extensions;'
  cat tools/db-test/pgtap-shim.sql
  for suite in supabase/tests/database/{250_service_permissions,260_client_grants}.test.sql; do
    sed '/^create extension if not exists pgtap/d' "$suite"
    echo
  done
} | sql -d restored > "$scratch/permissions.tap"
if grep -E '^(not ok |# Looks like)' "$scratch/permissions.tap"; then exit 1; fi
[[ "$(grep -c '^1\.\.' "$scratch/permissions.tap")" -eq 2 ]]
grep -q '^ok ' "$scratch/permissions.tap"
echo "Restored permission checks: $(grep -c '^ok ' "$scratch/permissions.tap")"
for database in original restored; do
  sql -d "$database" > "$scratch/$database.check" <<'SQL'
-- Compare all business and sign-in rows, independent of physical ordering.
select format('select %L, count(*), md5(string_agg(to_jsonb(t)::text, '''' order by to_jsonb(t)::text)) from %I.%I t;',
              schemaname||'.'||tablename, schemaname, tablename)
from pg_tables where schemaname in ('public','app')
   or (schemaname = 'auth' and tablename in ('users','identities'))
order by schemaname, tablename
\gexec
select n.nspname, p.oid::regprocedure, md5(p.prosrc)
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('public','app') order by 1, p.oid::regprocedure::text, 3;
SQL
done
diff -u "$scratch/original.check" "$scratch/restored.check"
# Never overwrite the successfully restored dataset.
if tools/backup/restore-drill.sh "$dump"; then exit 1; else test $? -eq 2; fi
echo 'Backup round trip passed.'
