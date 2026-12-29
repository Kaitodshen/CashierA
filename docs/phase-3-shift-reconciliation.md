# Cash, split payments and shift reconciliation

The [practice register](http://127.0.0.1:5182/) runs on this PC. It uses the browser's test records and simulated bank, printer and drawer responses. Keep one register tab open. The store terminal and bank accounts are independent of these tests.

## Try a reconciliation

1. Open **Reconcile shift** on the blue bar. Choose the current shift or a previous one.
2. Compare the physical drawer with opening cash plus sales after change, cash repayments and cash in, less voids, refunds and cash out. A closed shift shows its saved count. An open shift accepts a practice count. A difference needs a note at shift close.
3. For each electronic payment type enter the actual fees and deposit for the same set of transactions. Enter zero for no fees. Leave missing figures blank. When the register shows a refund or void, enter how much the provider has already returned.
4. Check both the deposit difference and the amount still owed to customers. For example, Rp 7,000 received less a sample Rp 50 fee gives Rp 6,950 before returns. A deposit of Rp 6,950 matches even if a customer is still owed Rp 3,500. After the provider returns Rp 3,500 the expected deposit becomes Rp 3,450.

Comparison entries are temporary. They cannot close a shift, change the ledger, confirm a refund or move money. The comparison groups payment types by shift. If a settlement batch spans shifts, group the corresponding transactions first. Actual bank statement imports, batch matching, adjustments and settlement timing need provider data.

## Mixed shift tested locally

| Event | Drawer change | Electronic amount |
| --- | ---: | ---: |
| Opening cash | +100,000 | |
| Cash sale, 10,000 tendered less 3,000 change | +7,000 | |
| One split receipt | +7,000 | QRIS +7,000 |
| Card sale | 0 | Card +7,000 |
| One returned item with separate approval | 0 | QRIS −3,500 due |
| Cash removed for deposit | −4,000 | |
| Expected at close | 110,000 | 10,500 after returns, before fees |

The register test checks three different receipt numbers, one stock return, one approval and a one-rupiah difference. A separate test restores a held cash and QRIS bill after connection loss. After reopening, check that same attempt before taking another payment. A pending attempt or an approved but unfinished split blocks closing. Resolve the sale on the original register. Escalate unmatched provider payments to the shift manager with the payment reference and bill number.

## Returns

The person recording the refund needs another authorized employee to approve it. The register checks the PIN locally. The server checks permissions, distinct staff IDs, an open shift and remaining amounts by original payment type. The paired terminal remains trusted for the PIN check. Each return uses one original method. When a single item exceeds every remaining method balance, stop and escalate it. Splitting one refund across methods is unsupported.

Digital refund slips indicate pending provider action. Check the provider record before returning any funds or retrying an uncertain return. A recorded return is separate from proof that the provider sent money. For multiple QRIS charges on the same bill the report allocates refunds oldest payment first and breaks ties by charge ID. Check that allocation against the original charge before submitting a refund.

The service-only evidence function accepts a charge, unique provider refund reference and amount. It does not contact the provider. Only a trusted integration that has independently checked the original charge, merchant, final status, currency and amount should call it. Repeated identical evidence has no effect. There is no live evidence importer yet. Pending labels may remain after an external return. Never pay again on the strength of that label.

## Repeat the checks

From the repository root, run `node tools/db-test/run.mjs --gateway` for database permissions, offline replay and the simulated gateway lifecycle. From `app`, run `flutter test`. From `packages/cashiera_core`, run `dart test`. The [preview instructions](../tools/pos-preview/README.md) cover rebuilding the local register.
