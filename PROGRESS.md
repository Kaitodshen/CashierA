# Progress

State of `main` at `19a224f` (2026-12-30). All planned features are in the code and CI is green. Nothing in this repository records a run against a hosted Supabase project, a payment provider or store hardware, so those checks come before a pilot.

"Done (local only)" below means built and covered by automated tests, with no such run recorded.

## 1. Status by phase

| Phase | Status | Evidence |
|---|---|---|
| 0 · Architecture | Done | `docs/phase-0-architecture.md` |
| 1 · Database (schema, RLS, sync RPCs) | Done (local only) | Migrations `20261105000100` to `…1300`; pgTAP `000`–`110` |
| 2 · Flutter core (theme, routing, Drift, pairing, PIN, sync) | Done | `app/lib/core/sync`, `features/pairing`, `features/pin_login` |
| 3 · Catalog, inventory, import/export | Done | `…1400_catalog_rpc.sql`, `features/catalog`, `features/back_office` |
| 4 · Cashier, pricing, payments, receipts | Done | `packages/cashiera_core/lib/src/pricing`, `…1500_pos.sql`, `features/sell` |
| 5 · Shifts, X/Z, approvals, audit log, printing | Done (local only) | `…1600_shift_audit.sql`, `…1800_review_fixes.sql`, `features/shift`, `core/printing` |
| 6 · Customers, loyalty, kasbon | Done (local only) | `…1700_loyalty_kasbon.sql`, `core/pos/kasbon_service.dart`, `features/customers` |
| 7 · Dashboard and reports | Done (local only) | `…1900_reports.sql`, `features/reports` |
| 8 · F&B, kitchen display, transfers, purchase orders | Done (local only) | `…2000_purchasing_fnb.sql`, `features/fnb` |
| 9 · Dynamic QRIS, release tooling, backups | Done (local only) | `…2100_payment_gateway.sql`, `supabase/functions`, `tools/backup`, `docs/release` |
| 10 · Audit fixes and redesigned POS | Done (local only) | `20261108002200_audit_fixes.sql`, `20261109002300_terminal_access.sql`, PR 5 |

## 2. Added since the last update (2026-11-07)

- **Redesign:** new terminal and back-office screens, with screenshot suites in `app/test/screenshots`.
- **Stores and staff:** back-office pages for stores, staff, PINs and email invitations (`20261118002200_staff_invite.sql`, Edge Function `staff-invite`).
- **Offline sales:** sales made offline are booked and flagged for review instead of being lost when prices or promos changed. Re-pairing with the same store keeps unsent sales (`20261222002300_accept_offline_sales.sql`).
- **QRIS verification:** the provider's status is checked before a charge counts as paid, and an interrupted attempt can be resumed (`20261229000100_verify_qris.sql`, Edge Function `qris-status`, `tools/payments/recheck.ts`). See `docs/phase-2-provider-verification.md`.
- **Shift reconciliation:** cash, split payments and digital returns (`20261229000200_shift_reconciliation.sql`). See `docs/phase-3-shift-reconciliation.md`.
- **Receipts and drawer:** each sale has one saved receipt job, and the drawer is tracked separately (`core/printing/receipt_jobs.dart`). See `docs/phase-4-printer-and-drawer.md`.
- **Security hardening** (`20261229000300`, `…0400`, `…0600`, `…0700`): 6-digit PINs, a second approver for some actions, and fewer client write privileges.
- **QRIS report:** totals cover the whole period instead of the newest 500 charges (`20261229000500_gateway_charge_report.sql`).
- **Windows Desk and iPad:** a local Windows launcher for the web admin (`tools/desk`) and a manual workflow for an unsigned iPad build (`.github/workflows/ipad.yml`). See `docs/release/desk-ipad.md`.

## 3. Test results at `19a224f`

| Area | Result | Where it ran |
|---|---|---|
| Database | 32 migrations; 30 pgTAP files, 667 assertions passed. Also passed with a legacy staff directory and simulated hosted grants | CI, repeated 2026-12-31 |
| QRIS and sync under load | 32 simulated deliveries of one settlement gave one transition; 300 sales with retries reconciled | CI, repeated 2026-12-31 |
| Backup | Concurrent sync and the backup round trip passed on PostgreSQL 17 | CI |
| Edge Functions | 45 tests passed; Deno type check passed | CI; tests repeated 2026-12-31 |
| POS preview server | 7 tests passed | CI, repeated 2026-12-31 |
| Windows Desk | `go test` and `go vet` passed | CI on Windows, repeated on Linux 2026-12-31 |
| `cashiera_core` | 157 tests passed, plus 13 compiled to JavaScript | CI |
| App | 418 tests passed; 4 opt-in screenshot suites skipped; analyzer clean; web release build succeeded | CI |

The payment provider is simulated in all of these. CI is [run 52593464720](https://github.com/Kaitodshen/CashierA/actions/runs/52593464720).

## 4. Closed from the previous list

| Item | Now |
|---|---|
| A lost pairing marked every queued sale as failed | The outbox stops and keeps the item (`revocationErrorCodes` in `core/sync/sync_engine.dart`) |
| 4-digit PINs, bcrypt cost 10 | New PINs need 6 digits, weak ones are refused, cost is 12 (`20261229000400`) |
| All-store owners' PIN hashes sent to every terminal | Sent only to stores the owner is assigned to (`device_staff`) |
| No migration run on PostgreSQL 17 | Covered by the backup job in CI |
| Stray `GeneratedPluginRegistrant - Copy.java` | Not in the repository |
| Phase 6 to 9 branches not merged | Merged |

## 5. Known limits

- **Hosted Supabase:** no recorded run. Auth, Realtime, API permissions and Edge Function settings are untested there.
- **Devices:** no recorded run on Android, Windows or iPad, or with a real printer, drawer, scanner or EDC. The iPad workflow has never been run.
- **BCA EDC:** not integrated. EDC payments are checked by hand.
- **Refunds:** only on the terminal that made the sale (`core/pos/refund_service.dart`). Digital refunds must still be sent through the provider by a person.
- **Printing:** Bluetooth works over BLE only, not Classic (SPP). Logos are not printed.
- **`public.printers`:** unused by the app; printer setup is stored on each terminal.
- **PIN hashes:** assigned staff's hashes are stored on the terminal for offline login. A stolen terminal remains a risk (R2 in `docs/phase-0-architecture.md`), so revoke it promptly.
- **Tests:** there is no on-device integration test.

## 6. Risk checklist

- **RLS:** on for all 67 public tables, checked by `001_schema.test.sql`. Store isolation is checked by `010` and `150`.
- **Money:** `bigint` rupiah in the database and integer `Money` in Dart. The same schema test rejects floating-point columns.
- **Stock:** changed in the order's transaction with rows locked in a fixed order. It may go negative by design, which raises an alert (`030_stock_conflict.test.sql`).
- **Sync:** client-generated UUIDs with an inbox, so a retry is not booked twice.
- **Approvals:** the server requires another authorized employee for a void after printing and for opening the drawer without a sale, if the store has one. Every refund needs a separate approver. The paired terminal is trusted to have checked the PIN.

## 7. Next steps

1. **Staging Supabase.** Apply all migrations to a disposable project, then test sign-in, permissions, Realtime and the five Edge Functions. *Needs: a staging project from the owner.*
2. **Midtrans sandbox.** Test a paid, expired and cancelled QR, a repeated webhook, and a restart after payment. *Needs: a sandbox account.*
3. **Hardware at the store.** Follow `docs/phase-4-printer-and-drawer.md` with the iPad, Ethernet printer, drawer, scanner and EDC. *Needs: the devices and their models.*
4. **BCA.** Ask about ECR support for the existing EDC and access to the QRIS API (`docs/pos-payments-and-hardware-plan.md`). *Needs: the merchant contact.*
5. **Production and pilot.** Work through `docs/release/checklist.md`, then start with one store and one register. *Needs: the owner's separate approval.*

Keep automatic settlement and automated refunds off in live use until steps 1 to 3 pass (`docs/release/reaudit.md`).

## 8. Safe for Antigravity (UI only)

- Visual polish, and empty, loading and error states, using existing providers only.
- Phone layouts of the back-office pages.
- App icons, the splash screen and the text in the ARB files, keeping keys and placeholders.

## 9. Last updated

2026-12-31 · checked against `19a224f`
