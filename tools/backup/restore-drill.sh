#!/usr/bin/env bash
# Restore drill: load a dump into an EMPTY scratch database and compare row
# counts with what the dump says. Never point RESTORE_DB_URL at production.
#
#   RESTORE_DB_URL='postgresql://postgres:postgres@localhost:54322/postgres' \
#   tools/backup/restore-drill.sh backups/cashiera-20261107-020000.dump
#
# A fresh `supabase start` (local stack) is a good scratch target: it has the
# auth schema and roles the dump expects.
set -euo pipefail

dump="${1:?usage: restore-drill.sh <file.dump>}"
: "${RESTORE_DB_URL:?set RESTORE_DB_URL to a local scratch database}"

# Strict localhost allowlist: only permit localhost, 127.0.0.1, or ::1.
if [[ "$RESTORE_DB_URL" != *://* ]]; then
  echo "refusing: RESTORE_DB_URL must be a postgresql:// URI pointing at localhost" >&2
  exit 2
fi
authority="${RESTORE_DB_URL#*://}"
authority="${authority%%/*}"
authority="${authority%%\?*}"
authority="${authority##*@}"
if [[ "$authority" == \[*\]* ]]; then
  host="${authority#\[}"
  host="${host%%\]*}"
else
  host="${authority%%:*}"
fi
host_lc="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
case "$host_lc" in
  localhost|127.0.0.1|::1) ;;
  *)
    echo "refusing: RESTORE_DB_URL host '$host' is not localhost, 127.0.0.1, or ::1" >&2
    exit 2
    ;;
esac

if [ -f "$dump.sha256" ]; then
  (cd "$(dirname "$dump")" && sha256sum -c "$(basename "$dump").sha256")
elif [ "${ALLOW_MISSING_CHECKSUM:-0}" = "1" ]; then
  echo "warning: skipping missing checksum file $dump.sha256 (ALLOW_MISSING_CHECKSUM=1)" >&2
else
  echo "refusing: checksum file $dump.sha256 is missing (set ALLOW_MISSING_CHECKSUM=1 to override)" >&2
  exit 1
fi

# Scrub password from CLI argv so ps / /proc/<pid>/cmdline never exposes it.
SCRUBBED_DB_URL="$RESTORE_DB_URL"
if [[ "$RESTORE_DB_URL" =~ ^([a-zA-Z][a-zA-Z0-9+.-]*://)([^/@:]+):([^/@]*)@(.+)$ ]]; then
  scheme="${BASH_REMATCH[1]}"
  user="${BASH_REMATCH[2]}"
  raw_pass="${BASH_REMATCH[3]}"
  rest="${BASH_REMATCH[4]}"
  decoded_pass=""
  s="$raw_pass"
  while [[ "$s" =~ ^([^%]*)%([0-9a-fA-F]{2})(.*)$ ]]; do
    decoded_pass+="${BASH_REMATCH[1]}"
    printf -v ch "\\x${BASH_REMATCH[2]}"
    printf -v ch '%b' "$ch"
    decoded_pass+="$ch"
    s="${BASH_REMATCH[3]}"
  done
  decoded_pass+="$s"
  export PGPASSWORD="$decoded_pass"
  SCRUBBED_DB_URL="${scheme}${user}@${rest}"
fi

# Restore auth data without --clean (dropping auth.users fails against Supabase
# auth.sessions/storage.objects FKs), then restore public + app cleanly.
pg_restore --dbname="$SCRUBBED_DB_URL" --no-owner --no-privileges --exit-on-error \
  --data-only --schema=auth "$dump"
pg_restore --dbname="$SCRUBBED_DB_URL" --no-owner --no-privileges --exit-on-error \
  --clean --if-exists --schema=public --schema=app "$dump"

psql "$SCRUBBED_DB_URL" -v ON_ERROR_STOP=1 -At <<'SQL'
select 'stores',          count(*) from public.stores
union all select 'orders',          count(*) from public.orders
union all select 'payments',        count(*) from public.payments
union all select 'stock_levels',    count(*) from public.stock_levels
union all select 'audit_log',       count(*) from public.audit_log
union all select 'gateway_charges', count(*) from public.gateway_charges;
select 'latest order', max(created_at) from public.orders;
SQL
echo "restore drill finished: compare the counts with the production dashboard"
