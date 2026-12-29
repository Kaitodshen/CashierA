# Phase 2 · QRIS verification

**Local implementation tested. Provider acceptance is pending.** The PC tests use the real CashierA payment handlers, database rules and a simulated upstream service. They use no merchant credentials. The [practice register](http://127.0.0.1:5182/) remains a separate teaching tool. Its approval buttons never call the payment backend.

## At the counter

1. For dynamic QRIS the register saves a held bill with its attempt ID, then syncs the bill. The backend checks the terminal, store, shift, cashier, version, pricing arithmetic and remaining QRIS balance. The provider receives that attempt ID as its order reference.
2. Keep the goods until the payment is verified **and** the sale is finished. A screenshot, an expired countdown, a timeout or a missing provider record cannot prove payment or cancellation.
3. Select **Check QRIS status** if a confirmation is delayed. Automatic provider checks begin after ten seconds, with increasing intervals. Realtime and the three-second database poll remain independent of provider checks.
4. If cancellation cannot be confirmed, use **Hold bill**. After a restart, open **Held**, select the original bill and check its status on the original register. A retry keeps the original attempt ID. Do not ring up another bill for the same customer while payment is uncertain.
5. Once the verified payment appears, finish the sale. If the QR covers only part of the balance, collect only the remainder. A paid but unfinished sale can be recovered from Held. The background job updates payment evidence only. It cannot hand over goods, finish a sale or print.

## Evidence from the local tests

Run from the repository root with Node 24 or later and dependencies installed in `tools/db-test` and `app`.

```powershell
node --test "supabase/functions/tests/*.test.ts"
node tools/db-test/run.mjs --gateway
Push-Location app
try {
  flutter test --no-pub test/features/sell/qris_flow_test.dart test/features/sell/qris_money_test.dart test/pos_preview_test.dart
} finally {
  Pop-Location
}
```

| Scenario | Evidence |
|---|---|
| Lost create response | The handler recovers the original provider reference after a duplicate-order response. |
| Incorrect merchant, amount, currency, transaction or payment method | The stored charge cannot become paid on the mismatched response. A signed notification alone cannot approve a payment. |
| Same store, second device | Another paired terminal cannot retrieve the QR, cancel it, request an upstream check or take over the bill. |
| Duplicate settlement or repeated sale sync | The payment remains attached once to the same sale. |
| Lost notification, cancellation race or parked bill | A fresh lookup can recover the payment. A missing status keeps the attempt unresolved. |
| Disabled manual methods | The register omits disabled options and the database refuses a manual electronic payment that the store has disabled. Repayment entry excludes gateway options until it has its own verified payment flow. |

The [integration test](../tools/db-test/gateway.mjs) runs as distinct database roles in embedded PostgreSQL. It checks interleaved requests sequentially. Test concurrent requests over separate network connections in the provider sandbox before rollout.

## Sandbox acceptance

Follow the [deployment notes](release/deploy.md) in a dedicated sandbox. Use one merchant per deployment. Keep sandbox and live credentials and databases separate. Confirm that the sandbox account provides the QR payload required by the [Midtrans POS flow](https://docs.midtrans.com/docs/gopay-qris-pos-integration). A QR image link alone is insufficient for this adapter.

For this pilot, use only **cash and dynamic QRIS** in the test store. Disable manual QRIS, transfers, wallets and unconnected card methods. These settings are store-specific. Applying the migration alone does not disable existing methods. Drain unsynced sales before changing the settings.

Configure a trusted server scheduler to run [the recheck job](../tools/payments/recheck.ts) once a minute. Give it the sandbox Supabase URL, service role key and the same Midtrans configuration as the functions through a secret manager. Limit network access to the test project and the sandbox API. This job has no public HTTP route. It is not scheduled by a repository checkout.

```sh
flock -n /run/cashiera-recheck.lock deno run --cached-only --allow-env=SUPABASE_URL,SUPABASE_SERVICE_ROLE_KEY,MIDTRANS_SERVER_KEY,MIDTRANS_SIGNATURE_SECRET_KEY,MIDTRANS_MERCHANT_ID,MIDTRANS_IS_PRODUCTION,QRIS_EXPIRY_MINUTES --allow-net=<project-ref>.supabase.co,api.sandbox.midtrans.com tools/payments/recheck.ts
```

Warm the Deno cache during deployment (`deno cache tools/payments/recheck.ts` with a committed lockfile when online) so the scheduled run stays `--cached-only` with no unexpected registry fetches. Use `flock -n` (or equivalent scheduler non-overlap guard) so runs never pile up; `recheck.ts` also enforces upfront HTTPS/env validation and a 45-second overall timeout. Substitute the test project reference before running. Each pass checks up to twelve pending attempts with at most four provider calls at once. Checks share a 16-second cooldown with the register. Monitor nonzero exits, growing pending counts and unmatched payments. Investigate prolonged uncertainty in the merchant dashboard.

Before accepting a provider, exercise a real sandbox QR, an invalid notification, signature-key rotation, a delayed notification with the register closed, cancellation during payment, two terminals at once and a restart after approval. Match the provider record to the completed order and the back-office report. Record test references and outcomes without secret values or customer data.

## BCA access

Leave the working EDC at the counter. Ask the merchant representative about the [ECR interface](https://www.bca.co.id/-/media/Files/Bisnis/Produk/Penerimaan-Bisnis/merchant-bca/ketentuan-merchant-bca#page=4) for the existing model and separate eligibility for [dynamic QRIS MPM](https://ocean.bca.co.id/id/artikel/apa-itu-api-bca). A useful request in Indonesian follows.

> Kami sudah memakai EDC BCA di toko kami di Batam. Apakah model EDC kami mendukung integrasi ECR dengan aplikasi kasir iPad untuk kartu dan QRIS? Apakah kami juga bisa mendapatkan akses uji API QRIS MPM untuk membuat QR dinamis, menerima notifikasi pembayaran, mengecek status, dan menguji pembatalan? Mohon informasi persyaratan, biaya, dokumentasi resmi dan fasilitas uji tanpa mengganggu EDC yang sedang digunakan.

The BCA route remains unconnected. No customer payment, merchant enrollment, hardware test, live database migration or deployment was performed.
