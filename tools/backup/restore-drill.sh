#!/usr/bin/env bash
# Restore drill: load a dump into an EMPTY scratch database and print row
# counts for reconciliation. Never point RESTORE_DB_URL at production.
#
#   RESTORE_DB_URL='postgresql://postgres:postgres@localhost:54322/postgres' \
#   tools/backup/restore-drill.sh backups/cashiera-20261107-020000.dump
#
# Start a separate Supabase stack without the repo migrations and seeds.
# See docs/release/backups.md for target prerequisites.
set -euo pipefail
umask 077

dump="${1:?usage: restore-drill.sh <file.dump>}"
: "${RESTORE_DB_URL:?set RESTORE_DB_URL to a local scratch database}"

# Strict localhost allowlist: only permit localhost, 127.0.0.1, or ::1.
local_url='^postgres(ql)?://([^/@?#]+@)?(localhost|127[.]0[.]0[.]1|\[::1\])(:[0-9]+)?/[a-zA-Z0-9_-]+$'
if [[ ! "$RESTORE_DB_URL" =~ $local_url ]]; then
  echo "refusing: use a localhost PostgreSQL URI with a database name and no query parameters" >&2
  exit 2
fi
# libpq can otherwise use inherited settings independently of the URL host.
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS PGPASSFILE

if [ -f "$dump.sha256" ]; then
  dump_base="$(basename -- "$dump")"
  sha_lines=0
  sha_entry=""
  while IFS= read -r line || [ -n "$line" ]; do
    sha_lines=$((sha_lines + 1))
    sha_entry="$line"
  done < "$dump.sha256"
  # Coreutils uses either a space (legacy text) or '*' (binary) mode marker.
  sha_re='^([0-9a-fA-F]{64}) [ *](.+)$'
  if [ "$sha_lines" -ne 1 ] || [[ ! "$sha_entry" =~ $sha_re ]] || [ "${BASH_REMATCH[2]}" != "$dump_base" ]; then
    echo "refusing: checksum file $dump.sha256 must contain a single SHA-256 entry for $dump_base" >&2
    exit 1
  fi
  (cd "$(dirname -- "$dump")" && sha256sum -c -- "$dump_base.sha256")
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

# Restore to a fresh local platform database only. Refuse any existing
# CashierA installation. Keep the platform Auth schema and its dependencies.
empty="$(psql -XAt -v ON_ERROR_STOP=1 "$SCRUBBED_DB_URL" -c "
  select to_regnamespace('app') is null
    and to_regclass('public.orders') is null
    and not exists (select from auth.users)
    and not exists (select from auth.identities)")"
[[ "${empty%$'\r'}" == t ]] || { echo "refusing: expected an empty scratch database" >&2; exit 2; }

# Explicit list order is important: auth.identities references auth.users.
# Bootstrap the app schema in this same transaction. The platform already
# owns public, auth, extensions and storage. Keep the application grants.
toc="$(pg_restore --list "$dump")"
for entry in 'TABLE DATA auth users' 'TABLE DATA auth identities' 'SCHEMA - app' 'FUNCTION app'; do
  grep -Fq " $entry " <<<"$toc" || { echo "incomplete dump: $entry missing" >&2; exit 1; }
done
restore_list="$(mktemp)"
trap 'rm -f "$restore_list"' EXIT
{
  grep -F ' TABLE DATA auth users ' <<<"$toc"
  grep -F ' TABLE DATA auth identities ' <<<"$toc"
  grep -F ' SCHEMA - app ' <<<"$toc"
  grep -E ' ACL - SCHEMA (app|public) ' <<<"$toc" || true
  pg_restore --list --schema=public --schema=app "$dump"
} > "$restore_list"
pg_restore --dbname="$SCRUBBED_DB_URL" --no-owner --single-transaction \
  --exit-on-error --use-list="$restore_list" "$dump"

psql -X "$SCRUBBED_DB_URL" -v ON_ERROR_STOP=1 -At <<'SQL'
select 'stores',          count(*) from public.stores
union all select 'orders',          count(*) from public.orders
union all select 'payments',        count(*) from public.payments
union all select 'stock_levels',    count(*) from public.stock_levels
union all select 'audit_log',       count(*) from public.audit_log
union all select 'gateway_charges', count(*) from public.gateway_charges;
select 'latest order', max(created_at) from public.orders;
SQL
echo "restore drill finished: compare the counts with the production dashboard"
