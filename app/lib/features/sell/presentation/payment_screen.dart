import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/buttons.dart';
import 'package:cashiera/core/design_system/widgets/empty_state.dart';
import 'package:cashiera/core/design_system/widgets/flow.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/payments/payment_gateway.dart';
import 'package:cashiera/core/pos/money_input.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/features/printing/print_actions.dart';
import 'package:cashiera/features/sell/presentation/cart_panel.dart';
import 'package:cashiera/features/sell/presentation/qris_dialog.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

/// Banknote-friendly amounts at or above [due]: exact, then the next
/// multiples of Rp 5.000, 10.000, 50.000 and 100.000.
List<int> quickCashAmounts(int due) {
  if (due <= 0) return const [];
  final amounts = <int>{due};
  for (final unit in const [5000, 10000, 20000, 50000, 100000]) {
    final next = (due + unit - 1) ~/ unit * unit;
    if (next > due) amounts.add(next);
  }
  return (amounts.toList()..sort()).take(4).toList();
}

String settlementProblemText(AppLocalizations l10n, SettlementProblem p) =>
    switch (p) {
      SettlementProblem.invalidAmount => l10n.payInvalidAmount,
      SettlementProblem.nonCashExceedsDue => l10n.payNonCashTooMuch,
      SettlementProblem.multipleKasbon => l10n.payOneKasbon,
      SettlementProblem.unneededTender => l10n.payUnneeded,
    };

class PaymentScreen extends ConsumerStatefulWidget {
  const new({this.initialMethodId, this.initialAmount, super.key});

  /// Payment method to select on arrival (the cart's tiles); ignored when the
  /// store does not offer it.
  final String? initialMethodId;

  /// Amount to type in after selecting [initialMethodId] (quick cash).
  final int? initialAmount;

  @override
  ConsumerState<PaymentScreen> createState() => _PaymentScreenState();
}

class _PaymentScreenState extends ConsumerState<PaymentScreen> {
  static const _uuid = Uuid();
  bool _initialApplied = false;
  final _tenders = <Tender>[];
  final _amount = TextEditingController();
  final _reference = TextEditingController();
  PaymentOption? _method;
  bool _busy = false;

  @override
  void dispose() {
    _amount.dispose();
    _reference.dispose();
    super.dispose();
  }

  void _addTender(PaymentOption method, int amount) {
    if (_busy || method.gateway != null) return;
    final l10n = context.l10n;
    if (amount <= 0) {
      AppToast.error(context, l10n.payInvalidAmount);
      return;
    }
    final reference = _reference.text.trim();
    if (method.requiresReference && reference.isEmpty) {
      AppToast.error(context, l10n.payReferenceRequired(method.name));
      return;
    }
    setState(() {
      _tenders.add(
        Tender(
          id: _uuid.v7(),
          methodId: method.id,
          kind: method.kind,
          amount: Money(amount),
          reference: reference.isEmpty ? null : reference,
        ),
      );
      _amount.clear();
      _reference.clear();
      _method = null;
    });
  }

  /// Once: select the method (and amount) the cart asked for.
  void _applyInitial(List<PaymentOption> options, int remaining) {
    if (_initialApplied) return;
    _initialApplied = true;
    final initial = options
        .where((o) => o.id == widget.initialMethodId)
        .firstOrNull;
    if (initial == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await _select(initial, remaining);
      final amount = widget.initialAmount;
      if (mounted && amount != null && amount > 0) {
        setState(() => _amount.text = '$amount');
      }
    });
  }

  Future<void> _select(PaymentOption method, int remaining) async {
    if (method.kind == TenderKind.kasbon &&
        ref.read(cartControllerProvider).customer == null) {
      final customer = await showCustomerPicker(context);
      if (customer == null || !mounted) return;
      ref.read(cartControllerProvider.notifier).setCustomer(customer);
    }
    setState(() {
      _method = method;
      _amount.text = remaining > 0 ? '$remaining' : '';
    });
  }

  /// Dynamic QRIS: show the QR, and keep the payment on the bill once the
  /// gateway confirms it.
  Future<void> _gateway(PaymentOption method, int amount, int remaining) async {
    if (_busy) return;
    final l10n = context.l10n;
    final gateway = ref.read(paymentGatewayProvider);
    if (gateway == null) return;
    final isRecovery = ref.read(cartControllerProvider).pendingQris != null;
    if (amount <= 0 || (!isRecovery && amount > remaining)) {
      AppToast.error(context, l10n.payInvalidAmount);
      return;
    }
    setState(() => _busy = true);
    try {
      // Before the customer pays, so nothing can stop the bill afterwards.
      if (!await ensureDiscountApproval(context, ref) || !mounted) return;
      final ctx = ref.read(saleContextProvider);
      if (ctx == null) return;
      final cart = ref.read(cartControllerProvider);
      final bill = ref.read(currentBillProvider(discountLabels(l10n)));
      if (bill == null || ctx.shiftId == null) return;
      final service = ref.read(orderServiceProvider);
      final controller = ref.read(cartControllerProvider.notifier);
      final sync = ref.read(syncSchedulerProvider.notifier);
      final priorSplitTenders = List<Tender>.of(cart.splitTenders);
      final addedSplitTenders = List<Tender>.of(_tenders);
      var saved = cart;
      final paid = await showQrisDialog(
        context,
        gateway: gateway,
        amount: Money(amount),
        attemptId: cart.pendingQris?.id,
        prepare: (id) async {
          if (saved.pendingQris?.id != id) {
            // This write must commit before the first provider request. A new
            // ID is allowed only after the dialog confirms a terminal result.
            final attempt = Tender(
              id: id,
              methodId: method.id,
              kind: method.kind,
              amount: Money(amount),
              provider: method.gateway,
            );
            saved = await service.hold(
              cart: saved.copyWith(
                pendingQris: attempt,
                splitTenders: [...priorSplitTenders, ...addedSplitTenders],
              ),
              bill: bill,
              ctx: ctx,
              resolvedAttempt: saved.pendingQris?.id,
            );
            if (mounted) {
              _tenders.clear();
              controller.saved(saved);
            }
          }
          await sync.syncNow();
          if (!mounted ||
              ref.read(cartControllerProvider).orderId != saved.orderId) {
            throw const GatewayException('bill_not_ready');
          }
          return QrisRequest(
            chargeId: id,
            storeId: ctx.config.storeId,
            paymentMethodId: method.id,
            orderId: saved.orderId,
            orderNumber: saved.orderNumber,
            orderVersion: saved.version,
            amount: Money(amount),
          );
        },
      );
      if (!mounted ||
          ref.read(cartControllerProvider).orderId != saved.orderId) {
        return;
      }
      if (paid == null) {
        if (saved.pendingQris != null) {
          controller.clear();
          AppToast.error(context, l10n.qrisLeft);
          context.go(AppRoutes.sell);
        }
        return;
      }
      if (paid.state != ChargeState.paid) {
        final releaseAll = saved.gatewayTenders.isEmpty;
        final nextSplits = releaseAll ? const <Tender>[] : priorSplitTenders;
        final toRestore = releaseAll ? saved.splitTenders : addedSplitTenders;
        final released = await service.hold(
          cart: saved.copyWith(
            clearPendingQris: true,
            splitTenders: nextSplits,
          ),
          bill: bill,
          ctx: ctx,
          resolvedAttempt: paid.id,
        );
        if (mounted) {
          if (toRestore.isNotEmpty) _tenders.addAll(toRestore);
          controller.saved(released);
        }
        sync.syncNow().ignore();
        return;
      }
      ref
          .read(cartControllerProvider.notifier)
          .addGatewayTender(
            Tender(
              id: paid.id,
              methodId: method.id,
              kind: method.kind,
              amount: paid.amount,
              reference: paid.providerRef,
              provider: method.gateway,
              providerRef: paid.providerRef,
            ),
          );
      setState(() {
        _amount.clear();
        _method = null;
      });
      AppToast.success(context, l10n.qrisPaid(paid.amount.format()));
      await _savePaidBill(paid.id);
    } on Exception catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Holds the bill as soon as its QRIS money arrived: if the app closes now,
  /// the payment is still on the bill in the Held list.
  Future<void> _savePaidBill(String id) async {
    final l10n = context.l10n;
    final ctx = ref.read(saleContextProvider);
    final bill = ref.read(currentBillProvider(discountLabels(l10n)));
    final cart = ref.read(cartControllerProvider);
    if (ctx == null || bill == null) return;
    final cartController = ref.read(cartControllerProvider.notifier);
    final sync = ref.read(syncSchedulerProvider.notifier);
    try {
      final held = await ref
          .read(orderServiceProvider)
          .hold(cart: cart, bill: bill, ctx: ctx, resolvedAttempt: id);
      cartController.saved(held);
      sync.syncNow().ignore();
    } on Exception catch (e) {
      // The payment stays on the bill on screen.
      if (mounted) {
        AppToast.error(context, l10n.qrisNotSaved(posErrorText(l10n, e)));
      }
    }
  }

  Future<void> _finish() async {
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
      final settlement = settle(bill.grandTotal, [
        ...cart.gatewayTenders,
        ...cart.splitTenders,
        ..._tenders,
      ]);
      if (!settlement.isComplete) return;
      final cartController = ref.read(cartControllerProvider.notifier);
      final sync = ref.read(syncSchedulerProvider.notifier);
      final order = await ref
          .read(orderServiceProvider)
          .complete(cart: cart, bill: bill, settlement: settlement, ctx: ctx);
      cartController.clear();
      sync.syncNow().ignore();
      if (mounted) context.go(AppRoutes.receipt(order.id, justSold: true));
    } on PosStateException catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } on PosPermissionException catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final bill = ref.watch(currentBillProvider(discountLabels(l10n)));
    final ctx = ref.watch(saleContextProvider);
    final cart = ref.watch(cartControllerProvider);
    if (bill == null || ctx == null || cart.isEmpty) {
      return Scaffold(
        body: ListView(
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            FlowHeader(
              title: l10n.payTitle(l10n.sellNewBill),
              onBack: () => context.go(AppRoutes.sell),
              backKey: const Key('pay-back'),
            ),
            const SizedBox(height: AppSpacing.lg),
            GlassCard(
              child: EmptyState(
                icon: Icons.shopping_cart_outlined,
                message: l10n.sellEmpty,
              ),
            ),
          ],
        ),
      );
    }

    final tenders = [...cart.gatewayTenders, ...cart.splitTenders, ..._tenders];
    final settlement = settle(bill.grandTotal, tenders);
    final remaining = settlement.problem == null
        ? settlement.remaining.rupiah
        : bill.grandTotal.rupiah -
              tenders.fold<int>(0, (a, t) => a + t.amount.rupiah);
    final hasGateway = ref.watch(paymentGatewayProvider) != null;
    final options = ctx.config.paymentOptions
        .where(
          (o) =>
              o.kind != TenderKind.kasbon ||
              (ctx.config.kasbonEnabled && ctx.staff.can('kasbon.manage')),
        )
        .where((o) => o.gateway == null || hasGateway)
        .toList();
    final reserved = cart.pendingQris;
    if (reserved != null) {
      // The modal already displays the payment details while it is open.
      if (_busy) return const Scaffold(body: SizedBox.shrink());
      final option =
          options
              .where(
                (o) =>
                    o.id == reserved.methodId && o.gateway == reserved.provider,
              )
              .firstOrNull ??
          (hasGateway && reserved.provider != null
              ? PaymentOption(
                  id: reserved.methodId,
                  code: reserved.kind.code,
                  name: reserved.kind.code,
                  kind: reserved.kind,
                  requiresReference: false,
                  gateway: reserved.provider,
                )
              : null);
      return Scaffold(
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.qrisTitle(reserved.amount.format()),
                  style: theme.textTheme.headlineMedium,
                ),
                Text(cart.orderNumber ?? ''),
                const SizedBox(height: AppSpacing.md),
                Text(l10n.qrisUnconfirmed, textAlign: TextAlign.center),
                const SizedBox(height: AppSpacing.md),
                FilledButton(
                  key: const Key('qris-recover'),
                  onPressed: _busy || option == null
                      ? null
                      : () =>
                            _gateway(option, reserved.amount.rupiah, remaining),
                  child: Text(l10n.qrisCheckStatus),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () {
                          ref.read(cartControllerProvider.notifier).clear();
                          context.go(AppRoutes.sell);
                        },
                  child: Text(l10n.qrisLeave),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final method = _method;
    _applyInitial(options, remaining);

    final summary = GlassCard(
      level: GlassLevel.solid,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.payDue, style: theme.textTheme.titleMedium),
          Text(
            bill.grandTotal.format(),
            key: const Key('pay-due'),
            style: theme.textTheme.displaySmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: AppColors.primary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (cart.customer != null)
            Text(l10n.payCustomer(cart.customer!.name)),
          const Divider(height: AppSpacing.xl),
          for (final (i, t) in tenders.indexed)
            ListTile(
              key: Key('tender-$i'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                options.where((o) => o.id == t.methodId).firstOrNull?.name ??
                    t.kind.code,
              ),
              subtitle: t.reference == null ? null : Text(t.reference!),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(t.amount.format()),
                  if (t.isGateway)
                    const Padding(
                      padding: EdgeInsets.all(AppSpacing.sm),
                      child: Icon(Icons.verified, color: AppColors.success),
                    )
                  else if (cart.splitTenders.contains(t))
                    const Padding(
                      padding: EdgeInsets.all(AppSpacing.sm),
                      child: Icon(Icons.lock_outline),
                    )
                  else
                    IconButton(
                      tooltip: l10n.sellRemove,
                      onPressed: () => setState(() => _tenders.remove(t)),
                      icon: const Icon(Icons.close),
                    ),
                ],
              ),
            ),
          if (settlement.problem != null)
            Text(
              settlementProblemText(l10n, settlement.problem!),
              style: const TextStyle(color: AppColors.error),
            )
          else if (remaining > 0)
            Text(
              l10n.payRemaining(Money(remaining).format()),
              key: const Key('pay-remaining'),
              style: theme.textTheme.titleMedium?.copyWith(
                color: AppColors.warning,
              ),
            )
          else if (settlement.changeTotal.rupiah > 0)
            Text(
              l10n.payChange(settlement.changeTotal.format()),
              key: const Key('pay-change'),
              style: theme.textTheme.headlineSmall?.copyWith(
                color: AppColors.success,
                fontWeight: FontWeight.w700,
              ),
            ),
          if (settlement.kasbonAmount.rupiah > 0)
            Text(
              l10n.payKasbonNote(
                settlement.kasbonAmount.format(),
                ctx.config.business.kasbonDueDays,
              ),
            ),
          const SizedBox(height: AppSpacing.lg),
          PrimaryButton(
            key: const Key('pay-finish'),
            expand: true,
            pay: true,
            icon: Icons.check_circle_outline,
            onPressed: settlement.isComplete && !_busy ? _finish : null,
            label: l10n.payFinish,
          ),
        ],
      ),
    );

    final entry = GlassCard(
      level: GlassLevel.solid,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.payMethod, style: theme.textTheme.titleMedium),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              for (final o in options)
                _MethodTile(
                  key: Key('pay-method-${o.code}'),
                  option: o,
                  selected: method?.id == o.id,
                  onTap: remaining > 0 ? () => _select(o, remaining) : null,
                ),
            ],
          ),
          if (method != null) ...[
            const SizedBox(height: AppSpacing.lg),
            if (method.kind == TenderKind.cash) ...[
              Text(l10n.payQuickCash),
              const SizedBox(height: AppSpacing.sm),
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                children: [
                  for (final (i, amount) in quickCashAmounts(remaining).indexed)
                    ActionChip(
                      key: Key('pay-quick-$i'),
                      label: Text(
                        i == 0 ? l10n.payExact : Money(amount).format(),
                      ),
                      onPressed: () => _addTender(method, amount),
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            TextField(
              key: const Key('pay-amount'),
              controller: _amount,
              keyboardType: TextInputType.number,
              inputFormatters: rupiahInputFormatters,
              decoration: InputDecoration(
                labelText: method.kind == TenderKind.cash
                    ? l10n.payTendered
                    : l10n.payAmount,
                prefixText: 'Rp ',
              ),
              // A keyboard scanner also sends Enter. Starting a payment
              // requires an explicit action on the payment button.
            ),
            if (method.gateway == null &&
                method.kind != TenderKind.cash &&
                method.kind != TenderKind.kasbon) ...[
              const SizedBox(height: AppSpacing.md),
              TextField(
                key: const Key('pay-reference'),
                controller: _reference,
                decoration: InputDecoration(
                  labelText: method.requiresReference
                      ? l10n.payReference
                      : l10n.payReferenceOptional,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.md),
            if (method.gateway != null)
              PrimaryButton(
                key: const Key('pay-qris-create'),
                expand: true,
                onPressed: () =>
                    _gateway(method, parseRupiah(_amount.text) ?? 0, remaining),
                icon: Icons.qr_code_2,
                label: l10n.payQrisCreate,
              )
            else
              SecondaryButton(
                key: const Key('pay-add'),
                onPressed: () =>
                    _addTender(method, parseRupiah(_amount.text) ?? 0),
                icon: Icons.add,
                label: l10n.payAdd(method.name),
              ),
          ],
        ],
      ),
    );

    // The shell's top bar stays; this is the payment flow.
    return Scaffold(
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1200),
          child: ListView(
            padding: const EdgeInsets.all(AppSpacing.lg),
            children: [
              FlowHeader(
                title: l10n.payTitle(cart.orderNumber ?? l10n.sellNewBill),
                onBack:
                    cart.gatewayTenders.isNotEmpty || cart.pendingQris != null
                    ? null
                    : () => context.go(AppRoutes.sell),
                backKey: const Key('pay-back'),
              ),
              const SizedBox(height: AppSpacing.lg),
              LayoutBuilder(
                builder: (context, c) => c.maxWidth >= 900
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: summary),
                          const SizedBox(width: AppSpacing.lg),
                          Expanded(child: entry),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          entry,
                          const SizedBox(height: AppSpacing.md),
                          summary,
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A payment method tile; the selected one is on the soft primary tone.
class _MethodTile extends StatelessWidget {
  const new({
    required this.option,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final PaymentOption option;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppColors.primary : AppColors.textSecondary;
    return Opacity(
      opacity: onTap == null ? 0.5 : 1,
      child: Material(
        color: selected ? AppColors.primarySoft : AppColors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.control),
          side: BorderSide(
            color: selected ? AppColors.primary : AppColors.hairline,
          ),
        ),
        child: InkWell(
          customBorder: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.control),
          ),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 96, minHeight: 64),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(tenderIcon(option.kind), color: color),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    option.name,
                    style: TextStyle(fontWeight: FontWeight.w600, color: color),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
