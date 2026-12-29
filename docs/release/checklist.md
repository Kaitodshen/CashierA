# Release checklist

Use a fresh copy for each release candidate. Record the commit, date, platform and results with the release notes.

## Existing installations

- [ ] Compare the target's migration versions and schema with the release. Reconcile any missing or out-of-order versions in a private staging copy before applying changes. Preserve the original migration sources and take a restorable backup. Do not mark migrations applied to silence a history mismatch.
- [ ] Rehearse the upgrade with synthetic orders and pending payments. Confirm that existing paid timestamps, payment references, staff login links and store assignments are unchanged. Run `node tools/db-test/run.mjs --legacy-staff --hosted-grants --gateway --stress` to simulate a four-column staff directory and automatic grants.
- [ ] If version `20261229000300` was already applied from an earlier revision, review the installed functions and prepare a forward migration for any differences. Editing a file cannot upgrade a database that has already recorded that version.
- [ ] Verify the five functions listed in [deployment](deploy.md#2-midtrans-dynamic-qris), including `qris-status`. Use a sandbox merchant for payment tests. Verify the status check, cancellation, signed webhook and return-evidence flow before switching any register.

## 1. Phase 10 code and migration checks

- [ ] Confirm the release commit passes [CI](../../.github/workflows/ci.yml). Check formatting, analysis, core and app tests, database assertions, Node tests, Deno type checks and the web release build.
- [ ] Capture phone and tablet screens on both revisions with the same clock and fixtures. Run `flutter test --run-skipped --tags screenshots --update-goldens test/screenshots` in `app/` and compare `test/screenshots/out/`.
- [ ] Run `node tools/db-test/run.mjs --gateway --stress` and `bash tools/backup/test.sh --stress` with PostgreSQL 17 and pgbench. Check the restore drill on an isolated Supabase instance with matching Auth and extensions.
- [ ] Confirm migration version `20261108002200` is available. Test the migration against existing staging data. Reconcile sale, payment, stock and audit totals.
- [ ] Run the database suite against a disposable Supabase test instance. Never run the suite in production.
- [ ] Test two terminals selling and receiving stock while offline. Reconnect them and compare balances, dining tables, orders, loyalty points and receivables with the back office.
- [ ] Confirm the terminal access (`20261109002300`), staff invitations (`20261118002200`), offline sales (`20261222002300`), QRIS verification (`20261229000100`), shift reconciliation (`20261229000200`), and security hardening (`20261229000300`, `20261229000400`) migrations are applied in order before releasing the combined app.
- [ ] Apply the QRIS report (`20261229000500`), payment permissions (`20261229000600`) and client grants (`20261229000700`) migrations before the updated app. Verify full-period totals and unmatched payments beyond the first 500 charges, including a partial return. Retire clients using the capped legacy list.
- [ ] Run the service and client permission suites on a disposable restore. Verify that a paired terminal receives its own QRIS status updates and can complete a sale. Keep the simulated grants fixture in the local test harness.
- [ ] Run `go test ./...` and `go vet ./...` in `tools/desk/` with Go 1.25 or newer before compiling `CashierA-Desk.exe`.
- [ ] Take a till offline, sell with a promo, switch the promo off, reconnect. The sale is booked and a `SALE_REVIEW` alert appears.
- [ ] Revoke a till with unsent sales, then pair it again with the same store. The sales arrive and the old shift can be closed.
- [ ] Try pairing a till that has unsent sales with another store. Cancel first and check that the queue is intact. After confirming a switch, verify that the old items are in `sync_recovery` with their original identifiers and the new store has an empty queue.
- [ ] Compare partial and full refunds, tax, service charge and cash rounding with store policy and X/Z reports.
- [ ] Test lost QRIS responses, cancellation while pending, a customer paying during cancellation and restarting after a payment. Reconcile paid charges with orders before asking anyone to pay again.

## 2. Production project ([deploy.md](deploy.md) §1–2)

- ⬜ Pro plan, Singapore region; daily backups visible under **Database → Backups**.
- ⬜ Migrations pushed, with no seed. Anonymous sign-ins on, with CAPTCHA.
- ⬜ Owner account, stores, staff and PINs created. The demo PINs from `seed.sql` don't exist in production.
- ⬜ The Midtrans **production** server key is set as a function secret, and `MIDTRANS_IS_PRODUCTION=true`.
- ⬜ All five Edge Functions are deployed (`qris-create`, `qris-status`, `qris-cancel`, `midtrans-webhook`, `staff-invite`); only `midtrans-webhook` uses `--no-verify-jwt`, `ALLOWED_ORIGINS` is set to your web admin origin (plus `http://127.0.0.1:49376` if using Desk), and the webhook URL is set in the Midtrans dashboard.
- ⬜ Sandbox run done: QRIS paid, a QR left to expire, a QR cancelled, a duplicate webhook resent from the dashboard. Each matches Pembayaran QRIS.
- ⬜ No secret in the repository: `git grep -n "Mid-server-"` shows only the fake test key `SB-Mid-server-TEST`.

## 3. Builds ([deploy.md](deploy.md) §3–5)

- ⬜ `pubspec.yaml` version bumped (the build number always goes up).
- ⬜ `config/prod.json` points at production and has the anon key only.
- ⬜ Android: signed with the upload key, not the debug key (`keytool -printcert -jarfile app-release.apk` shows the company certificate). The AAB is uploaded to the internal testing track.
- ⬜ Windows: the installer installs, upgrades over the previous version keeping the pairing, and uninstalls cleanly.
- ⬜ Web: back office served over HTTPS with HTTP security headers (`Content-Security-Policy: frame-ancestors 'none'`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`), and sign-in works.

## 4. On real devices

- ⬜ Pair one Android tablet and one Windows PC to a store.
- ⬜ Cash sale: receipt printed, drawer opens, the sale reaches the server.
- ⬜ Dynamic QRIS sale with a real e-wallet (a small amount): paid within seconds, receipt shows QRIS, payment booked.
- ⬜ Offline: pull the network, sell cash and static QRIS, reconnect. The outbox empties and nothing is duplicated.
- ⬜ Shift close with a Z report; the X/Z on the terminal matches the back office.
- ⬜ F&B store (if any): kitchen and bar tickets print; the kitchen display updates.

## 5. Safety net ([backups.md](backups.md))

- ⬜ `tools/backup/backup.sh` is scheduled. Last night's dump exists in two places.
- ⬜ A restore drill was done this month; row counts were compared and the date written down.
- ⬜ Rollback plan: the previous APK/installer is kept. Migrations are additive, so an older app keeps working on the newer schema.

## 6. People

- ⬜ Store managers know the new screens (Pembayaran QRIS and its "Dibayar, tanpa penjualan" and "Kembalikan" flags).
- ⬜ Who to call when the gateway is down: cashiers switch to the QRIS sticker (static) or cash.
