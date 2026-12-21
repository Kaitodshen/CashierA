#!/usr/bin/env bash
# Nightly logical backup of the CashierA database (docs/release/backups.md).
#
#   SUPABASE_DB_URL='postgresql://postgres.<ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/postgres' \
#   BACKUP_DIR=/srv/cashiera-backups KEEP_DAYS=30 tools/backup/backup.sh
#
# Writes <BACKUP_DIR>/cashiera-YYYYmmdd-HHMMSS.dump (pg_dump custom format,
# public + app schemas, auth.users and auth.identities) and a
# .sha256 next to it, then deletes dumps older than KEEP_DAYS. Use the session
# pooler or direct connection (port 5432), not the transaction pooler.
# pg_dump must be the same major version as the server (17) or newer.
set -euo pipefail
umask 077

: "${SUPABASE_DB_URL:?set SUPABASE_DB_URL (keep it out of shell history)}"
BACKUP_DIR="${BACKUP_DIR:-./backups}"
KEEP_DAYS="${KEEP_DAYS:-30}"

command -v sha256sum >/dev/null
[[ "$KEEP_DAYS" =~ ^[0-9]+$ ]] || { echo "invalid retention" >&2; exit 2; }
mkdir -p "$BACKUP_DIR"
stamp="$(date -u +%Y%m%d-%H%M%S)"
file="$BACKUP_DIR/cashiera-$stamp.dump"
trap 'rm -f "$file.partial"' EXIT

# Scrub password from CLI argv so ps / /proc/<pid>/cmdline never exposes it.
SCRUBBED_DB_URL="$SUPABASE_DB_URL"
if [[ "$SUPABASE_DB_URL" =~ ^([a-zA-Z][a-zA-Z0-9+.-]*://)([^/@:]+):([^/@]*)@(.+)$ ]]; then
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

# A single snapshot includes functions, types and both sign-in tables.
# --table would discard schema selection and omit non-table dependencies.
# Exclude other Auth relations (sessions, refresh tokens, etc.).
excluded="$(psql -XAt -v ON_ERROR_STOP=1 "$SCRUBBED_DB_URL" -c "
  select relname from pg_class
  where relnamespace = 'auth'::regnamespace and relkind in ('r','p','m','f','S','v')
    and relname not in ('users','identities')")"
exclude=()
while IFS= read -r name; do
  [[ -n "$name" ]] || continue
  [[ "$name" =~ ^[a-zA-Z0-9_]+$ ]] || { echo "unexpected auth relation" >&2; exit 1; }
  exclude+=("--exclude-table=auth.\"$name\"")
done <<< "$excluded"

pg_dump "$SCRUBBED_DB_URL" \
  --format=custom --compress=9 --no-owner \
  --schema=public --schema=app --schema=auth "${exclude[@]}" \
  --file="$file.partial"

toc="$(pg_restore --list "$file.partial")"
for t in 'auth users' 'auth identities' 'public orders' 'public payments' \
         'public stock_levels' 'public audit_log' 'public gateway_charges'; do
  grep -Fq " TABLE DATA $t " <<<"$toc" \
    || { echo "backup check failed: no data for $t" >&2; exit 1; }
done
if ! grep -Fq ' FUNCTION app ' <<<"$toc" ||
   grep -F ' TABLE DATA auth ' <<<"$toc" | grep -Ev ' TABLE DATA auth (identities|users) ' >&2; then
  echo "backup check failed: missing functions or unexpected auth data" >&2
  exit 1
fi

mv "$file.partial" "$file"
(cd "$BACKUP_DIR" && sha256sum "$(basename "$file")" > "$(basename "$file").sha256")

find "$BACKUP_DIR" -name 'cashiera-*.dump*' -type f -mtime +"$KEEP_DAYS" -delete
echo "backup ok: $file ($(du -h "$file" | cut -f1))"
