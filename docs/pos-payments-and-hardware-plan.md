# CashierA checkout, payment verification and hardware plan

**Draft for review · Updated 29 December 2026 in Batam · Based on main at `e145fbd`**

The cashier needs two answers. **Can I hand over the goods?** and **What can I safely retry?** Only a completed sale authorizes handover. A pending payment, a customer's phone screen or a printout cannot authorize it. If money arrived and saving the sale failed, recover the sale without asking for money again.

**Progress.** Phase 1 runs on the [practice register](http://127.0.0.1:5182/). This isolated build has controllable outcomes and saves practice checkouts in the browser. Phase 2 includes local verification tests through the Midtrans adapter and an embedded PostgreSQL database. The store's BCA EDC remains in service. Provider sandbox acceptance, BCA enrollment and on-site hardware tests remain open. See the [Phase 2 test record](phase-2-provider-verification.md).

## 1. Pilot in Batam

**Keep the store's existing BCA EDC for card payments and evaluate BCA first for dynamic QRIS.** The receipt printer uses Ethernet. Its model and the EDC's integration capabilities are still unknown. Continue PC testing with simulated outcomes and the existing Midtrans adapter. Choose one live route per payment attempt. Never send an uncertain payment to another provider.

| Candidate | Why consider it | When to choose it |
|---|---|---|
| **BCA EDC** | The store already has the terminal. [BCA EDC](https://www.bca.co.id/id/edcbca) supports cards and can display dynamic QRIS when enabled. | Keep it for cards. Check the exact model and BCA's optional electronic cash register (ECR) interface for sending the amount, receiving approval and recovering an interrupted transaction. Confirm card and QRIS support separately. |
| **BCA QRIS MPM API** | The bank offers [QRIS creation, payment status, rechecks and refunds through its API](https://ocean.bca.co.id/id/artikel/apa-itu-api-bca). | Prefer for QRIS displayed on the iPad if BCA confirms access, pricing and testing. Having an EDC alone does not establish API access. |
| **Midtrans** | CashierA already has its QRIS integration. The [POS guide](https://docs.midtrans.com/docs/gopay-qris-pos-integration) covers a fixed bill amount, QR display, notification and status lookup. | Use its sandbox to test the flow. Consider it for automated QRIS alongside BCA cards if a direct BCA integration is unavailable or costs more overall. Confirm in-store activation, refunds, reports and customer apps. |
| **Xendit** | Its [QRIS channel](https://docs.xendit.co/docs/qris) and [payment notifications](https://docs.xendit.co/docs/payments-api-webhooks) offer another integration path. Refund support varies by issuer. | Consider if its confirmed onboarding, settlement, refund coverage or support is a better fit. Budget for a separate adapter and acceptance tests. |

**Batam check.** [Bank Indonesia's Riau Islands report](https://www.bi.go.id/id/publikasi/laporan/lpp/Documents/Laporan-Perekonomian-Provinsi-Kepulauan-Riau-November-2026.pdf#page=47) highlights visitors from Singapore and Malaysia. Ask each candidate to confirm inbound QRIS Antarnegara for the **exact dynamic QR channel and merchant ID**. Test participating apps from each target country, with the merchant name and IDR amount visible. Verify the payment reference, IDR amount received, payout and refund route. [Bank Indonesia recommends confirming support with the payment provider](https://www.bi.go.id/id/fungsi-utama/sistem-pembayaran/ritel/kanal-layanan/qris/qris-antarnegara/default.aspx). Account-specific coverage is still unknown.

**Commercial check.** Get written terms for the merchant category, transaction sizes, extra service costs, payout timing including weekends, support hours and refund handling. Compare quotes on the same basket mix. [Bank Indonesia's QRIS fee schedule](https://www.bi.go.id/id/publikasi/ruang-media/cerita-bi/Pages/mdr-qris.aspx) varies by category and amount. The merchant bears the QRIS fee. Keep fees separate from the customer's total. Verify the schedule again before launch.

### What the store would pay

For regular QRIS merchants, [BCA's schedule effective 1 October 2026](https://www.bca.co.id/id/informasi/news-and-features/2026/09/01/18/50/informasi-penyesuaian-merchant-discount-rate-mdr-transaksi-qris) covers dynamic, static and API QRIS. Fees below are examples of the merchant discount rate (MDR) on each whole transaction, excluding separate costs.

| Registered category | BCA QRIS rate | Rp 75.000 sale | Rp 250.000 sale | Rp 600.000 sale |
|---|---|---:|---:|---:|
| Micro (UMI) | 0% through Rp 500.000, then 0.3% above that threshold | Rp 0 | Rp 0 | Rp 1.800 |
| Small, medium or large (UKE, UME, UBE) | 0% through Rp 100.000, then 0.7% above that threshold | Rp 0 | Rp 1.750 | Rp 4.200 |

[Midtrans's public price list](https://midtrans.com/pricing) quotes 0.7% for QRIS and flags applicable VAT separately. Confirm how the merchant's category and thresholds appear on its invoice before estimating savings. Do not add BCA and Midtrans QRIS fees together for a bill routed through a single provider. Compare the actual net deposit, any setup or maintenance fees and the engineering effort for each route.

Card rates follow a different schedule. [BCA's EDC rates](https://www.bca.co.id/id/edcbca) for standard merchants include 0.15% for BCA debit and 2% for Visa or Mastercard credit. Midtrans publishes 2.9% plus Rp 2.000 for online credit cards. These are different acceptance channels. Use the store's signed terms for decisions.

### BCA integration checks before committing

1. Confirm the existing EDC model, QRIS activation and registered merchant category. Ask whether BCA can enable its [ECR interface](https://www.bca.co.id/-/media/Files/Bisnis/Produk/Penerimaan-Bisnis/merchant-bca/ketentuan-merchant-bca#page=4) for an iPad POS. Request the supported connection, test process, costs and official interface documents. Keep the printer network separate from this decision.
2. For an ECR connection, test that the register sends the exact total and can match the merchant terminal's approved result to the locked bill. Confirm lookup, cancellation, reversal, duplicate handling and batch settlement. A printed EDC slip or a reference typed by staff cannot set the automatic verification flag.
3. For QRIS generated on the iPad, compare BCA's QRIS MPM API with Midtrans. Use the selected provider's documented authentication, reference and final status rules. An EDC-generated QR and an API-generated QR are different attempts. Never display both for one outstanding balance.
4. Until connected, keep any permitted standalone EDC payments clearly labeled **Manually checked**. Require a merchant-side approved result, matching amount, unused terminal transaction reference and independent review. Reconcile with the EDC batch at shift close. If the result is uncertain, look up the original transaction before collecting again.

## 2. Baseline before the payment changes

| Reviewed area | Current behavior | Change to plan |
|---|---|---|
| [Payment screen](../app/lib/features/sell/presentation/payment_screen.dart) and [method definitions](../supabase/migrations/20261105000500_customers_payments_promotions.sql) | Plain QRIS is manual and its default requires no reference. Card, transfer and wallet entries can use typed references. QRIS Dinamis uses the gateway. | Show one automatic QRIS option. Disable unconnected electronic tenders by default, including shortcuts, held bills and debt repayments. Enforce the same policy on the server. |
| [Gateway functions](../supabase/functions/_shared/handlers.ts) and [database checks](../supabase/migrations/20261108002200_audit_fixes.sql) | The webhook checks a signature and re-reads Midtrans. The database ties a paid charge to its ID, store, bill, method and amount. | Keep those checks. Separate signing and API secrets. Validate the complete QRIS result and lock the bill before charging. |
| [QR dialog](../app/lib/features/sell/presentation/qris_dialog.dart) and [gateway watcher](../app/lib/core/payments/payment_gateway.dart) | A retry can reuse the attempt while the dialog lives. The register watches the database and polls it every three seconds. The bill is held after confirmation, then the cashier must finish it. | Persist the attempt before showing the QR. Recheck Midtrans independently of incoming messages. Resume after restart and finish a fully verified sale automatically. |
| [Order service](../app/lib/core/pos/pos_services.dart) and [receipts](../app/lib/features/sell/presentation/receipt_screen.dart) | Local completion updates stock, customer effects and sync work together. The receipt screen starts automatic printing and drawer actions. | Preserve local transactions. Persist print and drawer work with the sale so reopening a screen cannot repeat either action. |
| [Refund reporting](../supabase/migrations/20261222002300_accept_offline_sales.sql) and [release notes](release/deploy.md) | Back office shows unmatched QRIS payments and money to return. A POS void or refund changes the records. A person still has to return digital funds separately. | Track each refund against its original payment through merchant confirmation. Show the outstanding amount and resolve it only with evidence. |

## 3. How a dynamic QRIS sale should work

Example bill **Rp 75.000**. A customer scans with their own banking or wallet app. The cashier watches CashierA. The following example uses the existing Midtrans adapter. A BCA adapter must apply BCA's own official response and status rules.

1. **Save and lock the bill.** Check the paired device, employee, store, shift, prices, approved discounts, vouchers, points and balance. Save the bill version and attempt ID locally before the request. The backend validates the priced order, reserves the requested balance and stores a recovery copy before requesting the QR. Reject conflicting edits and a second active charge for the same bill. Retry a lost response with the same attempt ID.
2. **Display the provider's QR.** Use the attempt ID as Midtrans's order ID and retain the separate CashierA bill ID. Bind the provider transaction ID when available. Show store, bill number, amount, expiry and “Waiting for payment”. Limit the QR to the active bill and remove it on completion or expiry. Confirm the expected merchant name with the customer.
3. **Confirm from the merchant side.** Midtrans sends an HTTPS notification to the backend. Authenticate it, durably queue verification and acknowledge promptly. If storage fails, return a retryable error. A worker calls [Get Status](https://docs.midtrans.com/reference/get-transaction-status) with server credentials. Realtime wakes the cashier app, which reads the saved result for its bill. A customer screenshot, SMS, sound, typed number or client-side success flag cannot change payment state.
4. **Apply the QRIS rule.** For this Midtrans integration require a successful status response, provider code `200`, `transaction_status = settlement`, `fraud_status = accept`, the expected merchant account, attempt ID, provider transaction, QRIS method, IDR currency and exact whole-rupiah amount. Bind a missing local transaction ID only through an authenticated provider lookup for this attempt. Conflicting or incomplete evidence goes to review. Keep card-specific rules out of this decision. See [Midtrans notification checks](https://docs.midtrans.com/reference/handle-notifications) and its [QRIS reference](https://docs.midtrans.com/reference/qris).
5. **Commit the sale once.** Record the verified payment even if later steps fail. For a split, show only the remaining balance. When the locked bill is fully covered and all required checks pass, finalize against the same bill version. Persist the order, payments, receipt number, stock, loyalty, voucher use, shift totals and pending sync or device jobs transactionally on each side. Use stable IDs to reconcile the server and terminal. A replay returns the original result. Never deduct stock twice.
6. **Tell the cashier when to release goods.** Show a persistent “Sale complete · Rp 75.000 · QRIS verified” with bill number and time only after the sale is saved. Offer receipt and new sale. If the printer is unavailable, keep the completed sale visible and offer PDF or print recovery. A provider-confirmed payment and the later bank payout have separate records.

### When something goes wrong

| Event | Cashier sees | Safe next step |
|---|---|---|
| Customer shows a successful payment but the store has no confirmation | **Checking payment · Hold goods** | Check the same payment or park the locked bill and serve the next customer. No override or second charge. |
| Network drops, lookup times out, or a known attempt cannot be found | **Payment status unknown · Do not collect again** | Resume the original attempt on reconnect, restart or manager takeover. A timer or one missing record cannot establish cancellation. |
| Cancel and payment arrive together | **Checking cancellation** | Query the provider. Apply a verified payment once. Only a confirmed unpaid outcome unlocks a new method for that balance. |
| Provider confirms failure, expiry or cancellation without payment | **Unpaid** | Retire the QR. Offer a new attempt for the outstanding amount. Continue checking for late exceptions. |
| Rp 50.000 QRIS accepted toward Rp 75.000 | **Rp 25.000 still due** | Preserve the first payment. Collect the remainder only. No paid receipt or goods yet. |
| Money received, app crashes or bill cannot finish | **Payment received · Recover sale** | Restore the saved bill and verified payment. Resume completion or open a manager case for a linked refund. Never request another payment. |
| Wrong amount, merchant, reference, bill version or unexpected extra payment | **Needs review** | Quarantine the payment with its reference. Never auto-apply it to a different bill of the same value. Protect any already completed sale. |
| Repeated or out-of-order notification | Existing result | Recheck current status, deduplicate and retain the event. No duplicate stock change, print, drawer action or sale. |
| Printer fails after sale | **Sale complete · Receipt unavailable** | Goods can be released. Offer a digital receipt and a controlled print retry. Never retry payment. |

### Recovery and safeguards

- Keep API credentials and the Midtrans **Signature Secret Key** separately in backend secrets. The [current Midtrans key guide](https://docs.midtrans.com/docs/access-keys) explains why their values can differ. [Current wiring](../supabase/functions/_shared/deno.ts) supplies one server key. Test distinct values, rotation and invalid notifications. Keep test and live data, keys, endpoints and builds separate. Block simulated success in every production build.
- Treat notifications as prompts for verification. Use an authenticated, rate-limited **Check status** action and a background worker for overdue attempts, including parked bills. Start fallback provider checks after roughly ten seconds without an update, back off and share one in-flight check per attempt. Keep database refreshes separate from provider calls. See [Midtrans POS guidance](https://docs.midtrans.com/docs/gopay-qris-pos-integration).
- Protect charge creation, status, cancellation, reassignment and refunds with store and device permissions. Allow explicit manager takeover with an audit trail. Record staff, approver, device, time, amount, reason, state changes and safe references. Restrict raw provider records and keep credentials out of logs, receipts and clients.
- Use database uniqueness and transactional locks for attempts, provider transactions, applied payments and sale completion. Check the server-side balance on every path, including sync and older app versions. Keep paid history and append verified refunds, reversals or disputes as separate events. See the [provider lifecycle](https://docs.midtrans.com/docs/transaction-status-cycle).

## 4. Other payment methods

| Method | Evidence required | Proposed policy |
|---|---|---|
| Cash | Cashier counts physical cash and confirms amount received | Allow offline on a paired terminal with an open shift. Show change and record cash movement. Reconcile against a physical count. |
| Wallet or mobile banking via dynamic QRIS | Same verified QRIS attempt | One QRIS button covers compatible apps. Keep issuer details for reconciliation. |
| Static QRIS, ordinary bank transfer or standalone wallet | Confirmed credit in the merchant's own account with a unique unused reference | Disabled by default. Prefer order-specific virtual accounts or a connected provider. If explicitly enabled, require independent manager review, label **Manually checked**, retain the evidence reference and reconcile. Same amount and time alone are insufficient. |
| Debit or credit card | Connected terminal or acquirer confirms an approved sale for the matching amount and transaction | Keep disabled until a tested integration or approved manual policy exists. Recover uncertain outcomes by transaction lookup. Keep card number, PIN and security code out of CashierA. See [PCI SSC guidance](https://www.pcisecuritystandards.org/faqs/1319/). |
| Kasbon | Identified customer, credit limit, staff permission and explicit credit approval | Create a receivable and show the balance due. Keep credit separate from money collected. Use the same payment checks for later repayments. |
| Split | Each payment has its own evidence and allocation | Reject electronic overpayment. Give change only on cash. Store collected parts durably. If cash is returned on an abandoned partial sale, record the return and reconcile it. |

**Offline policy.** New cash bills may continue offline. Never switch a locked, uncertain electronic bill to cash. Hide unconnected methods, preserve pending references across shift handover and show the unsynced count. Reconnect and replay safely. A manager can investigate an exception but cannot manufacture a gateway approval.

## 5. Receipts, drawer and counter equipment

**The receipt printer uses Ethernet.** The proposed layout is iPad over store Wi-Fi → router or switch → Ethernet receipt printer. Confirm the devices can reach each other on the local network. Reserve a stable printer address, check the printer model, ESC/POS support, paper width and configured TCP port. CashierA's [network setting](../app/lib/core/printing/printer_setting.dart) defaults to 9100. Verify that port on the printer before testing. Limit printer access to the trusted store network.

Use the [native iPad transport](../app/lib/core/printing/transport_io.dart) to test a receipt with the internet disconnected but the store network operating. Then unplug only the printer's Ethernet cable, verify that the sale stays complete and recover the receipt without recharging. The [browser preview](../app/lib/core/printing/transport_stub.dart) has no native thermal printer transport. The cash drawer and scanner models remain open.

| Device | Required behavior | Acceptance check |
|---|---|---|
| Receipt printer | Save a job with the completed bill. Track queued, sending, sent, confirmed where supported, failed and uncertain. A successful socket write alone only establishes dispatch. | Test 58/80 mm layouts as applicable, paper out, cover open, power loss, disconnect before and after sending, reconnect, app restart, long receipts and copies. |
| Cash drawer | Separate the drawer pulse from the print job. Only a recorded cash movement can trigger an automatic opening. Require permission, reason and audit for a no-sale opening. | Cash or cash split opens once. QRIS-only, failed payments, reprints, history and screen reloads never open it. Uncertain delivery requires an operator check before a separately authorized action. |
| Scanner | Accept barcode input only in the selling field. Ignore scanner input during payment and approval. | Test codes with leading zeros, unknown codes, fast scans, Enter, focus changes and reconnect. No scan can confirm a payment. |
| Optional kitchen printer and customer display | Route tickets by station and order revision. Keep preparation tickets, unpaid bills and paid receipts visibly distinct. Display only the current QR and clear it afterwards. | Simulate a failed station, duplicate ticket retry, cancelled bill and next customer. No previous QR or customer information remains. |

Serialize jobs per printer. Retry automatically only when dispatch definitely never started. For uncertain output, ask the cashier to check the paper, then issue a marked, audited copy with the same receipt number. Apply the same copy policy to thermal, system print and PDF. Prevent unauthorized changes to printer destinations. Use a trusted store network and test permission denial and recovery on the actual iPad. [Apple local network permissions](https://developer.apple.com/documentation/BundleResources/Information-Property-List/NSLocalNetworkUsageDescription) and [Epson status commands](https://download4.epson.biz/sec_pubs/pos/reference_en/escpos/dle_eot.html) are references for testing. Confirm the selected model's capabilities before promising feedback.

## 6. Returns and end-of-day control

- **Before settlement**, request cancellation and verify the result. **After settlement**, use an authorized return against the original payment. A bookkeeping void alone cannot return digital funds. [Midtrans cancellation](https://docs.midtrans.com/reference/cancel-transaction) and [refund eligibility](https://docs.midtrans.com/docs/how-can-i-refund-transaction) are separate.
- Track requested, approved, submitted, confirmed, failed and uncertain refunds by original charge and refund ID. Cap total returns per payment, including pending requests. Require a separate approver and reason. An uncertain response requires lookup before resubmission. Start with documented dashboard returns and independent verification, then automate supported methods. Record stock returns separately from money returned.
- At shift close compare physical cash against opening float plus net cash sales, repayments and other movements. Compare completed electronic sales with provider transactions, then compare gross receipts less refunds, fees and adjustments with bank deposits by payout batch. Track settlement delays separately. Do not count kasbon as cash.
- Give managers a persistent queue for paid bills without sales, incomplete splits, orphan or duplicate receipts of money, delayed sync, reversals, refunds due and payout differences. Show amount, age, owner, original references and next action. Keep unresolved items visible across days and require a handover acknowledgement. Paginate beyond the current 500-row QRIS report limit.

## 7. Build and test sequence

| Stage | Deliverable | Pass condition |
|---|---|---|
| 1. PC simulation | Reuse the web POS with controllable payment and device outcomes. Add a test store that persists across restarts. | Reproduce every row in the failure table. No false success, repeat collection, premature receipt or extra stock movement. |
| 2. Provider verification | Check BCA ECR and API eligibility. Exercise the existing Midtrans sandbox adapter and test the selected provider in its own test environment. | Verify the chosen route end to end, including signed messages, status lookup, crash recovery, access control, duplicate events, two terminals on one bill and cancellation races. |
| 3. Operations | Test cash, split tenders, manager approvals, refunds, shift close, offline resync and payout reports. | Match every payment to a sale or an owned exception. Verify one receipt number per sale. Reconcile a mixed test shift to the rupiah. |
| 4. Actual iPad and equipment | Test the Ethernet receipt printer, existing BCA EDC and any drawer or scanner on site. Use the [PC simulation and on-site checklist](phase-4-printer-and-drawer.md). | Pass the hardware cases above including sleep, network changes and power cycles. Record model, firmware, iPadOS version and observed result. |
| 5. Controlled pilot | One store and register, with merchant onboarding and explicit approval for live testing. | Verify authorized low-value transactions, returns and actual bank deposits. Check target cross-border apps where relevant. Expand only after unexplained differences are resolved. |

**Stop rule.** If a provider or device is unreliable, disable new attempts for that method or device. Keep existing status checks, refund tracking, audit history and recovery available. Continue independent cash sales when safe. Never reset an unresolved bill to start over.
