import 'dart:convert';

import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/order_payload.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

/// Payment types a refund can go back on (kasbon is never paid out).
const refundMethodTypes = ['cash', 'qris', 'card', 'transfer', 'ewallet'];

/// One sold line as the refund screen shows it.
class RefundLineInfo {
  const new({
    required this.line,
    required this.name,
    required this.allowDecimal,
    required this.unitCode,
  });

  final RefundableLine line;
  final String name;
  final bool allowDecimal;
  final String unitCode;
}

/// What can still be refunded on an order.
class OrderRefundInfo {
  const new({
    required this.lines,
    required this.refundable,
    required this.refunds,
    required this.paidMethodTypes,
    required this.remainingByMethod,
  });

  final List<RefundLineInfo> lines;

  /// Money received (non-kasbon payments) minus earlier refunds.
  final Money refundable;
  final List<RefundRow> refunds;

  /// Method types the customer paid with, kasbon excluded.
  final Set<String> paidMethodTypes;
  final Map<String, int> remainingByMethod;

  int available(String method) => (remainingByMethod[method] ?? 0).clamp(
    0,
    refundable.rupiah < 0 ? 0 : refundable.rupiah,
  );

  bool get fullyRefunded =>
      refundable.rupiah <= 0 ||
      lines.every((l) => l.line.remainingQuantity.milli <= 0);
}

/// Match the server's cumulative rounding. The final refund of a sale
/// reverses all earned points, including fractions from earlier returns.
List<int> pointsReversedByRefunds({
  required Map<String, dynamic> payload,
  required List<int> refundAmounts,
}) {
  final earned = (payload['points_earned'] as num? ?? 0).toInt();
  final grand = (payload['grand_total'] as num? ?? 0).toInt();
  var taken = 0;
  var cumulative = 0;
  return [
    for (final amount in refundAmounts)
      () {
        if (earned <= 0 || grand <= 0) return 0;
        cumulative += amount;
        final target = (earned * cumulative ~/ grand).clamp(0, earned);
        final points = target - taken;
        taken += points;
        return points < 0 ? 0 : points;
      }(),
  ];
}

/// Gives money back for part or all of a completed sale (`refund.create`).
/// Every refund needs someone with `pos.refund` to enter their PIN.
class RefundService {
  new(this._db, {this._uuid = const Uuid()});

  final AppDatabase _db;
  final Uuid _uuid;

  Stream<List<RefundRow>> watchForOrder(String orderId) =>
      (_db.select(_db.localRefunds)
            ..where((r) => r.orderId.equals(orderId))
            ..orderBy([(r) => OrderingTerm.asc(r.refundedAt)]))
          .watch();

  Future<OrderRefundInfo> info(LocalOrderRow order) async {
    final payload = (jsonDecode(order.payloadJson) as Map)
        .cast<String, dynamic>();
    final cart = Cart.fromJson(
      (jsonDecode(order.cartJson) as Map).cast<String, dynamic>(),
    );
    final cartLines = {for (final l in cart.lines) l.id: l};
    final refunds = await (_db.select(
      _db.localRefunds,
    )..where((r) => r.orderId.equals(order.id))).get();

    final refundedQty = <String, int>{};
    final refundedAmount = <String, int>{};
    for (final r in refunds) {
      for (final raw in jsonDecode(r.itemsJson) as List) {
        final item = (raw as Map).cast<String, dynamic>();
        final id = item['order_item_id'] as String;
        refundedQty[id] =
            (refundedQty[id] ?? 0) +
            Qty.parse(item['quantity'] as String).milli;
        refundedAmount[id] =
            (refundedAmount[id] ?? 0) + (item['amount'] as num).toInt();
      }
    }

    final rawItems = [
      for (final raw in payload['items'] as List)
        (raw as Map).cast<String, dynamic>(),
    ];
    final rawNets = [
      for (final item in rawItems) (item['net_amount'] as num).toInt(),
    ];
    final netSum = rawNets.fold(0, (a, b) => a + b);
    final grandTotal = (payload['grand_total'] as num?)?.toInt();
    // When exclusive tax, service charge, or rounding makes grand_total differ
    // from sum(net_amount), allocate grand_total across lines via largest
    // remainder so a full refund matches what the customer actually paid.
    final lineTotals =
        grandTotal != null &&
            grandTotal != netSum &&
            grandTotal >= 0 &&
            netSum > 0
        ? allocateLargestRemainder(grandTotal, rawNets)
        : rawNets;

    final lines = <RefundLineInfo>[];
    for (var i = 0; i < rawItems.length; i++) {
      final item = rawItems[i];
      final id = item['id'] as String;
      final variant = item['variant_name'] as String?;
      final cartLine = cartLines[id];
      lines.add(
        RefundLineInfo(
          line: RefundableLine(
            id: id,
            net: Money(lineTotals[i]),
            quantity: Qty.parse(item['quantity'] as String),
            refundedQuantity: Qty(refundedQty[id] ?? 0),
            refundedAmount: Money(refundedAmount[id] ?? 0),
          ),
          name: variant == null || variant == 'Default'
              ? item['product_name'] as String
              : '${item['product_name']} $variant',
          allowDecimal: cartLine?.allowDecimal ?? false,
          unitCode: cartLine?.unitCode ?? 'pcs',
        ),
      );
    }
    final kasbon = await (_db.select(
      _db.localReceivables,
    )..where((r) => r.orderId.equals(order.id))).getSingleOrNull();
    // Money received: the non-kasbon payments plus kasbon already repaid.
    final paid =
        (payload['paid_total'] as num? ?? 0).toInt() +
        (kasbon?.paidAmount ?? 0);
    final refunded = refunds.fold(0, (a, r) => a + r.amount);
    final remaining = <String, int>{};
    void apply(String method, int amount) {
      remaining[method] = (remaining[method] ?? 0) + amount;
    }

    for (final raw in payload['payments'] as List? ?? const []) {
      final p = raw as Map;
      if (p['method_type'] == 'kasbon' || (p['status'] ?? 'paid') != 'paid') {
        continue;
      }
      apply(p['method_type'] as String, p['amount'] as int);
    }
    final repayments = await (_db.select(
      _db.localReceivablePayments,
    )..where((r) => r.orderId.equals(order.id))).get();
    for (final p in repayments) {
      apply(p.methodType, p.amount);
    }
    final received = remaining.keys.toSet();
    for (final r in refunds) {
      apply(r.methodType, -r.amount);
    }
    return OrderRefundInfo(
      lines: lines,
      refundable: Money(paid - refunded),
      refunds: refunds,
      paidMethodTypes: received,
      remainingByMethod: remaining,
    );
  }

  /// Refunds [quantities] (order item id → quantity) of [order] on
  /// [methodType]. Cash comes out of the open shift's drawer. With
  /// [restock] the items go back on the shelf.
  Future<RefundRow> refund({
    required LocalOrderRow order,
    required Map<String, Qty> quantities,
    required String methodType,
    required bool restock,
    required String reason,
    required StaffMember approver,
    required SaleContext ctx,
  }) async {
    if (order.status != OrderStatus.completed.code) {
      throw const PosStateException('not_completed');
    }
    if (!ctx.staff.can('pos.sell')) {
      throw const PosPermissionException('pos.sell');
    }
    if (!approver.can('pos.refund')) {
      throw const PosPermissionException('pos.refund');
    }
    if (approver.employeeId == ctx.staff.employeeId) {
      throw const PosStateException('independent_approval');
    }
    if (!refundMethodTypes.contains(methodType)) {
      throw const PosStateException('refund_method');
    }
    final shiftId = ctx.shiftId;
    if (shiftId == null) {
      throw const PosStateException('shift_required');
    }
    final why = reason.trim();
    if (why.length < 3) throw const PosStateException('reason_required');

    return await _db.transaction(() async {
      final currentOrder = await (_db.select(
        _db.localOrders,
      )..where((o) => o.id.equals(order.id))).getSingleOrNull();
      if (currentOrder == null ||
          currentOrder.status != OrderStatus.completed.code) {
        throw const PosStateException('not_completed');
      }
      final current = await info(currentOrder);
      final plan = planRefund(
        lines: [for (final l in current.lines) l.line],
        quantities: quantities,
        refundable: current.refundable,
      );
      if (plan.problem != null) throw RefundRejected(plan.problem!);
      if (plan.total.rupiah > current.available(methodType)) {
        throw const PosStateException('refund_method_limit');
      }
      final shift = await (_db.select(
        _db.localShifts,
      )..where((s) => s.id.equals(shiftId))).getSingleOrNull();
      if (shift == null ||
          shift.status != 'open' ||
          shift.storeId != ctx.config.storeId) {
        throw const PosStateException('shift_closed');
      }

      final now = clock.now();
      final number = await nextDocumentNumber(_db, ctx, now, kind: 'refund');
      final items = [
        for (final i in plan.items)
          {
            'id': _uuid.v7(),
            'order_item_id': i.lineId,
            'quantity': i.quantity.toPayload(),
            'amount': i.amount.rupiah,
          },
      ];
      final row = RefundRow(
        id: _uuid.v7(),
        orderId: currentOrder.id,
        shiftId: ctx.shiftId,
        refundNumber: number,
        amount: plan.total.rupiah,
        methodType: methodType,
        restock: restock,
        reason: why,
        itemsJson: jsonEncode(items),
        employeeName: ctx.staff.fullName,
        approvedByName: approver.fullName,
        refundedAt: now,
      );
      final orderPayload = (jsonDecode(currentOrder.payloadJson) as Map)
          .cast<String, dynamic>();
      final reversed = pointsReversedByRefunds(
        payload: orderPayload,
        refundAmounts: [
          for (final r in current.refunds) r.amount,
          plan.total.rupiah,
        ],
      );
      final customerId = orderPayload['customer_id'] as String?;
      if (customerId != null && reversed.last > 0) {
        await _db.customUpdate(
          'UPDATE local_customers SET points_balance = points_balance - ? '
          'WHERE id = ?',
          variables: [
            Variable.withInt(reversed.last),
            Variable.withString(customerId),
          ],
          updates: {_db.localCustomers},
        );
      }
      await _db.into(_db.localRefunds).insert(row);

      if (restock) {
        final cart = Cart.fromJson(
          (jsonDecode(currentOrder.cartJson) as Map).cast<String, dynamic>(),
        );
        final byId = {for (final l in cart.lines) l.id: l};
        for (final i in plan.items) {
          final line = byId[i.lineId];
          if (line == null || !line.trackStock) continue;
          await addLocalStock(_db, line.variantId, i.quantity.milli, now);
        }
      }

      await _db.syncQueueDao.enqueue(
        entity: 'refund',
        action: 'create',
        clientUuid: _uuid.v7(),
        payload: {
          'id': row.id,
          'order_id': currentOrder.id,
          'refund_number': number,
          'reason': why,
          'amount': plan.total.rupiah,
          'method_type': methodType,
          'restock': restock,
          'employee_id': ctx.staff.employeeId,
          'approved_by': approver.employeeId,
          'shift_id': ctx.shiftId,
          'refunded_at': now.toUtc().toIso8601String(),
          'items': items,
        },
      );
      return row;
    });
  }
}
