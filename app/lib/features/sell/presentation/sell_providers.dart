import 'dart:convert';

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/catalog/catalog_item.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

part 'sell_providers.g.dart';

String? _storeId(Ref ref) => ref.watch(
  sessionControllerProvider.select((s) => s.value?.device?.storeId),
);

// Written by hand: riverpod_generator cannot name Drift row types.

/// The categories in display order, for the filter tabs and product colours.
final StreamProvider<List<CatalogCategory>> sellCategoriesProvider =
    StreamProvider.autoDispose(
      (ref) => ref.watch(terminalCatalogProvider).watchCategories(),
    );

/// The terminal's open shift, or null.
final StreamProvider<ShiftRow?> openShiftProvider =
    StreamProvider.autoDispose<ShiftRow?>((ref) {
      final storeId = _storeId(ref);
      if (storeId == null) return Stream.value(null);
      return ref.watch(shiftServiceProvider).watchOpen(storeId);
    });

final StreamProvider<List<LocalOrderRow>> heldOrdersProvider =
    StreamProvider.autoDispose<List<LocalOrderRow>>(
      (ref) => ref.watch(orderServiceProvider).watch(statuses: {'held'}),
    );

/// How many products are at or under their reorder point.
final StreamProvider<int> lowStockProvider = StreamProvider.autoDispose<int>(
  (ref) => ref
      .watch(terminalCatalogProvider)
      .watchItems()
      .map((items) => items.where((i) => i.trackStock && i.isLow).length),
);

/// Today's bills (store-local day), newest first.
final StreamProvider<List<LocalOrderRow>> todaysOrdersProvider =
    StreamProvider.autoDispose<List<LocalOrderRow>>((ref) {
      final config = ref.watch(posConfigProvider).value;
      final offset = Duration(minutes: config?.utcOffsetMinutes ?? 7 * 60);
      final local = clock.now().toUtc().add(offset);
      final startOfDay = DateTime.utc(
        local.year,
        local.month,
        local.day,
      ).subtract(offset);
      return ref
          .watch(orderServiceProvider)
          .watch(
            statuses: {'completed', 'cancelled', 'held', 'voided'},
            since: startOfDay.toLocal(),
          );
    });

@Riverpod(keepAlive: true)
Stream<PosConfig?> posConfig(Ref ref) {
  final storeId = _storeId(ref);
  if (storeId == null) return Stream.value(null);
  return ref.watch(posConfigRepositoryProvider).watch(storeId);
}

@Riverpod(keepAlive: true)
Stream<List<Promotion>> allPromotions(Ref ref) =>
    ref.watch(posConfigRepositoryProvider).watchPromotions();

/// Ticks so time-bound promotions start and stop without touching the cart.
@Riverpod(keepAlive: true)
Stream<DateTime> posClock(Ref ref) async* {
  yield clock.now();
  yield* Stream.periodic(const Duration(seconds: 30), (_) => clock.now());
}

/// Discount descriptions in the till's language.
DiscountLabels discountLabels(AppLocalizations l10n) => DiscountLabels(
  manualLine: l10n.discountManualLine,
  manualBill: l10n.discountManualBill,
  voucherPrefix: l10n.discountVoucher,
  points: l10n.discountPoints,
);

/// The bill being rung up. Lives across screens (sell → pay → back) and
/// across staff switches, until it is finished, held or cleared.
@Riverpod(keepAlive: true)
class CartController extends _$CartController {
  static const _uuid = Uuid();

  @override
  Cart build() {
    ref.listen(sessionControllerProvider, (previous, next) {
      final prevDevice = previous?.value?.device;
      final nextDevice = next.value?.device;
      if (prevDevice != null &&
          (nextDevice == null || nextDevice.storeId != prevDevice.storeId)) {
        state = _fresh();
      }
    });
    return _fresh();
  }

  bool get _paymentLocked =>
      state.gatewayTenders.isNotEmpty || state.pendingQris != null;

  Cart _fresh() => Cart(orderId: _uuid.v7(), startedAt: clock.now());

  /// Adds [item] (or adds to its line). Weighed items get their own line.
  void add(
    CatalogItem item, {
    Qty? quantity,
    List<CartModifier> modifiers = const [],
  }) {
    if (_paymentLocked) return;
    final line = CartLine(
      id: _uuid.v7(),
      variantId: item.variantId,
      productId: item.productId,
      categoryId: item.categoryId,
      productName: item.productName,
      variantName: item.variantName,
      sku: item.sku,
      unitCode: item.unitCode,
      allowDecimal: item.allowDecimal,
      unitPrice: item.price,
      unitCost: item.cost,
      isTaxable: item.isTaxable,
      trackStock: item.trackStock,
      quantity: quantity ?? Qty.one,
      modifiers: modifiers,
      kitchenStation: item.kitchenStation,
    );
    final lines = [...state.lines];
    final same = item.allowDecimal
        ? -1
        : lines.indexWhere((l) => l.sameItemAs(line));
    if (same >= 0) {
      final existing = lines[same];
      lines[same] = existing.copyWith(
        quantity: Qty(existing.quantity.milli + line.quantity.milli),
      );
    } else {
      lines.add(line);
    }
    state = state.copyWith(lines: lines, clearApproval: true);
  }

  void setQuantity(String lineId, Qty quantity) {
    if (_paymentLocked) return;
    if (quantity.milli <= 0) return remove(lineId);
    _update(lineId, (l) => l.copyWith(quantity: quantity), clearApproval: true);
  }

  void step(String lineId, int delta) {
    if (_paymentLocked) return;
    final line = state.lines.where((l) => l.id == lineId).firstOrNull;
    if (line == null) return;
    setQuantity(lineId, Qty(line.quantity.milli + delta * 1000));
  }

  void remove(String lineId) {
    if (_paymentLocked) return;
    state = state.copyWith(
      lines: state.lines.where((l) => l.id != lineId).toList(),
      clearApproval: true,
    );
  }

  void setLineDiscount(String lineId, DiscountSpec? discount) {
    if (_paymentLocked) return;
    _update(
      lineId,
      (l) => discount == null
          ? l.copyWith(clearDiscount: true)
          : l.copyWith(manualDiscount: discount),
      clearApproval: true,
    );
  }

  void setLineNote(String lineId, String note) => _update(
    lineId,
    (l) => note.trim().isEmpty
        ? l.copyWith(clearNote: true)
        : l.copyWith(note: note.trim()),
  );

  void setBillDiscount(DiscountSpec? discount) {
    if (_paymentLocked) return;
    state = discount == null
        ? state.copyWith(clearBillDiscount: true, clearApproval: true)
        : state.copyWith(billDiscount: discount, clearApproval: true);
  }

  /// Records who approved the manual discounts (or clears it).
  void setApprover(String? employeeId) => state = employeeId == null
      ? state.copyWith(clearApproval: true)
      : state.copyWith(approvedBy: employeeId);

  void setCustomer(CartCustomer? customer) {
    if (_paymentLocked) return;
    if (customer == null) {
      state = state.copyWith(clearCustomer: true, clearApproval: true);
      return;
    }
    final changed = customer.id != state.customer?.id;
    state = state.copyWith(
      customer: customer,
      pointsToRedeem: changed ? 0 : state.pointsToRedeem,
      clearApproval: changed,
    );
  }

  /// The note on the whole bill; empty removes it.
  void setNote(String note) => state = note.trim().isEmpty
      ? state.copyWith(clearNote: true)
      : state.copyWith(note: note);

  void setVoucher(String? code) {
    if (_paymentLocked) return;
    state = code == null
        ? state.copyWith(clearVoucher: true, clearApproval: true)
        : state.copyWith(
            voucherCode: code.trim().toUpperCase(),
            clearApproval: true,
          );
  }

  /// Points to spend on this bill (0 removes them).
  void setPointsToRedeem(int points) {
    if (_paymentLocked) return;
    state = state.copyWith(
      pointsToRedeem: points < 0 ? 0 : points,
      clearApproval: true,
    );
  }

  void resume(LocalOrderRow order) {
    // The held snapshot can predate a payment on this very same bill.
    if (state.gatewayTenders.isNotEmpty || state.pendingQris != null) return;
    state = Cart.fromJson(
      (jsonDecode(order.cartJson) as Map).cast<String, dynamic>(),
    );
  }

  /// Takes over the number and version [held] got when it was saved while it
  /// stays on screen.
  void saved(Cart held) {
    if (state.orderId != held.orderId) return;
    state = state.copyWith(
      orderNumber: held.orderNumber,
      version: held.version,
      pendingQris: held.pendingQris,
      splitTenders: held.splitTenders,
      clearPendingQris: held.pendingQris == null,
    );
  }

  void clear() => state = _fresh();

  /// Starts a dine-in bill on [tableId] (F&B), or moves the current one there.
  void seatAt({
    required String tableId,
    required String tableName,
    required int guests,
  }) {
    if (_paymentLocked) return;
    state = state.copyWith(
      orderType: 'dine_in',
      tableId: tableId,
      tableName: tableName,
      guestCount: guests,
    );
  }

  /// A payment the gateway confirmed (kept with the bill).
  void addGatewayTender(Tender tender) => state = state.copyWith(
    clearPendingQris: true,
    gatewayTenders: [
      for (final t in state.gatewayTenders)
        if (t.id != tender.id) t,
      tender,
    ],
  );

  /// Back to a takeaway bill.
  void clearTable() {
    if (_paymentLocked) return;
    state = state.copyWith(clearTable: true);
  }

  void _update(
    String lineId,
    CartLine Function(CartLine) change, {
    bool clearApproval = false,
  }) => state = state.copyWith(
    lines: [
      for (final l in state.lines)
        if (l.id == lineId) change(l) else l,
    ],
    clearApproval: clearApproval,
  );
}

/// The voucher entered on the cart, looked up in the local mirror.
@riverpod
Future<Voucher?> cartVoucher(Ref ref) async {
  final code = ref.watch(cartControllerProvider.select((c) => c.voucherCode));
  if (code == null) return null;
  return await ref.watch(posConfigRepositoryProvider).findVoucher(code);
}

/// The current cart priced with this store's settings and the promotions
/// active right now.
@riverpod
Bill? currentBill(Ref ref, DiscountLabels labels) {
  final config = ref.watch(posConfigProvider).value;
  if (config == null) return null;
  final cart = ref.watch(cartControllerProvider);
  final now = ref.watch(posClockProvider).value ?? clock.now();
  final promotions = (ref.watch(allPromotionsProvider).value ?? const [])
      .where(
        (p) => p.isActiveAt(
          now,
          utcOffsetMinutes: config.utcOffsetMinutes,
          storeId: config.storeId,
        ),
      )
      .toList();
  return calculateBill(
    lines: [for (final l in cart.lines) l.toPricing()],
    settings: config.pricing,
    promotions: promotions,
    billDiscount: cart.billDiscount,
    voucher: ref.watch(cartVoucherProvider).value,
    points: cart.customer == null || cart.pointsToRedeem <= 0
        ? null
        : PointsRedemption(
            points: cart.pointsToRedeem,
            pointValue: config.business.loyalty.pointValue,
            minRedeemPoints: config.business.loyalty.minRedeemPoints,
          ),
    now: now.toUtc(),
    labels: labels,
  );
}

/// Store, terminal, person on duty and shift, when all are known.
@riverpod
SaleContext? saleContext(Ref ref) {
  final session = ref.watch(sessionControllerProvider).value;
  final config = ref.watch(posConfigProvider).value;
  final device = session?.device;
  final staff = session?.staff;
  if (config == null || device == null || staff == null) return null;
  return SaleContext(
    config: config,
    deviceCode: device.deviceCode,
    staff: staff,
    shiftId: ref.watch(openShiftProvider).value?.id,
  );
}

/// The payment methods offered on the order panel; the payment screen has
/// them all.
List<PaymentOption> quickTenders(PosConfig? config) =>
    (config?.paymentOptions ?? const <PaymentOption>[])
        .where((o) => o.kind != TenderKind.kasbon)
        .take(3)
        .toList();

/// The method and cash picked on the order panel before paying. A null
/// method is the first one offered, null cash the exact amount. Starts over
/// with every bill.
class TenderChoice extends Notifier<({String? methodId, int? cash})> {
  @override
  ({String? methodId, int? cash}) build() {
    ref.watch(cartControllerProvider.select((c) => c.orderId));
    return (methodId: null, cash: null);
  }

  void pick(String methodId) => state = (methodId: methodId, cash: null);

  void setCash(int? amount) => state = (methodId: state.methodId, cash: amount);

  /// The method in use among [offered].
  PaymentOption? methodOf(List<PaymentOption> offered) =>
      offered.where((o) => o.id == state.methodId).firstOrNull ??
      offered.firstOrNull;

  /// The payment screen with this choice filled in.
  String route() {
    final method = methodOf(quickTenders(ref.read(posConfigProvider).value));
    return AppRoutes.payWith(
      methodId: method?.id,
      amount: method?.kind == TenderKind.cash ? state.cash : null,
    );
  }
}

final tenderChoiceProvider =
    NotifierProvider<TenderChoice, ({String? methodId, int? cash})>(
      TenderChoice.new,
    );
