# Backups and restore

CashierA keeps two kinds of backup. Neither replaces the other.

| Layer | What | Where | Who |
|---|---|---|---|
| Supabase daily backups (Pro plan) | Whole database, last 7 days. Point-in-time recovery is an optional add-on | Supabase | Automatic. Check them under **Database → Backups** |
| Nightly `pg_dump` | CashierA's schemas (`public`, `app`) and the sign-in users, kept for 30 days | Your own storage, outside Supabase | `tools/backup/backup.sh` on a schedule |

The nightly dump provides a separate copy of business data. Keep separate backups of Storage files and platform configuration. The dump excludes Auth sessions, other Auth tables, Supabase migration history, Storage policies and Realtime publication settings.

## Nightly dump

The backup host needs the following tools and credentials.

- A machine that is always on (office server, VPS or NAS).
- PostgreSQL 17 client tools (`psql`, `pg_dump`, `pg_restore`) or newer, matching the server major version or above. Use the same tools for the drill. Install Bash and `sha256sum`.
- The **session pooler** connection string, from **Project Settings → Database → Connection string → Session pooler**, port 5432.

```bash
export SUPABASE_DB_URL='postgresql://postgres.<ref>:<db password>@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres?sslmode=verify-full'
BACKUP_DIR=/srv/cashiera-backups KEEP_DAYS=30 tools/backup/backup.sh
```

`backup.sh` enforces TLS on remote hosts (defaulting `PGSSLMODE=verify-full` and rejecting `disable`, `allow`, or `prefer`), rejects `password=` query parameters or `key=value` connection strings, and enforces `chmod 700` on `BACKUP_DIR`. Keep the connection string in a file only the backup user can read, such as `/etc/cashiera-backup.env` with mode 600, never in the crontab line. This example runs at 02:00 WIB on a host configured for Jakarta time.

```cron
0 2 * * * . /etc/cashiera-backup.env && cd /opt/cashiera && tools/backup/backup.sh >> /var/log/cashiera-backup.log 2>&1
```

The script takes one snapshot of the business schemas and the two sign-in tables. It checks the archive for required tables and functions before publishing a UTC-stamped dump. Keep its SHA-256 sidecar alongside it. Only a successful backup triggers rotation of archives older than `KEEP_DAYS`.

Copy both files to independent encrypted storage. Treat the archive as sensitive because it includes user records and password hashes.

## Automated round trip

From the repository root, run `tools/backup/test.sh` as a non-root user with PostgreSQL 17 client and server binaries, pgcrypto, OpenSSL and `sha256sum` on PATH. It creates a short-lived local cluster with synthetic Supabase objects, checks business and identity data and stored functions after restore, and verifies that restoring twice is refused. Run the platform drill below as well.

## Restore drill (monthly)

Use a trusted archive created by the current script. Older dumps can lack application functions or entire tables. Create a new backup and test it before retiring old archives.

Start an isolated local Supabase instance in a fresh directory with Docker available. Check that the local ports are free. Run the following from the repository root. Keep the scratch instance separate from any development or production data.

```bash
repo="$PWD"
scratch="$(mktemp -d)"
cd "$scratch"
npx supabase@3.0.0 init
npx supabase@3.0.0 start
# Use the local database URL shown by the CLI. Replace the sample filename.
RESTORE_DB_URL='postgresql://postgres:postgres@localhost:54322/postgres' \
  "$repo/tools/backup/restore-drill.sh" /srv/cashiera-backups/cashiera-20261107-020000.dump
```

- The target must already contain the Supabase roles, extensions and empty Auth tables. Leave CashierA migrations and seed data unapplied. Use a loopback host with no URL query parameters.
- The drill verifies the checksum, imports users before identities and restores application objects and grants in one transaction. It refuses a populated CashierA target.
- Compare the printed counts and latest order with records captured at backup time. Reconcile payment totals, stock and representative reports. Record the elapsed restore time and the gap since the backup.
- After recording results, run `npx supabase@3.0.0 stop --no-backup` **in the isolated scratch directory** to discard that instance.

## Recovery after a disaster

1. Pause terminal sync while reconciling data. Preserve each terminal's local outbox.
2. For an existing project, use Supabase **Database → Backups → Restore** where available. For a lost project, validate the nightly archive locally first. Plan a controlled import into an empty replacement with compatible Auth tables and roles. Avoid applying migrations or seed data on top of restored objects.
3. Reconcile migration history. Restore Storage files, buckets, policies, Realtime publication membership, Auth configuration, secrets and Edge Functions separately. Check permissions, login and device pairing before allowing sync.
4. Rebuild the apps with the replacement project's configuration when needed. Reconcile transactions since the last snapshot, including transactions already acknowledged before the outage.
5. Resume sync and check QRIS charges without a sale, the audit log, stock balances and shift totals.
