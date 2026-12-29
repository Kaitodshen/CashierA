# CashierA release audit

The local working copy on `main` started at `4b185c7`. The results below include the fixes made during this audit. No GitHub push, production migration, live payment or hardware command was performed.

**Decision** — Continue with isolated staging and supervised device testing. Keep live automatic settlement and automated refunds disabled until the merchant and hardware checks below pass.

## Findings and fixes

| Priority | Finding | Change and evidence |
| --- | --- | --- |
| High | The QRIS screen added up only the newest 500 charges. Older paid bills without a sale and outstanding returns could be missing. | [Migration 00500](../../supabase/migrations/20261229000500_gateway_charge_report.sql) computes totals over the authorized store and date range, then returns 50 detail rows. The screen now keeps totals while paging, filters all unmatched bills and shows an error with retry instead of a misleading zero. A fixture with 551 eligible records reached the last unmatched payment in 12 pages without gaps or repeats, including tied timestamps. It excluded another store and the next local day. |
| High | On Windows, the backup tool could reject a valid Auth relation or a valid binary checksum file. The test server also tried to open a Unix socket in a Git Bash path. | The scripts now handle native line endings and both standard checksum markers, check the exact filename and use loopback TCP for the drill. An isolated restore matched business data, sign-in rows and function bodies. Damaged and renamed dumps and a nonempty destination were refused. |
| Defense in depth | Initial grants included direct write privileges on ledger tables. Row-level policies already blocked client writes. No unauthorized payment was demonstrated. | [Migration 00600](../../supabase/migrations/20261229000600_payment_write_privileges.sql) removes unnecessary privileges on payments, refunds, receivable payments, gateway charges, return evidence, audit and sync records. [Permission tests](../../supabase/tests/database/250_service_permissions.test.sql) check table and column grants, row security, private data and eight service-only functions. |
| Medium | The test renderer drew receipt text as blocks. The fallback could print the same business and store name twice. | The preview uses bundled Fira Code. The receipt builder compares the effective heading with the store name. The phone and tablet captures were regenerated and inspected. Paper output remains a separate check. |
| Test coverage | CI omitted concurrent sync, the backup drill, Windows Desk and the loopback preview tests. | [CI](../../.github/workflows/ci.yml) now includes these jobs. The local checks ran on Windows. The new hosted runner configuration still needs its first GitHub run. |

## Local evidence

| Area | Observed result |
| --- | --- |
| Database | 31 migrations and seed data applied. All 651 assertions in 29 SQL files passed on PGlite. The same suites ran with the test shim on native PostgreSQL 17.12. Its log includes 12 additional checks from repeating the POS fixture for the backup. |
| Concurrent checkout | Eight pgbench clients on two threads submitted 400 transactions to one synthetic register. All succeeded. There were 225 unique sales, 175 recognized duplicates and exactly one payment and stock deduction per sale. The final run averaged 74.34 ms per transaction and 107.61 transactions per second. |
| Offline recovery | 300 sales, 300 retries and 300 requeued copies on a single embedded connection. Checked Rp 1,200,000 net sales, Rp 300,000 change, stock and Rp 1,300,000 closing cash including the float. The final run measured p50 18.5 ms, p95 62.7 ms and maximum 105.7 ms including queue time. |
| QRIS | 32 simultaneous simulated deliveries of one settlement produced exactly one transition. Tests also covered a missing provider response, wrong amount or identity, cancellation races, duplicate events, split payments and partial return evidence. |
| Restore | 227 orders, 228 payments, 138 stock balances and 311 audit records restored. The backup fixture contained zero gateway charges. The QRIS tests ran separately. |
| Flutter | 417 passing cases in the full run. Four opt-in screenshot suites ran separately with 38 passing cases. After the final receipt adjustment, 26 focused tests passed, including the new duplicate-heading case. The focused count overlaps the full suite. |
| Shared package | 157 Dart VM cases and 13 JavaScript money and allocation cases passed. Formatting and static analysis passed. |
| Server and desktop | 52 Node tests passed across Edge Functions and preview serving. Six Deno entry points type-checked against the frozen lockfile. Four Windows Desk tests and Go vet passed with Go 1.27.5. |
| App build | Formatting, fatal-info analysis and the release web build passed with Flutter 3.50.0 and Dart 3.14.0. CI and the iPad workflow now use the same Flutter version as the local build to match the locked test dependencies. No production configuration was supplied. |
| Dependency and secret checks | OSV returned no matches for 209 public Pub and nine npm package/version pairs. npm audit for the database tool and Deno audit for the function lockfile reported no known issues. A pattern scan of tracked files found examples and test values, with no confirmed live credential in the matches. This does not cover Git history, all native dependencies, ignored files or hosted secrets. |

These are short, bounded tests on this PC with synthetic data. Timing varied with other builds on the machine. The figures do not predict hosted capacity or end-to-end payment speed. The security review covered application controls, permissions, tenant separation, payment verification, dependency advisories, backups and local regression tests. It did not include a penetration test of any deployed system, a manual review of every line, or a guarantee of security.

## Before the pilot

1. Apply both new migrations on a disposable Supabase staging copy before updating the app. Compare counts and totals with the prior version. Retire older clients that still use the 500-row list. Exercise real Auth, API permissions, Realtime and Edge configuration. Verify restored QRIS charges and refund evidence with nonempty staging fixtures.
2. Run the [release checklist](checklist.md) on the pinned CI version, then test separate terminals reconnecting and a sustained store-sized workload. Monitor database latency, queue depth, lock waits and failure rates. Time the longest allowed QRIS report period using staging volumes. Each page computes fresh totals, so new activity can change them between requests.
3. With merchant sandbox access, confirm provider status, callbacks, expiry, delayed payment, partial refunds and reconciliation against settlement reports. Keep BCA EDC payments visibly manual until the merchant integration can verify them independently. A manual entry or a customer's screen is insufficient evidence of automatic settlement.
4. Follow the [on-site checklist](../phase-4-printer-and-drawer.md) with the iPad, BCA terminal, Ethernet printer and any attached drawer. Include paper loss, power loss, app restart, uncertain delivery and a marked reprint. Reconcile a mixed shift to the rupiah. Approve a limited live pilot separately.

## Repeat locally

Use a disposable checkout with the project dependencies installed. The backup script creates its own temporary password-protected PostgreSQL cluster. It needs Bash, PostgreSQL 17 including pgbench, OpenSSL and coreutils. Never point the tests at a live store.

```sh
node tools/db-test/run.mjs --gateway --stress
bash tools/backup/test.sh --stress
node --test "supabase/functions/tests/*.test.ts" tools/pos-preview/serve.test.mjs
deno audit --frozen-lockfile --lock=supabase/functions/deno.lock
npm audit --prefix tools/db-test --ignore-scripts
(cd tools/desk && go test ./... && go vet ./...)
(cd packages/cashiera_core && dart analyze --fatal-infos && dart test && dart test -p node test/money_test.dart test/pricing/allocation_test.dart)
(cd app && dart format --output=none --set-exit-if-changed lib test tool/pos_preview && flutter analyze --no-pub --fatal-infos && flutter test --no-pub)
(cd app && flutter build web --release --no-pub --no-wasm-dry-run --no-web-resources-cdn)
```
