import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/buttons.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/money_input.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/customers/presentation/customer_providers.dart';
import 'package:cashiera/features/customers/presentation/points_dialog.dart';
import 'package:cashiera/features/fnb/kitchen_send.dart';
import 'package:cashiera/features/printing/print_actions.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// Text for a voucher that cannot be used.
String voucherProblemText(AppLocalizations l10n, VoucherProblem p) =>
    switch (p) {
      VoucherProblem.inactive => l10n.voucherInactive,
      VoucherProblem.notStarted => l10n.voucherNotStarted,
      VoucherProblem.expired => l10n.voucherExpired,
      VoucherProblem.usedUp => l10n.voucherUsedUp,
      VoucherProblem.belowMinimum => l10n.voucherBelowMinimum,
    };

/// Asks for approval when the manual discounts are above the store limit.
/// Someone who may approve approves themselves. Returns false when no
/// approval was given.
Future<bool> ensureDiscountApproval(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  final ctx = ref.read(saleContextProvider);
  final bill = ref.read(currentBillProvider(discountLabels(l10n)));
  final cart = ref.read(cartControllerProvider);
  if (ctx == null || bill == null) return false;
  if (!bill.needsApproval(ctx.config.discountApprovalBps) ||
      cart.approvedBy != null) {
    return true;
  }
  final controller = ref.read(cartControllerProvider.notifier);
  if (ctx.staff.can('pos.discount_override')) {
    controller.setApprover(ctx.staff.employeeId);
    return true;
  }
  final approver = await showApprovalDialog(
    context,
    permission: 'pos.discount_override',
    reason: l10n.approvalDiscountReason(
      (bill.maxManualBps / 100).toStringAsFixed(
        bill.maxManualBps % 100 == 0 ? 0 : 1,
      ),
      (ctx.config.discountApprovalBps / 100).toStringAsFixed(0),
    ),
  );
  if (approver == null) return false;
  controller.setApprover(approver.employeeId);
  return true;
}

class CartPanel extends ConsumerStatefulWidget {
  const new({this.inSheet = false, super.key});

  /// Shown in the phone layout's bottom sheet (closed before paying).
  final bool inSheet;

  @override
  ConsumerState<CartPanel> createState() => _CartPanelState();
}

class _CartPanelState extends ConsumerState<CartPanel> {
  bool _busy = false;
  bool _noteOpen = false;

  Future<void> _lineMenu(CartLine line) async {
    final l10n = context.l10n;
    final controller = ref.read(cartControllerProvider.notifier);
    final staff = ref.read(sessionControllerProvider).value?.staff;
    final action = await showGlassSheet<String>(
      context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                line.displayName,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(line.sku),
            ),
            ListTile(
              leading: const Icon(Icons.numbers),
              title: Text(l10n.sellChangeQuantity),
              onTap: () => Navigator.pop(context, 'qty'),
            ),
            if (staff?.can('pos.discount') ?? false)
              ListTile(
                key: const Key('line-discount'),
                leading: const Icon(Icons.percent),
                title: Text(l10n.sellLineDiscount),
                onTap: () => Navigator.pop(context, 'discount'),
              ),
            ListTile(
              leading: const Icon(Icons.sticky_note_2_outlined),
              title: Text(l10n.sellNote),
              onTap: () => Navigator.pop(context, 'note'),
            ),
            ListTile(
              key: const Key('line-remove'),
              leading: const Icon(Icons.delete_outline, color: AppColors.error),
              title: Text(l10n.sellRemove),
              onTap: () => Navigator.pop(context, 'remove'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'qty':
        final qty = await showQuantityDialog(
          context,
          itemName: line.displayName,
          unitCode: line.unitCode,
          allowDecimal: line.allowDecimal,
          current: line.quantity,
        );
        if (qty != null) controller.setQuantity(line.id, qty);
      case 'discount':
        final spec = await showDiscountDialog(
          context,
          title: l10n.sellLineDiscount,
          current: line.manualDiscount,
        );
        if (spec == null) return;
        controller
          ..setLineDiscount(
            line.id,
            spec == const FixedDiscount(0) ? null : spec,
          )
          ..setApprover(null);
        if (mounted) await ensureDiscountApproval(context, ref);
      case 'note':
        final note = await showTextDialog(
          context,
          title: l10n.sellNote,
          label: l10n.sellNote,
          initial: line.note ?? '',
          maxLength: 120,
        );
        if (note != null) controller.setLineNote(line.id, note);
      case 'remove':
        controller.remove(line.id);
    }
  }

  Future<void> _billDiscount() async {
    final l10n = context.l10n;
    final controller = ref.read(cartControllerProvider.notifier);
    final spec = await showDiscountDialog(
      context,
      title: l10n.sellBillDiscount,
      current: ref.read(cartControllerProvider).billDiscount,
    );
    if (spec == null) return;
    controller
      ..setBillDiscount(spec == const FixedDiscount(0) ? null : spec)
      ..setApprover(null);
    if (mounted) await ensureDiscountApproval(context, ref);
  }

  Future<void> _voucher() async {
    final l10n = context.l10n;
    final controller = ref.read(cartControllerProvider.notifier);
    final current = ref.read(cartControllerProvider).voucherCode;
    if (current != null) {
      controller.setVoucher(null);
      return;
    }
    final code = await showTextDialog(
      context,
      title: l10n.voucherTitle,
      label: l10n.voucherCode,
      minLength: 3,
      maxLength: 64,
      tooShort: l10n.voucherCodeShort,
      upperCase: true,
    );
    if (code == null || code.isEmpty || !mounted) return;
    final voucher = await ref
        .read(posConfigRepositoryProvider)
        .findVoucher(code);
    if (!mounted) return;
    if (voucher == null) {
      AppToast.error(context, l10n.voucherUnknown(code.toUpperCase()));
      return;
    }
    controller.setVoucher(voucher.code);
  }

  Future<void> _hold() async {
    if (_busy) return;
    final l10n = context.l10n;
    if (ref.read(saleContextProvider) == null) return;
    setState(() => _busy = true);
    try {
      if (!await ensureDiscountApproval(context, ref)) return;
      if (!mounted) return;
      final ctx = ref.read(saleContextProvider);
      final bill = ref.read(currentBillProvider(discountLabels(l10n)));
      final cart = ref.read(cartControllerProvider);
      if (ctx == null || bill == null || cart.isEmpty) return;
      final cartController = ref.read(cartControllerProvider.notifier);
      final sync = ref.read(syncSchedulerProvider.notifier);
      final held = await ref
          .read(orderServiceProvider)
          .hold(cart: cart, bill: bill, ctx: ctx);
      cartController.clear();
      sync.syncNow().ignore();
      if (mounted) {
        AppToast.success(context, l10n.sellHeld(held.orderNumber!));
        if (widget.inSheet) Navigator.of(context).pop();
      }
    } on PosPermissionException catch (e) {
      if (mounted) AppToast.error(context, l10n.commonError('$e'));
    } on PosStateException catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sendToKitchen() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (await sendToKitchen(context, ref) && widget.inSheet && mounted) {
        Navigator.of(context).pop();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final l10n = context.l10n;
    final cart = ref.read(cartControllerProvider);
    if (cart.gatewayTenders.isNotEmpty) {
      AppToast.error(context, l10n.sellClearPaidQris);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => GlassDialog(
        title: Text(l10n.sellClearTitle),
        content: SingleChildScrollView(
          child: Text(
            cart.version > 0 ? l10n.sellClearHeldHint : l10n.sellClearHint,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            key: const Key('sell-clear-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.sellClear),
          ),
        ],
      ),
    );
    if ((ok ?? false) && mounted) {
      ref.read(cartControllerProvider.notifier).clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final cart = ref.watch(cartControllerProvider);
    final bill = ref.watch(currentBillProvider(discountLabels(l10n)));
    final ctx = ref.watch(saleContextProvider);
    final controller = ref.read(cartControllerProvider.notifier);
    final canDiscount = ctx?.staff.can('pos.discount') ?? false;
    final fnb = ctx?.config.fnbMode ?? false;
    final needsApproval =
        bill != null &&
        ctx != null &&
        bill.needsApproval(ctx.config.discountApprovalBps) &&
        cart.approvedBy == null;
    final lineBill = {
      for (final l in bill?.lines ?? const <BillLine>[]) l.id: l,
    };
    final itemDiscounts = <String, List<AppliedDiscount>>{};
    for (final d in bill?.discounts ?? const <AppliedDiscount>[]) {
      if (d.lineId != null) {
        itemDiscounts.putIfAbsent(d.lineId!, () => []).add(d);
      }
    }
    final skuCount = <String, int>{};
    for (final l in cart.lines) {
      skuCount[l.sku] = (skuCount[l.sku] ?? 0) + 1;
    }

    void pay() {
      final router = GoRouter.of(context);
      final route = ref.read(tenderChoiceProvider.notifier).route();
      if (widget.inSheet) Navigator.of(context).pop();
      router.go(route);
    }

    // Same rule as canStartPayment, from the values watched above.
    final payable = !_busy && !cart.isEmpty && bill != null && !needsApproval;
    final due = bill?.grandTotal ?? Money.zero;
    final choice = ref.watch(tenderChoiceProvider);
    final choiceNotifier = ref.read(tenderChoiceProvider.notifier);
    final tenders = quickTenders(ctx?.config);
    final tender = choiceNotifier.methodOf(tenders);

    final customer = Row(
      children: [
        Expanded(
          child: OutlinedButton(
            key: const Key('sell-customer'),
            style: OutlinedButton.styleFrom(
              backgroundColor: AppColors.panel,
              foregroundColor: AppColors.text,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
              textStyle: theme.textTheme.labelMedium,
            ),
            onPressed: () async {
              final picked = await showCustomerPicker(context);
              if (picked != null) controller.setCustomer(picked);
            },
            child: Row(
              children: [
                Icon(
                  cart.customer == null
                      ? Icons.person_add_outlined
                      : Icons.person_outline,
                  size: 18,
                  color: AppColors.primary,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    cart.customer?.name ?? l10n.cartPickCustomer,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const Icon(
                  Icons.expand_more,
                  size: 18,
                  color: AppColors.textMuted,
                ),
              ],
            ),
          ),
        ),
        if (cart.customer != null) ...[
          const SizedBox(width: AppSpacing.xs),
          IconButton(
            tooltip: l10n.commonRemove,
            onPressed: () => controller.setCustomer(null),
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ],
    );

    final noteShown = _noteOpen || (cart.note ?? '').isNotEmpty;
    ButtonStyle small({Color? fill, Color? ink}) => OutlinedButton.styleFrom(
      backgroundColor: fill ?? AppColors.panel,
      foregroundColor: ink ?? AppColors.textSecondary,
      minimumSize: const Size(0, 40),
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
      textStyle: theme.textTheme.labelMedium,
    );
    final discount = cart.billDiscount;
    final header = Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.sm,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                cart.orderNumber ?? l10n.sellNewBill,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontFeatures: AppTypography.tabular,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            StatusChip(label: l10n.sellItemsCount(cart.itemCount)),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            OutlinedButton.icon(
              key: const Key('sell-note'),
              style: noteShown
                  ? small(
                      fill: AppColors.primarySoft,
                      ink: AppColors.onPrimarySoft,
                    )
                  : small(),
              onPressed: () {
                if (noteShown) controller.setNote('');
                setState(() => _noteOpen = !noteShown);
              },
              icon: const Icon(Icons.edit_note, size: 18),
              label: Text(l10n.sellNote),
            ),
            if (canDiscount) ...[
              const SizedBox(width: AppSpacing.xs),
              OutlinedButton.icon(
                key: const Key('sell-bill-discount'),
                style: discount == null
                    ? small()
                    : small(
                        fill: AppColors.tertiaryContainer,
                        ink: AppColors.onTertiaryContainer,
                      ),
                onPressed: cart.isEmpty || _busy ? null : _billDiscount,
                icon: const Icon(Icons.sell_outlined, size: 16),
                label: Text(l10n.sellDiscount),
              ),
            ],
            IconButton(
              key: const Key('sell-clear'),
              tooltip: l10n.sellClear,
              onPressed: cart.isEmpty || _busy ? null : _clear,
              icon: const Icon(Icons.delete_outline, size: 20),
            ),
          ],
        ),
      ],
    );

    Widget line(CartLine line) {
      final keyTag = (skuCount[line.sku] ?? 0) > 1
          ? '${line.sku}-${line.id}'
          : line.sku;
      final priced = lineBill[line.id];
      final small = AppTypography.monoSmall.copyWith(
        color: AppColors.textMuted,
      );
      final unitPrice = line.unitPrice + line.modifiersUnitTotal;
      final last = line.quantity.milli <= 1000;
      return Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.xs),
        child: Material(
          key: Key('cart-line-$keyTag'),
          color: AppColors.panel,
          borderRadius: BorderRadius.circular(AppRadius.control),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: _busy ? null : () => _lineMenu(line),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.sm),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          line.displayName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium,
                        ),
                        Text(
                          line.allowDecimal
                              ? '${line.quantity.toPlain()} ${line.unitCode} × '
                                    '${unitPrice.format()}'
                              : unitPrice.format(),
                          style: small,
                        ),
                        for (final m in line.modifiers)
                          Text('+ ${m.name}', style: small),
                        if (line.note != null)
                          Text('"${line.note}"', style: small),
                        for (final d
                            in itemDiscounts[line.id] ??
                                const <AppliedDiscount>[])
                          Text(
                            '${d.description} -${d.amount.format()}',
                            style: small.copyWith(color: AppColors.tertiary),
                          ),
                      ],
                    ),
                  ),
                  if (!line.allowDecimal) ...[
                    const SizedBox(width: AppSpacing.xs),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: AppColors.white,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(color: AppColors.hairline),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _Stepper(
                            key: Key('cart-minus-$keyTag'),
                            icon: last ? Icons.delete_outline : Icons.remove,
                            color: last ? AppColors.error : AppColors.text,
                            onTap: () => controller.step(line.id, -1),
                          ),
                          ConstrainedBox(
                            constraints: const BoxConstraints(minWidth: 22),
                            child: Text(
                              line.quantity.toPlain(),
                              textAlign: TextAlign.center,
                              style: AppTypography.monoSmall,
                            ),
                          ),
                          _Stepper(
                            key: Key('cart-plus-$keyTag'),
                            icon: Icons.add,
                            color: AppColors.primary,
                            onTap: () => controller.step(line.id, 1),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(width: AppSpacing.sm),
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 84),
                    child: Text(
                      (priced?.gross ?? Money.zero).format(),
                      textAlign: TextAlign.right,
                      style: AppTypography.mono,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final actions = Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.sm,
      children: [
        OutlinedButton.icon(
          key: const Key('sell-voucher'),
          onPressed: cart.isEmpty || _busy ? null : _voucher,
          icon: Icon(
            cart.voucherCode == null
                ? Icons.confirmation_number_outlined
                : Icons.close,
            size: 18,
          ),
          label: Text(cart.voucherCode ?? l10n.voucherTitle),
        ),
        if (cart.customer != null && bill != null)
          _PointsButton(cart: cart, bill: bill),
        if (fnb && cart.hasKitchenItems)
          FilledButton.tonalIcon(
            key: const Key('sell-send-kitchen'),
            onPressed: _busy || pendingKitchenLines(cart).isEmpty
                ? null
                : _sendToKitchen,
            icon: const Icon(Icons.soup_kitchen_outlined, size: 18),
            label: Text(l10n.kitchenSend),
          ),
      ],
    );

    final subtotals = <(String, Money)>[
      if (bill != null) ...[
        (l10n.receiptSubtotal, bill.gross),
        if (bill.itemDiscount.rupiah > 0)
          (l10n.sellItemDiscounts, Money(-bill.itemDiscount.rupiah)),
        for (final d in bill.discounts.where((d) => d.lineId == null))
          (d.description, Money(-d.amount.rupiah)),
        if (bill.serviceCharge.rupiah > 0)
          (l10n.receiptService, bill.serviceCharge),
        if (bill.tax.rupiah > 0)
          (
            ctx?.config.pricing.taxInclusive ?? true
                ? l10n.sellTaxIncluded(ctx?.config.taxName ?? 'PPN')
                : ctx?.config.taxName ?? 'PPN',
            bill.tax,
          ),
        if (bill.rounding.rupiah != 0) (l10n.receiptRounding, bill.rounding),
      ],
    ];

    final subtotalRows = Column(
      children: [
        for (final (label, value) in subtotals)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: value.rupiah < 0
                          ? AppColors.tertiary
                          : AppColors.textMuted,
                    ),
                  ),
                ),
                Text(
                  value.format(),
                  style: AppTypography.mono.copyWith(
                    color: value.rupiah < 0 ? AppColors.tertiary : null,
                  ),
                ),
              ],
            ),
          ),
      ],
    );

    // What the cashier has to solve before paying.
    final alerts = [
      if (bill?.voucherProblem != null)
        Text(
          voucherProblemText(l10n, bill!.voucherProblem!),
          style: const TextStyle(color: AppColors.warningText),
        ),
      if (needsApproval)
        TextButton.icon(
          key: const Key('sell-request-approval'),
          onPressed: () => ensureDiscountApproval(context, ref),
          icon: const Icon(Icons.lock_outline, color: AppColors.warning),
          label: Text(l10n.sellNeedsApproval),
        ),
    ];

    final total = Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(l10n.cartTotalDue, style: theme.textTheme.titleLarge),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              due.format(),
              key: const Key('sell-total'),
              style: theme.textTheme.displayLarge?.copyWith(
                color: AppColors.primary,
                fontFeatures: AppTypography.tabular,
              ),
            ),
          ),
        ),
      ],
    );

    final tenderPills = Semantics(
      label: l10n.cartPaymentMethod,
      container: true,
      explicitChildNodes: true,
      child: Row(
        children: [
          for (final (i, o) in tenders.indexed) ...[
            if (i > 0) const SizedBox(width: AppSpacing.xs),
            Expanded(
              child: _TenderPill(
                key: Key('cart-tender-${o.id}'),
                option: o,
                selected: o.id == tender?.id,
                onTap: () => choiceNotifier.pick(o.id),
              ),
            ),
          ],
        ],
      ),
    );

    final cashBox = tender?.kind == TenderKind.cash && !cart.isEmpty
        ? _CashBox(
            key: ValueKey('cash-${cart.orderId}'),
            due: due,
            cash: choice.cash,
            onChanged: choiceNotifier.setCash,
          )
        : null;

    final buttons = Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            key: const Key('sell-hold'),
            style: OutlinedButton.styleFrom(
              backgroundColor: AppColors.panel,
              foregroundColor: AppColors.text,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            ),
            onPressed: cart.isEmpty || _busy ? null : _hold,
            icon: const Icon(Icons.pause, size: 20),
            label: Text(l10n.sellHold, maxLines: 1),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          flex: 2,
          child: PrimaryButton(
            key: const Key('sell-pay'),
            label: l10n.sellPayAmount(due.format()),
            icon: Icons.arrow_forward,
            expand: true,
            pay: true,
            onPressed: payable ? pay : null,
          ),
        ),
      ],
    );

    const gap = SizedBox(height: AppSpacing.md);
    return Material(
      color: AppColors.white,
      clipBehavior: Clip.antiAlias,
      shape: widget.inSheet
          ? null
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.card),
              side: const BorderSide(color: AppColors.hairline),
            ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: LayoutBuilder(
          builder: (context, c) {
            // On a low screen the lines need the room more than the
            // subtotals and the cash box, which then scroll with them.
            final roomy = c.maxHeight >= 600 && subtotals.length <= 5;
            final cashPinned = c.maxHeight >= 660;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                customer,
                const SizedBox(height: AppSpacing.sm),
                header,
                if (cart.tableId != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: InputChip(
                      key: const Key('sell-table'),
                      avatar: const Icon(
                        Icons.table_restaurant_outlined,
                        size: 18,
                      ),
                      label: Text(
                        l10n.ticketTable(
                          cart.tableName ?? '',
                          cart.guestCount ?? 0,
                        ),
                      ),
                      onDeleted: cart.version > 0
                          ? null
                          : controller.clearTable,
                    ),
                  ),
                const Divider(height: AppSpacing.md),
                Expanded(
                  child: ListView(
                    children: [
                      if (noteShown)
                        Padding(
                          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                          child: TextFormField(
                            key: ValueKey('sell-note-${cart.orderId}'),
                            initialValue: cart.note,
                            autofocus: _noteOpen,
                            inputFormatters: [
                              LengthLimitingTextInputFormatter(250),
                            ],
                            onChanged: controller.setNote,
                            decoration: InputDecoration(
                              isDense: true,
                              prefixIcon: const Icon(
                                Icons.sticky_note_2_outlined,
                                size: 18,
                              ),
                              hintText: l10n.cartNoteHint,
                            ),
                          ),
                        ),
                      if (cart.isEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            vertical: AppSpacing.xl,
                            horizontal: AppSpacing.lg,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.panel,
                            borderRadius: BorderRadius.circular(
                              AppRadius.control,
                            ),
                          ),
                          child: Column(
                            children: [
                              const Icon(
                                Icons.shopping_bag_outlined,
                                size: 32,
                                color: AppColors.textMuted,
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              Text(
                                l10n.cartEmptyTitle,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.titleMedium,
                              ),
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                l10n.sellEmpty,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: AppColors.textMuted,
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        for (final l in cart.lines) line(l),
                      const SizedBox(height: AppSpacing.sm),
                      actions,
                      if (!roomy) ...[gap, subtotalRows],
                      if (!cashPinned && cashBox != null) ...[gap, cashBox],
                      gap,
                    ],
                  ),
                ),
                if (alerts.isNotEmpty)
                  Container(
                    decoration: BoxDecoration(
                      color: AppColors.warningSoft,
                      borderRadius: BorderRadius.circular(AppRadius.control),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.md,
                      vertical: AppSpacing.xs,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: alerts,
                    ),
                  ),
                const Divider(height: AppSpacing.lg),
                if (roomy) subtotalRows,
                total,
                if (tenders.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.sm),
                  tenderPills,
                ],
                if (cashPinned && cashBox != null) ...[
                  const SizedBox(height: AppSpacing.sm),
                  cashBox,
                ],
                gap,
                buttons,
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Cash received: typed or a preset, with the change it gives.
class _CashBox extends StatefulWidget {
  const new({
    required this.due,
    required this.cash,
    required this.onChanged,
    super.key,
  });

  final Money due;

  /// Null for the exact amount.
  final int? cash;
  final ValueChanged<int?> onChanged;

  @override
  State<_CashBox> createState() => _CashBoxState();
}

class _CashBoxState extends State<_CashBox> {
  static const _notes = [50000, 100000, 200000, 500000];

  late final _input = TextEditingController(text: _text(widget.cash));

  static String _text(int? amount) =>
      amount == null ? '' : Money(amount).format().replaceAll('Rp', '').trim();

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _pick(int? amount) {
    _input.text = _text(amount);
    widget.onChanged(amount);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final change = (widget.cash ?? widget.due.rupiah) - widget.due.rupiah;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: AppColors.panel,
        borderRadius: BorderRadius.circular(AppRadius.control),
        border: Border.all(color: AppColors.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            children: [
              Text(l10n.cartCashReceived, style: theme.textTheme.labelSmall),
              Text(
                change < 0
                    ? l10n.cartShort(Money(-change).format())
                    : l10n.cartChangeDue(Money(change).format()),
                key: const Key('cart-change'),
                style: AppTypography.monoSmall.copyWith(
                  color: change < 0 ? AppColors.error : AppColors.primary,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          TextField(
            key: const Key('cart-cash-input'),
            controller: _input,
            keyboardType: TextInputType.number,
            inputFormatters: rupiahInputFormatters,
            style: AppTypography.mono,
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Padding(
                padding: EdgeInsets.only(
                  left: AppSpacing.md,
                  right: AppSpacing.xs,
                ),
                child: Text('Rp', style: AppTypography.mono),
              ),
              prefixIconConstraints: const BoxConstraints(),
              hintText: l10n.cartCashHint,
            ),
            onChanged: (v) => widget.onChanged(parseRupiah(v)),
          ),
          const SizedBox(height: AppSpacing.xs),
          Semantics(
            label: l10n.cartQuickCash,
            container: true,
            explicitChildNodes: true,
            child: Row(
              children: [
                for (final amount in <int?>[null, ..._notes])
                  Expanded(
                    flex: amount == null ? 3 : 2,
                    child: Padding(
                      padding: EdgeInsets.only(
                        left: amount == null ? 0 : AppSpacing.xs,
                      ),
                      child: _CashPreset(
                        key: Key('cart-cash-${amount ?? 'exact'}'),
                        label: amount == null
                            ? l10n.cartExact
                            : '${amount ~/ 1000}rb',
                        selected: widget.cash == amount,
                        // A note below the total cannot settle the bill.
                        onTap: amount != null && amount < widget.due.rupiah
                            ? null
                            : () => _pick(amount),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CashPreset extends StatelessWidget {
  const new({
    required this.label,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Opacity(
    opacity: onTap == null ? 0.45 : 1,
    child: Material(
      color: selected ? AppColors.primary : AppColors.white,
      clipBehavior: Clip.antiAlias,
      shape: StadiumBorder(
        side: selected
            ? BorderSide.none
            : const BorderSide(color: AppColors.hairline),
      ),
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 40,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              maxLines: 1,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: selected ? AppColors.white : AppColors.text,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Whether the bill can go to payment: items, a priced bill and no pending
/// discount approval. The Pay button and F12 both use it.
bool canStartPayment(WidgetRef ref, AppLocalizations l10n) {
  final cart = ref.read(cartControllerProvider);
  final bill = ref.read(currentBillProvider(discountLabels(l10n)));
  final ctx = ref.read(saleContextProvider);
  if (cart.isEmpty || bill == null) return false;
  final needsApproval =
      ctx != null &&
      bill.needsApproval(ctx.config.discountApprovalBps) &&
      cart.approvedBy == null;
  return !needsApproval;
}

/// A round +/- button in the quantity pill of a cart line.
class _Stepper extends StatelessWidget {
  const new({
    required this.icon,
    required this.color,
    required this.onTap,
    super.key,
  });

  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkResponse(
      onTap: onTap,
      radius: 22,
      child: SizedBox(
        width: 40,
        height: 44,
        child: Center(
          child: Container(
            width: 30,
            height: 30,
            decoration: const BoxDecoration(
              color: AppColors.panel,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 16, color: color),
          ),
        ),
      ),
    );
  }
}

/// The icon of a payment method kind, on cart and payment tiles.
IconData tenderIcon(TenderKind kind) => switch (kind) {
  TenderKind.cash => Icons.payments_outlined,
  TenderKind.qris => Icons.qr_code_2,
  TenderKind.card => Icons.credit_card,
  TenderKind.transfer => Icons.account_balance_outlined,
  TenderKind.ewallet => Icons.account_balance_wallet_outlined,
  TenderKind.kasbon => Icons.request_quote_outlined,
};

/// A payment method on the order panel: QRIS, card or cash.
class _TenderPill extends StatelessWidget {
  const new({
    required this.option,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final PaymentOption option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ink = selected ? AppColors.onPrimarySoft : AppColors.textSecondary;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? AppColors.primarySoft : AppColors.panel,
        clipBehavior: Clip.antiAlias,
        shape: StadiumBorder(
          side: BorderSide(
            color: selected ? AppColors.primary : AppColors.hairline,
          ),
        ),
        child: InkWell(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(tenderIcon(option.kind), color: ink, size: 18),
                const SizedBox(width: AppSpacing.xs),
                Flexible(
                  child: Text(
                    option.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: ink),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Spend the customer's points on this bill.
class _PointsButton extends ConsumerWidget {
  const new({required this.cart, required this.bill});

  final Cart cart;
  final Bill bill;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final rules = ref.watch(posConfigProvider).value?.business.loyalty;
    final customer = ref.watch(customerRowProvider(cart.customer!.id)).value;
    if (rules == null || !rules.enabled || customer == null) {
      return const SizedBox.shrink();
    }
    final balance = customer.pointsBalance;
    final maximum = rules.redeemable(
      balance: balance,
      payable: bill.grandTotal + bill.pointsDiscount,
    );
    return OutlinedButton.icon(
      key: const Key('sell-points'),
      onPressed: cart.isEmpty || (maximum == 0 && bill.pointsRedeemed == 0)
          ? null
          : () async {
              final points = await showPointsDialog(
                context,
                balance: balance,
                maximum: maximum,
                current: bill.pointsRedeemed,
                rules: rules,
              );
              if (points == null || !context.mounted) return;
              ref
                  .read(cartControllerProvider.notifier)
                  .setPointsToRedeem(points);
            },
      icon: const Icon(Icons.stars_outlined, size: 18),
      label: Text(
        bill.pointsRedeemed > 0
            ? l10n.pointsUsed(bill.pointsRedeemed)
            : l10n.pointsButton(balance),
      ),
    );
  }
}
