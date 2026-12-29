import 'dart:convert';
import 'dart:math' show max;

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/buttons.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/empty_state.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/inputs.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/features/printing/print_actions.dart';
import 'package:cashiera/features/sell/presentation/receipt_screen.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

/// Today's bills on this terminal and the held ones.
class OrdersScreen extends ConsumerStatefulWidget {
  const new({this.held = false, super.key});

  /// The held orders instead of today's transactions.
  final bool held;

  @override
  ConsumerState<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends ConsumerState<OrdersScreen> {
  bool _busy = false;
  String _search = '';
  String? _method;
  String? _selectedId;

  Future<void> _resume(LocalOrderRow order) async {
    final l10n = context.l10n;
    final current = ref.read(cartControllerProvider);
    if (current.orderId != order.id && current.gatewayTenders.isNotEmpty) {
      AppToast.error(context, l10n.sellClearPaidQris);
      return;
    }
    if (!current.isEmpty && current.orderId != order.id) {
      final replace = await showDialog<bool>(
        context: context,
        builder: (context) => GlassDialog(
          title: Text(l10n.ordersResumeTitle),
          content: SingleChildScrollView(child: Text(l10n.ordersResumeReplace)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.commonCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.commonContinue),
            ),
          ],
        ),
      );
      if (!(replace ?? false) || !mounted) return;
      final latest = ref.read(cartControllerProvider);
      if (latest.orderId != order.id && latest.gatewayTenders.isNotEmpty) {
        AppToast.error(context, l10n.sellClearPaidQris);
        return;
      }
    }
    ref.read(cartControllerProvider.notifier).resume(order);
    if (mounted) {
      context.go(pendingQrisId(order) == null ? AppRoutes.sell : AppRoutes.pay);
    }
  }

  Future<void> _cancel(LocalOrderRow order) async {
    if (_busy) return;
    final l10n = context.l10n;
    final ctx = ref.read(saleContextProvider);
    if (ctx == null) return;
    final cart = ref.read(cartControllerProvider);
    if (cart.orderId == order.id && cart.gatewayTenders.isNotEmpty) {
      AppToast.error(context, l10n.sellClearPaidQris);
      return;
    }
    setState(() => _busy = true);
    try {
      final reason = await showTextDialog(
        context,
        title: l10n.ordersCancelTitle(order.orderNumber),
        label: l10n.ordersCancelReason,
        minLength: 3,
        maxLength: 250,
        tooShort: l10n.ordersCancelReasonShort,
      );
      if (reason == null || !mounted) return;
      final needsPrinted =
          order.printedAt != null && !ctx.staff.can('pos.void_after_print');
      final needsVoid = !ctx.staff.can('pos.void');
      String? approvedBy;
      if (needsVoid || needsPrinted) {
        final approver = await showApprovalDialog(
          context,
          permission: needsPrinted ? 'pos.void_after_print' : 'pos.void',
          extraPermissions: needsPrinted && needsVoid
              ? const {'pos.void'}
              : const {},
          reason: l10n.approvalCancelReason(order.orderNumber),
        );
        if (approver == null || !mounted) return;
        approvedBy = approver.employeeId;
      }
      final sync = ref.read(syncSchedulerProvider.notifier);
      final cartController = ref.read(cartControllerProvider.notifier);
      await ref
          .read(orderServiceProvider)
          .cancelHeld(
            order: order,
            ctx: ctx,
            reason: reason,
            approvedBy: approvedBy,
          );
      sync.syncNow().ignore();
      if (mounted && ref.read(cartControllerProvider).orderId == order.id) {
        cartController.clear();
      }
      if (mounted) {
        AppToast.success(context, l10n.ordersCancelled(order.orderNumber));
      }
    } on PosPermissionException catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } on PosStateException catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final today = ref.watch(todaysOrdersProvider).value ?? const [];
    final held = ref.watch(heldOrdersProvider).value ?? const [];
    final config = ref.watch(posConfigProvider).value;
    final time = DateFormat.Hm();
    final text = Theme.of(context).textTheme;
    final muted = text.bodyMedium?.copyWith(color: AppColors.textMuted);

    String when(LocalOrderRow o) =>
        time.format(config?.localTime(o.updatedAt) ?? o.updatedAt.toLocal());
    String who(LocalOrderRow o) => o.customerName ?? l10n.cartWalkIn;
    bool found(LocalOrderRow o) => '${o.orderNumber} ${who(o)}'
        .toLowerCase()
        .contains(_search.trim().toLowerCase());
    List<String> methods(LocalOrderRow o) => config == null
        ? const []
        : [for (final p in ReceiptData.fromOrder(o, config).payments) p.name];

    StatusChip? statusChip(LocalOrderRow o) => switch (o.status) {
      'held' when pendingQrisId(o) != null => StatusChip(
        label: l10n.qrisCheckStatus,
        tone: StatusTone.warning,
      ),
      'held' when hasGatewayPayment(o) => StatusChip(
        label: l10n.ordersStatusHeldPaid,
        tone: StatusTone.success,
      ),
      'held' => StatusChip(
        label: l10n.ordersStatusHeld,
        tone: StatusTone.warning,
      ),
      'cancelled' => StatusChip(
        label: l10n.ordersStatusCancelled,
        tone: StatusTone.error,
      ),
      'voided' => StatusChip(label: l10n.receiptVoid, tone: StatusTone.error),
      _ => null,
    };

    final search = TextField(
      key: const Key('orders-search'),
      onChanged: (v) => setState(() => _search = v),
      decoration: InputDecoration(
        isDense: true,
        prefixIcon: const Icon(Icons.search, size: 18),
        hintText: l10n.historySearch,
        border: _pill(AppColors.hairline),
        enabledBorder: _pill(AppColors.hairline),
        focusedBorder: _pill(AppColors.primary),
      ),
    );

    // ---- held orders
    Widget heldCard(LocalOrderRow o) {
      final cart = Cart.fromJson(
        (jsonDecode(o.cartJson) as Map).cast<String, dynamic>(),
      );
      return GlassCard(
        key: Key('order-${o.orderNumber}'),
        padding: const EdgeInsets.all(AppSpacing.md),
        onTap: () => _resume(o),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        o.orderNumber,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.headlineSmall,
                      ),
                      Text('${who(o)} · ${when(o)}', style: muted),
                    ],
                  ),
                ),
                StatusChip(
                  label: l10n.receiptItems(o.itemCount),
                  tone: StatusTone.primary,
                ),
              ],
            ),
            if (hasGatewayPayment(o) || pendingQrisId(o) != null)
              Align(alignment: Alignment.centerLeft, child: statusChip(o)),
            const SizedBox(height: AppSpacing.sm),
            Container(
              padding: const EdgeInsets.all(AppSpacing.sm),
              decoration: BoxDecoration(
                color: AppColors.panel,
                borderRadius: BorderRadius.circular(AppRadius.control),
              ),
              child: Column(
                children: [
                  for (final l in cart.lines.take(4))
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            l.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Text(
                          '${l.quantity.toPlain()}x',
                          style: AppTypography.monoSmall,
                        ),
                      ],
                    ),
                  if (cart.lines.length > 4)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text('+${cart.lines.length - 4}', style: muted),
                    ),
                ],
              ),
            ),
            const Divider(height: AppSpacing.xl),
            Row(
              children: [
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: MoneyText(
                      Money(o.grandTotal),
                      style: text.headlineLarge?.copyWith(
                        color: AppColors.primary,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  key: Key('order-cancel-${o.orderNumber}'),
                  tooltip: l10n.ordersCancel,
                  onPressed: _busy || pendingQrisId(o) != null
                      ? null
                      : () => _cancel(o),
                  icon: const Icon(Icons.delete_outline),
                ),
                FilledButton.icon(
                  onPressed: () => _resume(o),
                  icon: const Icon(Icons.play_arrow, size: 18),
                  label: Text(l10n.heldResume),
                ),
              ],
            ),
          ],
        ),
      );
    }

    Widget heldView(double width) {
      final list = held.where(found).toList();
      if (list.isEmpty) {
        return GlassCard(
          child: EmptyState(
            icon: Icons.pause_circle_outline,
            message: l10n.ordersNoHeld,
          ),
        );
      }
      final columns = max(1, width ~/ 340);
      const gap = AppSpacing.lg;
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: [
          for (final o in list)
            SizedBox(
              width: (width - gap * (columns - 1)) / columns,
              child: heldCard(o),
            ),
        ],
      );
    }

    // ---- today's transactions
    final completed = today.where((o) => o.status == 'completed').toList();
    final total = completed.fold(0, (a, o) => a + o.grandTotal);
    final average = completed.isEmpty ? 0 : total ~/ completed.length;

    Widget historyView(double width) {
      final split = width >= 900;
      final byOrder = {for (final o in today) o.id: methods(o)};
      final offered = {for (final m in byOrder.values) ...m}.toList();
      final list = [
        for (final o in today)
          if (found(o) && (_method == null || byOrder[o.id]!.contains(_method)))
            o,
      ];
      final selected =
          list.where((o) => o.id == _selectedId).firstOrNull ??
          list.firstOrNull;

      Widget row(LocalOrderRow o) {
        final off = o.status == 'voided' || o.status == 'cancelled';
        final active = split && o.id == selected?.id;
        return Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          child: Material(
            key: Key('order-${o.orderNumber}'),
            color: active
                ? Color.alphaBlend(
                    AppColors.primarySoft.withValues(alpha: 0.4),
                    AppColors.white,
                  )
                : AppColors.white,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.card),
              side: BorderSide(
                color: active ? AppColors.primary : AppColors.hairline,
              ),
            ),
            child: InkWell(
              onTap: () {
                if (o.status == 'held') {
                  _resume(o).ignore();
                } else if (split) {
                  setState(() => _selectedId = o.id);
                } else {
                  context.go(AppRoutes.receipt(o.id));
                }
              },
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: AppSpacing.sm,
                            runSpacing: AppSpacing.xs,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                o.orderNumber,
                                style: text.titleMedium?.copyWith(
                                  fontFamily: AppFonts.headline,
                                ),
                              ),
                              for (final m in byOrder[o.id]!)
                                StatusChip(label: m, tone: StatusTone.primary),
                              ?statusChip(o),
                            ],
                          ),
                          Text(
                            '${who(o)} · ${when(o)} · '
                            '${l10n.receiptItems(o.itemCount)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: muted,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    MoneyText(
                      Money(o.grandTotal),
                      style: text.headlineSmall?.copyWith(
                        color: off ? AppColors.textMuted : AppColors.primary,
                        decoration: off ? TextDecoration.lineThrough : null,
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right,
                      size: 18,
                      color: AppColors.textMuted,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      }

      final methodTabs = ChipTabs<String?>(
        items: [(null, l10n.catalogAll), for (final m in offered) (m, m)],
        selected: _method,
        onSelected: (m) => setState(() => _method = m),
      );
      final main = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: KpiCard(
                  label: l10n.overviewTransactions,
                  value: '${completed.length}',
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: KpiCard(
                  label: l10n.historyTotal,
                  value: Money(total).format(),
                  valueKey: const Key('orders-total'),
                  color: AppColors.primary,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: KpiCard(
                  label: l10n.historyAverage,
                  value: Money(average).format(),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          if (width >= 640)
            Row(
              children: [
                Expanded(child: methodTabs),
                const SizedBox(width: AppSpacing.md),
                SizedBox(width: 240, child: search),
              ],
            )
          else ...[
            search,
            const SizedBox(height: AppSpacing.sm),
            methodTabs,
          ],
          const SizedBox(height: AppSpacing.md),
          if (list.isEmpty)
            GlassCard(
              child: EmptyState(
                icon: Icons.receipt_long_outlined,
                message: l10n.ordersNone,
              ),
            )
          else
            for (final o in list) row(o),
        ],
      );
      if (!split) return main;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: 7, child: main),
          const SizedBox(width: AppSpacing.lg),
          Expanded(
            flex: 5,
            child: selected == null || config == null
                ? GlassCard(
                    child: EmptyState(
                      icon: Icons.receipt_long_outlined,
                      message: l10n.historyPick,
                    ),
                  )
                : _TransactionCard(
                    order: selected,
                    receipt: ReceiptData.fromOrder(selected, config),
                    status: statusChip(selected),
                  ),
          ),
        ],
      );
    }

    return Scaffold(
      body: LayoutBuilder(
        builder: (context, c) => ListView(
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            PageHeader(
              title: widget.held ? l10n.navHeld : l10n.navHistory,
              subtitle: widget.held ? l10n.heldSubtitle : l10n.historySubtitle,
              actions: [
                PrimaryButton(
                  key: const Key('orders-back'),
                  icon: Icons.arrow_back,
                  label: l10n.backToRegister,
                  onPressed: () => context.go(AppRoutes.sell),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            // The rail has both; phones switch here.
            if (!context.isWide) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: SegmentedTabs<bool>(
                  items: [
                    (false, l10n.ordersToday),
                    (true, l10n.ordersHeld(held.length)),
                  ],
                  selected: widget.held,
                  onSelected: (h) =>
                      context.go(h ? AppRoutes.ordersHeld : AppRoutes.orders),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            if (widget.held) ...[
              GlassCard(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.sm,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: max(240, c.maxWidth - 420),
                      ),
                      child: search,
                    ),
                    // The switch above has the count on phones.
                    if (context.isWide)
                      StatusChip(label: l10n.ordersHeld(held.length)),
                    StatusChip(
                      label: Money(held.fold(0, (a, o) => a + o.grandTotal))
                          .format(),
                      tone: StatusTone.primary,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              heldView(c.maxWidth - 2 * AppSpacing.lg),
            ] else
              historyView(c.maxWidth - 2 * AppSpacing.lg),
          ],
        ),
      ),
    );
  }
}

OutlineInputBorder _pill(Color color) => OutlineInputBorder(
  borderRadius: BorderRadius.circular(AppRadius.pill),
  borderSide: BorderSide(color: color),
);

/// The transaction picked in the list: times, payment, totals and reprint.
class _TransactionCard extends ConsumerWidget {
  const new({required this.order, required this.receipt, required this.status});

  final LocalOrderRow order;
  final ReceiptData receipt;

  /// Null for a completed sale.
  final StatusChip? status;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final text = Theme.of(context).textTheme;
    final muted = text.bodyMedium?.copyWith(color: AppColors.textMuted);
    final labels = receiptLabels(l10n);
    final off = order.status == 'voided' || order.status == 'cancelled';
    final job = ref.watch(receiptJobProvider(order.id)).value;
    Widget row(String label, String value, {bool strong = false}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: Text(label, style: strong ? null : muted)),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: AppTypography.mono,
            ),
          ),
        ],
      ),
    );
    return GlassCard(
      key: const Key('orders-detail'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(order.orderNumber, style: text.headlineSmall),
              ),
              status ??
                  StatusChip(
                    label: l10n.ordersStatusPaid,
                    tone: StatusTone.primary,
                  ),
            ],
          ),
          const Divider(height: AppSpacing.xl),
          Container(
            padding: const EdgeInsets.all(AppSpacing.md),
            decoration: BoxDecoration(
              color: AppColors.panel,
              borderRadius: BorderRadius.circular(AppRadius.control),
            ),
            child: Column(
              children: [
                row(l10n.ordersColTime, receipt.dateText),
                row(labels.cashier, receipt.cashierName),
                row(labels.customer, receipt.customerName ?? l10n.cartWalkIn),
                row(
                  l10n.historyPayment,
                  receipt.payments.map((p) => p.name).join(', '),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          for (final l in receipt.lines)
            row('${l.name}\n${l.quantityText}', l.amount.format()),
          const Divider(),
          for (final (label, value, :strong) in receiptTotals(receipt, labels))
            if (label != labels.total) row(label, value, strong: strong),
          Row(
            children: [
              Expanded(child: Text(labels.total, style: text.titleLarge)),
              MoneyText(
                receipt.grandTotal,
                style: text.displayMedium?.copyWith(
                  color: off ? AppColors.textMuted : AppColors.primary,
                  decoration: off ? TextDecoration.lineThrough : null,
                ),
              ),
            ],
          ),
          if (!off && job?.state == 'uncertain')
            Text(
              l10n.printCheckPaper,
              style: const TextStyle(color: AppColors.warning),
            )
          else if (!off && const {'queued', 'failed'}.contains(job?.state))
            Text(
              l10n.printPending,
              style: const TextStyle(color: AppColors.warning),
            ),
          const SizedBox(height: AppSpacing.lg),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              PrimaryButton(
                key: const Key('orders-reprint'),
                icon: Icons.print_outlined,
                label: order.printedAt == null && job?.state != 'uncertain'
                    ? l10n.receiptPrint
                    : l10n.receiptReprint,
                onPressed: job?.state == 'sending'
                    ? null
                    : () => printReceipt(
                        context,
                        ref,
                        order,
                        labels: labels,
                      ).ignore(),
              ),
              SecondaryButton(
                key: const Key('orders-open-receipt'),
                icon: Icons.receipt_long_outlined,
                label: l10n.historyDetail,
                onPressed: () => context.go(AppRoutes.receipt(order.id)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
