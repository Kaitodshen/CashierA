#!/usr/bin/env bash
# Nightly logical backup of the CashierA database (docs/release/backups.md).
#
#   SUPABASE_DB_URL='postgresql://postgres.<ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/postgres' \
#   BACKUP_DIR=/srv/cashiera-backups KEEP_DAYS=30 tools/backup/backup.sh
#
# Writes <BACKUP_DIR>/cashiera-YYYYmmdd-HHMMSS.dump (pg_dump custom format,
# public + app schemas and auth.users, i.e. everything CashierA owns) and a
# .sha256 next to it, then deletes dumps older than KEEP_DAYS. Use the session
# pooler or direct connection (port 5432), not the transaction pooler.
# pg_dump must be the same major version as the server (17) or newer.
set -euo pipefail
umask 077

: "${SUPABASE_DB_URL:?set SUPABASE_DB_URL (keep it out of shell history)}"
BACKUP_DIR="${BACKUP_DIR:-./backups}"
KEEP_DAYS="${KEEP_DAYS:-30}"

mkdir -p "$BACKUP_DIR"
stamp="$(date -u +%Y%m%d-%H%M%S)"
file="$BACKUP_DIR/cashiera-$stamp.dump"
trap 'rm -f "$file.partial"' ERR EXIT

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

# Note: never combine --schema with --table in pg_dump, because --table
# silently disables --schema. Use wildcard --table patterns for public/app.
pg_dump "$SCRUBBED_DB_URL" \
  --format=custom --compress=9 --no-owner --no-privileges \
  --table='public.*' --table='app.*' \
  --table=auth.users --table=auth.identities \
  --file="$file.partial"

# Quick self-check on the partial archive BEFORE publishing or writing .sha256.
# Capture the TOC into a variable so `set -o pipefail` + `grep -q` cannot fail
# with SIGPIPE (141).
toc="$(pg_restore --list "$file.partial")"
for t in orders payments stock_levels audit_log gateway_charges; do
  grep -q " TABLE DATA public $t " <<<"$toc" \
    || { echo "backup check failed: no data for $t" >&2; exit 1; }
done

mv "$file.partial" "$file"

if command -v sha256sum >/dev/null; then
  (cd "$BACKUP_DIR" && sha256sum "$(basename "$file")" > "$(basename "$file").sha256")
fi

find "$BACKUP_DIR" -name 'cashiera-*.dump*' -type f -mtime +"$KEEP_DAYS" -delete
echo "backup ok: $file ($(du -h "$file" | cut -f1))"
