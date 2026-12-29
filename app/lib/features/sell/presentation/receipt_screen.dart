import 'dart:async';
import 'dart:math';

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/buttons.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/flow.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/core/printing/receipt_jobs.dart';
import 'package:cashiera/core/printing/receipt_printing.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/features/printing/print_actions.dart';
import 'package:cashiera/features/sell/presentation/refund_screen.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

ReceiptLabels receiptLabels(AppLocalizations l10n) => ReceiptLabels(
  cashier: l10n.receiptCashier,
  customer: l10n.receiptCustomer,
  subtotal: l10n.receiptSubtotal,
  service: l10n.receiptService,
  taxIncluded: l10n.receiptTaxIncluded,
  taxAdded: l10n.receiptTaxAdded,
  taxBase: l10n.receiptTaxBase,
  rounding: l10n.receiptRounding,
  total: l10n.receiptTotal,
  change: l10n.receiptChange,
  tendered: l10n.receiptTendered,
  kasbonDue: l10n.receiptKasbonDue,
  cancelled: l10n.receiptCancelled,
  held: l10n.receiptHeld,
  voided: l10n.receiptVoided,
  copy: l10n.receiptCopy,
  items: l10n.receiptItems,
  pointsEarned: l10n.receiptPointsEarned,
);

/// One terminal order, kept fresh while it is voided, printed or refunded.
final StreamProviderFamily<LocalOrderRow?, String> orderProvider =
    StreamProvider.autoDispose.family<LocalOrderRow?, String>(
      (ref, id) => ref.watch(orderServiceProvider).watchOne(id),
    );

final StreamProviderFamily<ReceiptJob?, String> receiptJobProvider =
    StreamProvider.autoDispose.family<ReceiptJob?, String>(
      (ref, id) => ref.watch(orderServiceProvider).receiptJobs.watch(id),
    );

/// Refunds of one order.
final StreamProviderFamily<List<RefundRow>, String> orderRefundsProvider =
    StreamProvider.autoDispose.family<List<RefundRow>, String>(
      (ref, id) => ref.watch(refundServiceProvider).watchForOrder(id),
    );

/// The receipt the way it prints, on a paper-coloured card.
class ReceiptView extends StatelessWidget {
  const new({required this.receipt, super.key});

  final ReceiptData receipt;

  @override
  Widget build(BuildContext context) {
    final l = receiptLabels(context.l10n);
    const ink = AppColors.text;
    const mono = TextStyle(
      fontFamily: AppFonts.mono,
      fontSize: 13,
      color: ink,
      height: 1.35,
    );
    final strong = mono.copyWith(fontWeight: FontWeight.w700);
    Widget row(String a, String b, {bool isStrong = false}) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: Text(a, style: isStrong ? strong : mono)),
        const SizedBox(width: AppSpacing.sm),
        Text(b, style: isStrong ? strong : mono),
      ],
    );
    const rule = Padding(
      padding: EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Divider(color: Color(0xFF9CA3AF), height: 1),
    );

    return Container(
      constraints: BoxConstraints(maxWidth: receipt.paperMm >= 80 ? 420 : 320),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFDF7),
        borderRadius: BorderRadius.circular(AppRadius.control),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, line) in receipt.headerLines.indexed)
            Text(
              line,
              textAlign: TextAlign.center,
              style: i == 0 ? strong : mono,
            ),
          if (receipt.status != 'completed')
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Text(
                receiptStatusLabel(receipt.status, l),
                key: const Key('receipt-status'),
                textAlign: TextAlign.center,
                style: strong.copyWith(color: AppColors.error),
              ),
            ),
          rule,
          row(receipt.orderNumber, receipt.dateText),
          row(l.cashier, receipt.cashierName),
          if (receipt.customerName != null)
            row(l.customer, receipt.customerName!),
          rule,
          for (final line in receipt.lines) ...[
            Text(line.name, style: mono),
            for (final d in line.details) Text('  $d', style: mono),
            row('  ${line.quantityText}', line.amount.format()),
            for (final (name, amount) in line.discounts)
              row('  $name', '-${amount.format()}'),
          ],
          rule,
          Text(l.items(receipt.itemCount), style: mono),
          for (final (label, value, strong: s) in receiptTotals(receipt, l))
            row(label, value, isStrong: s),
          if (receipt.pointsEarned > 0)
            Text(l.pointsEarned(receipt.pointsEarned), style: mono),
          if (receipt.kasbonDueDate != null)
            Text(l.kasbonDue(receipt.kasbonDueDate!), style: mono),
          rule,
          Text(receipt.footer, textAlign: TextAlign.center, style: mono),
        ],
      ),
    );
  }
}

class ReceiptScreen extends ConsumerStatefulWidget {
  const new({required this.orderId, this.justSold = false, super.key});

  final String orderId;

  /// Opened straight after payment: auto-print and open the drawer.
  final bool justSold;

  @override
  ConsumerState<ReceiptScreen> createState() => _ReceiptScreenState();
}

class _ReceiptScreenState extends ConsumerState<ReceiptScreen> {
  bool _busy = false;
  bool _afterSaleDone = false;

  @override
  void didUpdateWidget(ReceiptScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.orderId != widget.orderId) {
      _afterSaleDone = false;
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _print(LocalOrderRow order, {bool share = false}) => _run(
    () => printReceipt(
      context,
      ref,
      order,
      labels: receiptLabels(context.l10n),
      share: share,
    ),
  );

  Future<void> _void(LocalOrderRow order) async {
    if (_busy) return;
    final l10n = context.l10n;
    final ctx = ref.read(saleContextProvider);
    if (ctx == null) return;
    final reason = await showTextDialog(
      context,
      title: l10n.voidTitle(order.orderNumber),
      label: l10n.voidReason,
      minLength: 3,
      maxLength: 250,
      tooShort: l10n.reasonShort,
    );
    if (reason == null || !mounted) return;
    final printed =
        order.printedAt != null ||
        ref.read(receiptJobProvider(order.id)).value?.state == 'uncertain';
    StaffMember? approver;
    if (printed || !ctx.staff.can('pos.void')) {
      final perm = printed ? 'pos.void_after_print' : 'pos.void';
      final roster = ref.read(rosterProvider).value ?? const <StaffMember>[];
      final requireColleague =
          printed &&
          roster.any(
            (s) =>
                s.isActive &&
                s.employeeId != ctx.staff.employeeId &&
                s.can(perm),
          );
      approver = await showApprovalDialog(
        context,
        permission: perm,
        excludeEmployeeId: requireColleague ? ctx.staff.employeeId : null,
        reason: printed
            ? l10n.voidApprovalPrinted(order.orderNumber)
            : l10n.voidApproval(order.orderNumber),
      );
      if (approver == null || !mounted) return;
    }
    await _run(() async {
      try {
        final sync = ref.read(syncSchedulerProvider.notifier);
        await ref
            .read(orderServiceProvider)
            .voidOrder(
              order: order,
              ctx: ctx,
              reason: reason,
              approver: approver,
            );
        sync.syncNow().ignore();
        if (mounted) {
          AppToast.success(context, l10n.voidDone(order.orderNumber));
        }
        if (mounted && ReceiptPrinting.tookCash(order)) {
          await openDrawerIfAny(context, ref);
        }
      } on Exception catch (e) {
        if (mounted) AppToast.error(context, posErrorText(l10n, e));
      }
    });
  }

  void _afterSale(LocalOrderRow order) {
    if (!widget.justSold || _afterSaleDone || order.status != 'completed') {
      return;
    }
    _afterSaleDone = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        _run(
          () => printReceipt(
            context,
            ref,
            order,
            automatic: true,
            labels: receiptLabels(context.l10n),
          ),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final order = ref.watch(orderProvider(widget.orderId));
    final job = ref.watch(receiptJobProvider(widget.orderId)).value;
    final refunds =
        ref.watch(orderRefundsProvider(widget.orderId)).value ?? const [];
    final config = ref.watch(posConfigProvider).value;
    // Keeps the shift loaded for void and print.
    ref.watch(saleContextProvider);
    final time = DateFormat('dd/MM HH:mm');

    Widget page(List<Widget> children, {Widget? status}) => Scaffold(
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1200),
          child: ListView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            children: [
              FlowHeader(
                title: l10n.receiptTitle,
                onBack: () => context.go(AppRoutes.orders),
                backKey: const Key('receipt-back'),
                status: status,
              ),
              const SizedBox(height: AppSpacing.lg),
              ...children,
            ],
          ),
        ),
      ),
    );

    return switch (order) {
      AsyncData(value: final row?) when config != null => () {
        _afterSale(row);
        final receipt = ReceiptData.fromOrder(row, config);
        final completed = row.status == 'completed';
        final refunded = refunds.fold(0, (a, r) => a + r.amount);
        // Voids and refunds only change the books; QRIS money stays with the
        // gateway until someone sends it back.
        final paidQris = gatewayPaid(row);
        final refundedQris = refunds
            .where((r) => r.methodType == 'qris')
            .fold(0, (a, r) => a + r.amount);
        final returnNotice = switch (row.status) {
          _ when paidQris.rupiah == 0 => null,
          'voided' => l10n.returnQrisVoid(paidQris.format()),
          _ when refundedQris > 0 => l10n.returnQrisRefund(
            Money(min(refundedQris, paidQris.rupiah)).format(),
          ),
          _ => null,
        };

        final paper = GlassCard(
          level: GlassLevel.solid,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (completed &&
                  widget.justSold &&
                  receipt.changeTotal.rupiah > 0)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.lg),
                  child: Text(
                    l10n.payChange(receipt.changeTotal.format()),
                    key: const Key('receipt-change'),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      color: AppColors.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              if (returnNotice != null)
                Container(
                  key: const Key('receipt-return-qris'),
                  margin: const EdgeInsets.only(bottom: AppSpacing.lg),
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    color: AppColors.warningSoft,
                    borderRadius: BorderRadius.circular(AppRadius.control),
                  ),
                  child: Text(returnNotice),
                ),
              Center(child: ReceiptView(receipt: receipt)),
              if (row.status == 'voided' && row.voidedAt != null)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.md),
                  child: Text(
                    l10n.receiptVoidedLine(
                      time.format(config.localTime(row.voidedAt!)),
                      row.voidedByName ?? '',
                      row.voidReason ?? '',
                    ),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppColors.error),
                  ),
                ),
              if (refunds.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.md),
                for (final r in refunds)
                  ListTile(
                    key: Key('refund-${r.refundNumber}'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.undo),
                    title: Text(
                      l10n.receiptRefundLine(
                        r.refundNumber,
                        refundMethodLabel(l10n, r.methodType),
                      ),
                    ),
                    subtitle: Text(
                      '${time.format(config.localTime(r.refundedAt))}'
                      ' · ${r.reason}',
                    ),
                    trailing: Text('-${Money(r.amount).format()}'),
                  ),
                if (refunds.length > 1)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.refundTotal),
                    trailing: Text('-${Money(refunded).format()}'),
                  ),
              ],
            ],
          ),
        );

        final warning = switch (job?.state) {
          'uncertain' => l10n.printCheckPaper,
          'failed' || 'queued' => l10n.printPending,
          _ => null,
        };
        final actions = GlassCard(
          level: GlassLevel.solid,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (completed && warning != null && !_busy)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    warning,
                    key: const Key('printer-warning'),
                    style: const TextStyle(color: AppColors.warning),
                  ),
                ),
              if (completed &&
                  const {'uncertain', 'missed', 'failed'}.contains(job?.drawer))
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    l10n.drawerCheck,
                    style: const TextStyle(color: AppColors.warning),
                  ),
                ),
              if (completed && job?.state == 'uncertain' && !_busy)
                TextButton.icon(
                  key: const Key('receipt-found'),
                  icon: const Icon(Icons.check_circle_outline),
                  label: Text(l10n.receiptFound),
                  onPressed: () => _run(() async {
                    final sync = ref.read(syncSchedulerProvider.notifier);
                    try {
                      await ref
                          .read(orderServiceProvider)
                          .confirmReceiptFound(row.id);
                      sync.syncNow().ignore();
                    } on Exception catch (e) {
                      if (context.mounted) {
                        AppToast.error(context, posErrorText(l10n, e));
                      }
                    }
                  }),
                ),
              PrimaryButton(
                key: const Key('receipt-new-sale'),
                expand: true,
                onPressed: () => context.go(AppRoutes.sell),
                icon: Icons.add_shopping_cart,
                label: l10n.receiptNewSale,
              ),
              const SizedBox(height: AppSpacing.md),
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                children: [
                  SecondaryButton(
                    key: const Key('receipt-print'),
                    onPressed: _busy || !completed ? null : () => _print(row),
                    icon: Icons.print_outlined,
                    label: row.printedAt == null && job?.state != 'uncertain'
                        ? l10n.receiptPrint
                        : l10n.receiptReprint,
                  ),
                  SecondaryButton(
                    key: const Key('receipt-share'),
                    onPressed: _busy ? null : () => _print(row, share: true),
                    icon: Icons.share_outlined,
                    label: l10n.receiptShare,
                  ),
                  if (completed)
                    SecondaryButton(
                      key: const Key('receipt-refund'),
                      onPressed: _busy
                          ? null
                          : () => context.go(AppRoutes.refund(row.id)),
                      icon: Icons.undo,
                      label: l10n.receiptRefund,
                    ),
                  if (completed && refunds.isEmpty)
                    SecondaryButton(
                      key: const Key('receipt-void'),
                      onPressed: _busy ? null : () => _void(row),
                      icon: Icons.block,
                      label: l10n.receiptVoid,
                    ),
                ],
              ),
            ],
          ),
        );

        final status = switch (row.status) {
          'completed' => StatusChip(
            label: l10n.ordersStatusPaid,
            tone: StatusTone.success,
          ),
          'voided' => StatusChip(
            label: l10n.receiptVoid,
            tone: StatusTone.error,
          ),
          'cancelled' => StatusChip(
            label: l10n.ordersStatusCancelled,
            tone: StatusTone.error,
          ),
          _ => StatusChip(
            label: l10n.ordersStatusHeld,
            tone: StatusTone.warning,
          ),
        };

        return page([
          LayoutBuilder(
            builder: (context, c) => c.maxWidth >= 900
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: paper),
                      const SizedBox(width: AppSpacing.lg),
                      SizedBox(width: 360, child: actions),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      paper,
                      const SizedBox(height: AppSpacing.md),
                      actions,
                    ],
                  ),
          ),
        ], status: status);
      }(),
      AsyncData() => page([
        GlassCard(child: Center(child: Text(l10n.receiptMissing))),
      ]),
      AsyncError(:final error) => page([
        GlassCard(child: Center(child: Text(l10n.commonError('$error')))),
      ]),
      _ => page([const Center(child: CircularProgressIndicator())]),
    };
  }
}
