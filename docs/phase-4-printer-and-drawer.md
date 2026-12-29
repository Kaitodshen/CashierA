# Ethernet printer and drawer checks

## What the PC can demonstrate

Open the [practice register](http://127.0.0.1:5182/) in one tab. The preview uses the real receipt encoder and local receipt records. It injects outcomes at the printer transport. Device responses and payments are simulated. No bank connection, store printer or real cash drawer is needed.

Choose an item, choose Cash, QRIS or BCA EDC and press **Pay**. Select an **Ethernet printer test** before finishing payment. For a split, enter less than the balance for the first payment. Use the outcomes below to check the behavior.

| Test | Expected result |
| --- | --- |
| Ready | Cash or a mixed cash sale requests the configured drawer once. A digital-only sale leaves it closed. The receipt travels separately. |
| Cable unplugged or printer powered off | Payment stays saved. Check the drawer if cash was involved. Select Ready and retry the receipt only. |
| Out of paper or cover open before sending | The simulator knows dispatch never started. After fixing the fault, the original can be sent. |
| Connection lost after sending | Check the paper. If it printed, choose **Found receipt**. Otherwise select Ready and request a marked copy. Neither action sends a drawer command. |
| Drawer response lost | Check the drawer in person. A receipt can still go out. Any separate opening requires an authorized PIN and a reason. |
| Restart | Refresh after an uncertain result. Resolve the existing receipt. After leaving checkout, open History and the original receipt to recover it. |

**Sent** means the transport accepted the data. The printer may still be waiting for paper. A real printer that cannot report its status may accept bytes with the cover open or the roll empty. Always inspect the output. When in doubt, keep the original sale and resolve its receipt. Never take payment again to recover a print.

## What changed on the register

- Local database version 6 creates one receipt record per completed sale in the same transaction as the order, stock changes and sync queue. Previous sales use their existing print marker. Each terminal has one writer for thermal jobs.
- The drawer has an independent record for the sale. Only a paid cash portion can request it automatically. A connection failure or interruption consumes that request. On restart a queued drawer request is skipped and an interrupted one needs inspection.
- Receipt history, thermal output, system print and shared PDFs use the same check for prior output. Copies keep the bill number, are visibly marked and create an audit event. An interrupted dispatch needs a paper or file check first. A cancelled system dialog does not count as output.
- Saving or removing destinations and testing unsaved addresses requires device-management permission or approval. Approval PINs use the on-screen keypad. Payment amount submission by Enter no longer starts a QR or records a payment.
- The browser's original virtual Ethernet printer includes a simulated drawer. Other configured destinations are left alone. The warning for a pending receipt remains available on the original bill.

## On-site checks still outstanding

Schedule these when the devices are available for testing, away from active checkout. Do not interrupt a live shift or send real payments for this checklist.

| Record before testing | Observed value |
| --- | --- |
| iPad model, iPadOS and app version | Pending |
| Printer make, model, firmware, port and roll width | Pending |
| Drawer model, connector and supported pulse | Pending |
| Scanner model, input mode and suffix | Pending |
| BCA EDC model and approved integration or test route | Pending |

1. Confirm the printer destination and paper width with the manager. Test local network permission denied and granted on the iPad. Check a short page, a long page, amounts, QR, cut and margins.
2. With a test network, check local printing without internet. Test sleep and wake, changing Wi-Fi, an unplugged cable, loss of printer power, paper out and cover open. Record whether each failure happened before dispatch or after the printer accepted data.
3. For each failure, reopen the original receipt after restarting the app. Compare order number, quantity, change, stock, copy marking and drawer movement. Record the actual paper and drawer results separately from the screen status.
4. Test one cash sale, one digital sale, one split and a separate approved drawer opening. Check a denied PIN and a cancelled approval. Repeat through receipt history and PDF sharing with a dedicated test destination.
5. Scan a code starting with zero, a missing code and two fast scans in the register. Repeat during payment, approval, focus changes and scanner reconnect. Check both its digits and its Enter suffix. A keyboard-style scanner may still type into an active field. Verify the register never charges, confirms or grants permission from a scan.
6. Use the bank's authorized test setup to check the EDC reference and final result. Keep any manual confirmation clearly separate from automatic verification. Record the original receipt and payment references for any discrepancy.

The PC tests use a temporary TCP listener on this machine and isolated SQLite databases. From `app`, run `flutter test --no-pub test/core/printing test/core/database/migration_test.dart test/features/shift/shift_flow_test.dart test/features/sell/qris_flow_test.dart test/features/sell/sell_flow_test.dart test/pos_preview_test.dart`. Passing the local tests does not establish equipment compatibility.
