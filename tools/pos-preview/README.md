# CashierA practice register

Run the simulator on this PC with the regular Flutter SDK, Node and the dependencies from `app` and `tools/db-test`. The preview entry point is separate from `lib/main.dart`. Never publish the practice build or use its fixtures with a live account.

From the repository root in PowerShell, run the following commands.

```powershell
Push-Location app
try {
  flutter pub get
  if ($LASTEXITCODE) { throw 'Flutter dependencies unavailable' }
  $webOut = [System.IO.Path]::GetFullPath((Join-Path (Get-Location) '../build/pos-lab/web'))
  flutter build web "--output=$webOut" --target=tool/pos_preview/main.dart --release --no-pub --no-wasm-dry-run --no-web-resources-cdn -O1
  if ($LASTEXITCODE) { throw 'Flutter build failed' }
} finally {
  Pop-Location
}
npm ci --prefix tools/db-test
if ($LASTEXITCODE) { throw 'Local fixture dependencies unavailable' }
node tools/pos-preview/fixtures.mjs
if ($LASTEXITCODE) { throw 'Fixture generation failed' }
node tools/pos-preview/serve.mjs
```

Open [the practice register](http://127.0.0.1:5182/) in a single tab. The server listens on loopback. The fixture generator runs the repository migrations and demo seed in memory, uses the pinned Drift package's SQLite WASM asset and adds a single-tab guard to the generated test page. No backend keys are needed.

1. Select a product and choose Cash, QRIS or BCA EDC. Press Pay.
2. Choose the simulated Ethernet printer condition and amount. A smaller amount starts a split payment.
3. For QRIS or EDC, start the attempt and choose a simulated provider outcome. A screenshot or a mismatch leaves the same attempt open. A confirmed decline or cancellation lets you switch methods.
4. Try **Interrupt after approval**, refresh, and choose **Recover sale**. A paid sale should produce one receipt and one stock deduction. This preview holds one checkout at a time.
5. For a printer failure, select **Ready** and retry the receipt. For uncertain dispatch, check the paper first and choose **Found receipt** or request a marked copy. Try a power failure, open cover or lost drawer response with the [hardware checklist](../../docs/phase-4-printer-and-drawer.md).
6. Select **Reconcile shift**. Enter the drawer count and sample bank figures. Leave missing figures blank. [Check the worked example](../../docs/phase-3-shift-reconciliation.md) for a split receipt, provider refund and cash withdrawal. Closing this dialog discards the comparison entries.

The QR holds a test string. Bank responses, Ethernet output and drawer activity are simulated. CashierA uses the normal local order, stock and receipt code. Test records stay in this browser's IndexedDB. The offline sync count is expected. **Reset demo** clears only this practice database after confirmation. Do not enter customer data.

Run the focused tests from `app` with `flutter test --no-pub test/pos_preview_test.dart`.
