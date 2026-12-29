import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/money_input.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/features/sell/presentation/cart_panel.dart';
import 'package:cashiera/features/sell/presentation/payment_screen.dart';
import 'package:cashiera/features/sell/presentation/qris_dialog.dart';
import 'package:cashiera/features/sell/presentation/receipt_screen.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'reconciliation.dart';
import 'register.dart';

const _navy = Color(0xff123759);
const _good = Color(0xff08664e);
const _hold = Color(0xff8a4900);
const _gap = SizedBox(height: 16);

class DemoFrame extends StatelessWidget {
  const new({
    required this.child,
    required this.onReset,
    required this.register,
    super.key,
  });
  final PracticeRegister register;
  final Widget child;
  final VoidCallback onReset;
  @override
  Widget build(BuildContext context) => Column(
    children: [
      Material(
        color: _navy,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              const Icon(Icons.science_outlined, color: Colors.white, size: 18),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Test register   /   Simulated payments and printer',
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => ReconciliationDialog(
                    unfinishedShift: register.current?.completed == false
                        ? register.current?.shift
                        : null,
                  ),
                ),
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                icon: const Icon(Icons.fact_check_outlined, size: 19),
                label: const Text('Reconcile shift'),
              ),
              TextButton(
                onPressed: onReset,
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                child: const Text('Reset demo'),
              ),
            ],
          ),
        ),
      ),
      Expanded(child: child),
    ],
  );
}

class PracticeCheckout extends ConsumerStatefulWidget {
  const new({
    required this.register,
    this.initialMethod,
    this.initialCash,
    super.key,
  });
  final PracticeRegister register;
  final String? initialMethod;
  final int? initialCash;

  @override
  ConsumerState<PracticeCheckout> createState() => _CheckoutState();
}

class _CheckoutState extends ConsumerState<PracticeCheckout> {
  final _amount = TextEditingController();
  PracticeRegister get register => widget.register;
  PracticeBill? get active => register.current;
  late String? _method = widget.initialMethod;
  late PrinterCondition _printer = active?.printer ?? PrinterCondition.ready;
  bool _busy = false;
  String? _error;
  bool _filled = false;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await task();
    } on Object catch (e) {
      _error = e.toString();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _leave() => _run(() async {
    final done = active?.completed ?? false;
    await register.leave();
    if (!mounted) return;
    if (done) ref.read(cartControllerProvider.notifier).clear();
    context.go(AppRoutes.sell);
  });

  Future<void> _print({bool checked = false}) async {
    final config = ref.read(posConfigProvider).requireValue!;
    await register.printReceipt(
      config,
      receiptLabels(context.l10n),
      staff: ref.read(saleContextProvider)!.staff,
      condition: _printer,
      checkedPaper: checked,
    );
  }

  Future<void> _finish() async {
    final ctx = ref.read(saleContextProvider)!;
    final bill = ref.read(currentBillProvider(discountLabels(context.l10n)))!;
    await register.finish(bill, ctx);
    if (mounted) await _print();
  }

  Future<void> _start(PaymentOption method) => _run(() async {
    final value = parseRupiah(_amount.text) ?? 0;
    if (!await ensureDiscountApproval(context, ref) || !mounted) return;
    final ctx = ref.read(saleContextProvider)!;
    final bill = ref.read(currentBillProvider(discountLabels(context.l10n)))!;
    await register.request(
      cart: ref.read(cartControllerProvider),
      bill: bill,
      ctx: ctx,
      method: method,
      amount: value,
      printer: _printer,
    );
    if (!mounted) return;
    ref.read(cartControllerProvider.notifier).saved(active!.cart);
    _amount.text = active!.balance.remaining.rupiah.toString();
    if (active!.balance.isComplete) await _finish();
  });

  Future<void> _respond(Outcome outcome, {bool interrupt = false}) =>
      _run(() async {
        final id = active!.pending!.id;
        await register.receive(outcome, id);
        if (!mounted) return;
        final balance = active!.balance;
        if (balance.isComplete && !interrupt) await _finish();
        if (active!.pending == null) {
          _amount.text = balance.remaining.rupiah.toString();
          _method = null;
        }
      });

  Widget _panel(List<Widget> content) => Container(
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(22),
      border: Border.all(color: const Color(0xffdbe3eb)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: content,
    ),
  );

  Widget _status(String title, String detail, {bool good = false}) => Container(
    decoration: BoxDecoration(
      color: good ? const Color(0xffe1f6ed) : const Color(0xfffff2da),
      borderRadius: BorderRadius.circular(14),
    ),
    padding: const EdgeInsets.all(16),
    child: Row(
      children: [
        Icon(
          good ? Icons.check_circle_outline : Icons.pause_circle_outline,
          color: good ? _good : _hold,
          size: 26,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: good ? _good : _hold,
                ),
              ),
              Text(detail, style: TextStyle(color: good ? _good : _hold)),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _action(
    String label,
    VoidCallback callback, {
    IconData icon = Icons.arrow_forward,
    bool primary = true,
  }) {
    final style = FilledButton.styleFrom(minimumSize: const Size(0, 50));
    return primary
        ? FilledButton.icon(
            onPressed: _busy ? null : callback,
            style: style,
            icon: Icon(icon),
            label: Text(label),
          )
        : OutlinedButton.icon(
            onPressed: _busy ? null : callback,
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 46)),
            icon: Icon(icon),
            label: Text(label),
          );
  }

  Widget _printerMenu() => DropdownButtonFormField<PrinterCondition>(
    key: ValueKey(_printer),
    initialValue: _printer,
    decoration: const InputDecoration(
      labelText: 'Ethernet printer test',
      prefixIcon: Icon(Icons.print_outlined),
    ),
    isExpanded: true,
    items: const [
      DropdownMenuItem(value: PrinterCondition.ready, child: Text('Ready')),
      DropdownMenuItem(
        value: PrinterCondition.noPaper,
        child: Text('Out of paper'),
      ),
      DropdownMenuItem(
        value: PrinterCondition.unplugged,
        child: Text('Cable unplugged'),
      ),
      DropdownMenuItem(
        value: PrinterCondition.uncertain,
        child: Text('Connection lost after sending'),
      ),
      DropdownMenuItem(
        value: PrinterCondition.coverOpen,
        child: Text('Cover open before sending'),
      ),
      DropdownMenuItem(
        value: PrinterCondition.powerOff,
        child: Text('Printer powered off'),
      ),
      DropdownMenuItem(
        value: PrinterCondition.drawerUnknown,
        child: Text('Drawer response lost'),
      ),
    ],
    onChanged: _busy ? null : (value) => setState(() => _printer = value!),
  );

  Widget _entry(List<PaymentOption> options, int due) {
    final selected =
        options.where((o) => o.id == _method).firstOrNull ?? options.first;
    final cash = selected.kind == TenderKind.cash;
    final value = parseRupiah(_amount.text) ?? 0;
    return _panel([
      Text('Payment method', style: Theme.of(context).textTheme.titleLarge),
      _gap,
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final option in options)
            ChoiceChip(
              showCheckmark: false,
              selected: option.id == selected.id,
              avatar: Icon(switch (option.kind) {
                TenderKind.cash => Icons.payments_outlined,
                TenderKind.qris => Icons.qr_code,
                _ => Icons.credit_card,
              }, size: 18),
              label: Text(option.name),
              onSelected: (_) => setState(() {
                _method = option.id;
                _amount.text = due.toString();
              }),
            ),
        ],
      ),
      _gap,
      TextField(
        controller: _amount,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(12),
        ],
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          prefixText: 'Rp ',
          labelText: cash ? 'Cash received' : 'Payment amount',
        ),
      ),
      const SizedBox(height: 10),
      if (cash)
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final amount in quickCashAmounts(due))
              ActionChip(
                label: Text(amount == due ? 'Exact' : Money(amount).format()),
                onPressed: () =>
                    setState(() => _amount.text = amount.toString()),
              ),
          ],
        ),
      if (value != due)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            value < due
                ? 'Remaining after payment · ${Money(due - value).format()}'
                : cash
                ? 'Change · ${Money(value - due).format()}'
                : 'Amount exceeds the balance',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
      const Divider(height: 38),
      _printerMenu(),
      _gap,
      _action(switch (selected.kind) {
        TenderKind.cash => 'Confirm cash',
        TenderKind.qris => 'Show test QRIS',
        _ => 'Send to test BCA EDC',
      }, () => _start(selected)),
    ]);
  }

  Widget _waiting(Tender payment) {
    final qr = payment.kind == TenderKind.qris;
    return _panel([
      Text(
        'Simulate a response',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 6),
      Text(
        qr
            ? 'QRIS provider · No real payment'
            : 'BCA EDC · Terminal disconnected from bank',
      ),
      _gap,
      _action(
        'Approve ${payment.amount.format()}',
        () => _respond(Outcome.approved),
        icon: Icons.verified_outlined,
      ),
      const SizedBox(height: 8),
      _action(
        'Decline',
        () => _respond(Outcome.declined),
        primary: false,
        icon: Icons.block,
      ),
      const SizedBox(height: 8),
      _action(
        'Confirm cancellation',
        () => _respond(Outcome.cancelled),
        primary: false,
        icon: Icons.close,
      ),
      const Divider(height: 32),
      Text('Test a problem', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 8),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final (label, event) in [
            ('Lost connection', Outcome.offline),
            ('Screenshot only', Outcome.screenshot),
            ('Wrong amount', Outcome.wrongAmount),
            ('Wrong bill', Outcome.wrongBill),
            ('Duplicate approval', Outcome.duplicate),
            if (qr) ('QR expired', Outcome.expired),
            ('Paid during cancel', Outcome.paidDuringCancel),
          ])
            ActionChip(label: Text(label), onPressed: () => _respond(event)),
          ActionChip(
            label: const Text('Interrupt after approval'),
            onPressed: () => _respond(Outcome.approved, interrupt: true),
          ),
        ],
      ),
    ]);
  }

  Widget _receiptActions(PracticeBill sale) {
    final sent = sale.printState == PrintState.sent;
    final uncertain = sale.printState == PrintState.unsure;
    return _panel([
      _status(
        'Sale complete',
        'Hand over goods · ${sale.total.format()}',
        good: true,
      ),
      _gap,
      if (sale.balance.changeTotal.rupiah > 0)
        Text(
          'Change ${sale.balance.changeTotal.format()}',
          style: Theme.of(context).textTheme.titleLarge,
        ),
      Text(
        switch (sale.drawerState) {
          'failed' || 'missed' =>
            'Drawer request failed. Check the drawer '
                'and ask for an approved opening if needed.',
          'uncertain' =>
            'Drawer response lost. Check the drawer. '
                'The register will not retry it.',
          'sent' => 'Cash drawer · 1 simulated request',
          _ => sale.drawer ? 'Drawer not configured' : 'Cash drawer · closed',
        },
        style: TextStyle(
          color:
              const {'failed', 'missed', 'uncertain'}.contains(sale.drawerState)
              ? _hold
              : _navy,
        ),
      ),
      const Divider(height: 32),
      if (sent)
        Text(
          sale.bytes == 0
              ? 'Receipt found · no second print'
              : 'Ethernet · ${sale.copies > 0 ? 'Copy' : 'Receipt'} sent · '
                    '${sale.bytes} bytes',
          style: const TextStyle(color: _good, fontWeight: FontWeight.w600),
        )
      else ...[
        _status(
          uncertain ? 'Check the paper' : 'Receipt pending',
          uncertain
              ? 'Output unknown. Only print a copy if needed.'
              : 'Select Ready after fixing the printer. Payment is saved.',
        ),
        _gap,
        if (uncertain) ...[
          _action(
            'Found receipt · Skip copy',
            () => _run(register.paperFound),
            icon: Icons.check_circle_outline,
            primary: false,
          ),
          _gap,
        ],
        _printerMenu(),
        _gap,
        _action(
          uncertain ? 'Checked paper · Print copy' : 'Retry receipt only',
          () => _run(() => _print(checked: uncertain)),
          icon: Icons.print_outlined,
          primary: false,
        ),
      ],
      _gap,
      _action('New sale', _leave, icon: Icons.add_shopping_cart),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final ctx = ref.watch(saleContextProvider);
    final bill = ref.watch(currentBillProvider(discountLabels(context.l10n)));
    final cart = ref.watch(cartControllerProvider);
    final trial = active;
    final done = trial?.completed ?? false;
    final pending = trial?.pending;
    final order = done
        ? ref.watch(orderProvider(trial!.cart.orderId)).value
        : null;
    final loading =
        ref.watch(allPromotionsProvider).isLoading ||
        ref.watch(cartVoucherProvider).isLoading ||
        ref.watch(openShiftProvider).isLoading;
    if (ctx == null || bill == null || loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (cart.isEmpty || ctx.shiftId == null) {
      return Scaffold(
        body: Center(
          child: _action(
            cart.isEmpty ? 'Return to register' : 'Open shift',
            () => context.go(cart.isEmpty ? AppRoutes.sell : AppRoutes.shift),
          ),
        ),
      );
    }
    final due = trial?.balance.remaining.rupiah ?? bill.grandTotal.rupiah;
    if (!_filled) {
      _amount.text = (trial == null ? widget.initialCash ?? due : due)
          .toString();
      _filled = true;
    }
    final recovery = !done && trial != null && trial.balance.isComplete;
    final text = Theme.of(context).textTheme;
    final summary = _panel([
      if (done && order != null)
        ReceiptView(receipt: ReceiptData.fromOrder(order, ctx.config))
      else ...[
        Text(
          pending != null ? 'Awaiting confirmation' : 'Amount due',
          style: text.titleMedium,
        ),
        Text(
          pending?.amount.format() ?? Money(due).format(),
          style: text.headlineLarge?.copyWith(
            fontWeight: FontWeight.w700,
            color: _navy,
          ),
        ),
        _gap,
        if (pending != null) ...[
          if (pending.kind == TenderKind.qris)
            Center(
              child: QrCodeView('CashierA DEMO ONLY ${pending.id}', size: 170),
            )
          else
            const Icon(Icons.point_of_sale_outlined, size: 82, color: _navy),
          Center(child: Text('Simulation only · ${pending.reference}')),
          _gap,
          _status(
            'Hold goods',
            'Keep this bill open. Do not collect another payment.',
          ),
        ] else if (recovery)
          _status(
            'Payment received · Hold goods',
            'Refresh to test recovery or finish saving this sale.',
          )
        else ...[
          for (final item in cart.lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text('${item.quantity.toPlain()} × ${item.displayName}'),
            ),
          if (trial != null && trial.payments.isNotEmpty)
            _status('Partial payment', 'Collect only the remaining balance.'),
        ],
      ],
      if (trial != null) ...[
        const Divider(height: 28),
        Text('Activity', style: text.titleMedium),
        for (final event in trial.events.reversed.take(6))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('•  $event'),
          ),
      ],
    ]);
    final actions = done
        ? _receiptActions(trial!)
        : pending != null
        ? _waiting(pending)
        : recovery
        ? _panel([
            _action('Recover sale · No new payment', () => _run(_finish)),
          ])
        : _entry(ctx.config.paymentOptions, due);
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1040),
              child: AbsorbPointer(
                absorbing: _busy,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 14,
                      runSpacing: 8,
                      children: [
                        if (trial == null || trial.canEdit)
                          OutlinedButton.icon(
                            onPressed: _leave,
                            icon: const Icon(Icons.arrow_back),
                            label: const Text('Register'),
                          ),
                        Text(
                          done ? 'Receipt' : 'Checkout',
                          style: text.headlineSmall,
                        ),
                        if (trial != null) Text(trial.cart.orderNumber!),
                      ],
                    ),
                    _gap,
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          _error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                    if (_busy) const LinearProgressIndicator(),
                    LayoutBuilder(
                      builder: (context, size) => size.maxWidth >= 760
                          ? Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(child: summary),
                                const SizedBox(width: 16),
                                Expanded(child: actions),
                              ],
                            )
                          : Column(children: [summary, _gap, actions]),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
