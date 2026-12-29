import 'dart:convert';

import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/order_payload.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_errors.dart';
import 'package:cashiera/core/printing/receipt_jobs.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

export 'package:cashiera/core/pos/audit_service.dart';
export 'package:cashiera/core/pos/fnb_service.dart';
export 'package:cashiera/core/pos/kasbon_service.dart';
export 'package:cashiera/core/pos/pos_errors.dart';
export 'package:cashiera/core/pos/refund_service.dart';
export 'package:cashiera/core/pos/shift_service.dart';

/// Adds a customer on the terminal (`customer.upsert`).
class CustomerService {
  new(this._db, {this._uuid = const Uuid()});

  final AppDatabase _db;
  final Uuid _uuid;

  static final phonePattern = RegExp(r'^\+?[0-9]{8,15}$');

  Future<CartCustomer> quickAdd({
    required StaffMember staff,
    required String storeId,
    required String name,
    String? phone,
  }) async {
    if (!staff.can('customer.manage')) {
      throw const PosPermissionException('customer.manage');
    }
    final cleanName = name.trim();
    final cleanPhone = phone?.replaceAll(RegExp(r'[\s-]'), '');
    if (cleanName.isEmpty) throw ArgumentError.value(name, 'name');
    if (cleanPhone != null &&
        cleanPhone.isNotEmpty &&
        !phonePattern.hasMatch(cleanPhone)) {
      throw ArgumentError.value(phone, 'phone');
    }
    final id = _uuid.v7();
    final phoneValue = cleanPhone == null || cleanPhone.isEmpty
        ? null
        : cleanPhone;
    return await _db.transaction(() async {
      await _db
          .into(_db.localCustomers)
          .insert(
            LocalCustomersCompanion.insert(
              id: id,
              name: cleanName,
              phone: Value(phoneValue),
              isActive: true,
              updatedAt: clock.now(),
            ),
          );
      await _db.syncQueueDao.enqueue(
        entity: 'customer',
        action: 'upsert',
        clientUuid: _uuid.v7(),
        payload: {
          'id': id,
          'store_id': storeId,
          'name': cleanName,
          'phone': phoneValue,
          'employee_id': staff.employeeId,
        },
      );
      return CartCustomer(id: id, name: cleanName, phone: phoneValue);
    });
  }

  /// Changes a customer's name and phone (`customer.upsert` on an existing
  /// id). Points and kasbon are not touched.
  Future<void> update({
    required StaffMember staff,
    required String storeId,
    required String id,
    required String name,
    String? phone,
  }) async {
    if (!staff.can('customer.manage')) {
      throw const PosPermissionException('customer.manage');
    }
    final cleanName = name.trim();
    final cleanPhone = phone?.replaceAll(RegExp(r'[\s-]'), '');
    final phoneValue = cleanPhone == null || cleanPhone.isEmpty
        ? null
        : cleanPhone;
    if (cleanName.isEmpty) throw ArgumentError.value(name, 'name');
    if (phoneValue != null && !phonePattern.hasMatch(phoneValue)) {
      throw ArgumentError.value(phone, 'phone');
    }
    await _db.transaction(() async {
      await (_db.update(
        _db.localCustomers,
      )..where((c) => c.id.equals(id))).write(
        LocalCustomersCompanion(
          name: Value(cleanName),
          phone: Value(phoneValue),
          updatedAt: Value(clock.now()),
        ),
      );
      await _db.syncQueueDao.enqueue(
        entity: 'customer',
        action: 'upsert',
        clientUuid: _uuid.v7(),
        payload: {
          'id': id,
          'store_id': storeId,
          'name': cleanName,
          'phone': phoneValue,
          'employee_id': staff.employeeId,
        },
      );
    });
  }
}

/// Where a sale happens: store, terminal, shift.
class SaleContext {
  const new({
    required this.config,
    required this.deviceCode,
    required this.staff,
    this.shiftId,
  });

  final PosConfig config;
  final String deviceCode;
  final StaffMember staff;
  final String? shiftId;
}

/// `PST-T1-261106-0001` (orders) or `R-PST-T1-261106-0001` (refunds,
/// [kind] `refund`): counted per terminal, per kind and per store-local
/// business date. Call inside the transaction that saves the document.
Future<String> nextDocumentNumber(
  AppDatabase db,
  SaleContext ctx,
  DateTime at, {
  String kind = 'order',
}) async {
  final date = DateFormat('yyMMdd').format(ctx.config.businessDate(at));
  final name = '$kind:${ctx.deviceCode}:$date';
  final current = await (db.select(
    db.localCounters,
  )..where((c) => c.name.equals(name))).getSingleOrNull();
  final next = (current?.value ?? 0) + 1;
  await db
      .into(db.localCounters)
      .insertOnConflictUpdate(
        LocalCountersCompanion.insert(name: name, value: next),
      );
  final prefix = kind == 'order' ? '' : 'R-';
  return '$prefix${ctx.config.storeCode}-${ctx.deviceCode}-$date-'
      '${next.toString().padLeft(4, '0')}';
}

/// Adds [deltaMilli] to `stock_levels` for [variantId], creating the row when
/// it does not exist locally yet (matching Postgres `apply_stock_delta`).
Future<void> addLocalStock(
  AppDatabase db,
  String variantId,
  int deltaMilli,
  DateTime now,
) => db.customUpdate(
  'INSERT INTO stock_levels (variant_id, quantity_milli, updated_at) '
  'VALUES (?, ?, ?) '
  'ON CONFLICT(variant_id) DO UPDATE SET '
  'quantity_milli = stock_levels.quantity_milli + excluded.quantity_milli, '
  'updated_at = excluded.updated_at',
  variables: [
    Variable.withString(variantId),
    Variable.withInt(deltaMilli),
    Variable<DateTime>(now),
  ],
  updates: {db.stockLevels},
);

/// A reserved QR is not a payment. Only the original attempt may resolve it.
String? pendingQrisId(LocalOrderRow? row) => row == null
    ? null
    : ((jsonDecode(row.cartJson) as Map)['pending_qris'] as Map?)?['id']
          as String?;

/// Whether a held bill already carries QRIS money the gateway confirmed.
bool hasGatewayPayment(LocalOrderRow order) =>
    ((jsonDecode(order.cartJson) as Map)['gateway_tenders'] as List?)
        ?.isNotEmpty ??
    false;

/// What the customer paid on [order] through the payment gateway.
Money gatewayPaid(LocalOrderRow order) => Money(
  [
    for (final p
        in (jsonDecode(order.payloadJson) as Map)['payments'] as List? ??
            const [])
      if (p case {'provider': String _, 'amount': final num amount})
        amount.toInt(),
  ].fold(0, (a, b) => a + b),
);

/// Holds, finishes and cancels bills. Each change writes the local order,
/// the local stock and the outbox item in one transaction, so a sale is
/// never half-saved, and receipts work offline at once.
class OrderService {
  new(this._db, {this._uuid = const Uuid()});

  ReceiptJobs get receiptJobs => ReceiptJobs(_db);

  static const _closedStatuses = {'completed', 'voided', 'cancelled'};

  final AppDatabase _db;
  final Uuid _uuid;

  Future<String> _nextNumber(SaleContext ctx, DateTime at) =>
      nextDocumentNumber(_db, ctx, at);

  Future<void> _requireOpenShift(SaleContext ctx) async {
    final shiftId = ctx.shiftId;
    if (shiftId == null) throw const PosStateException('shift_required');
    final shift = await (_db.select(
      _db.localShifts,
    )..where((s) => s.id.equals(shiftId))).getSingleOrNull();
    if (shift == null ||
        shift.status != 'open' ||
        shift.storeId != ctx.config.storeId) {
      throw const PosStateException('shift_closed');
    }
  }

  Future<void> _requireApprover(
    String approverId,
    SaleContext ctx,
    Set<String> permissions,
  ) async {
    final row = await (_db.select(
      _db.localStaff,
    )..where((s) => s.employeeId.equals(approverId))).getSingleOrNull();
    if (row != null) {
      final approver = StaffMember.fromRow(row);
      if (!approver.isActive) {
        throw PosPermissionException(permissions.first);
      }
      for (final p in permissions) {
        if (!approver.can(p)) throw PosPermissionException(p);
      }
      return;
    }
    if (approverId == ctx.staff.employeeId && ctx.staff.isActive) {
      for (final p in permissions) {
        if (!ctx.staff.can(p)) throw PosPermissionException(p);
      }
      return;
    }
    throw PosPermissionException(permissions.first);
  }

  Future<void> _checkDiscounts(Cart cart, Bill bill, SaleContext ctx) async {
    if (bill.maxManualBps > 0 && !ctx.staff.can('pos.discount')) {
      throw const PosPermissionException('pos.discount');
    }
    if (bill.needsApproval(ctx.config.discountApprovalBps)) {
      final approverId = cart.approvedBy;
      if (approverId == null) {
        throw const PosStateException('approval_required');
      }
      await _requireApprover(approverId, ctx, const {'pos.discount_override'});
    }
  }

  /// Refuses a second open bill on a dining table of this terminal.
  Future<void> _checkTable(Cart cart) async {
    final tableId = cart.tableId;
    if (tableId == null) return;
    final held =
        await (_db.select(_db.localOrders)..where(
              (o) => o.status.equals('held') & o.id.equals(cart.orderId).not(),
            ))
            .get();
    for (final o in held) {
      if ((jsonDecode(o.cartJson) as Map)['table_id'] == tableId) {
        throw const PosStateException('table_occupied');
      }
    }
  }

  /// Parks the bill (status `held`). Returns the cart with its number and
  /// version, to keep editing or to finish later.
  Future<Cart> hold({
    required Cart cart,
    required Bill bill,
    required SaleContext ctx,
    String? resolvedAttempt,
  }) async {
    if (!ctx.staff.can('pos.sell')) {
      throw const PosPermissionException('pos.sell');
    }
    if (cart.isEmpty) throw const PosStateException('empty');
    return await _db.transaction(() async {
      await _checkDiscounts(cart, bill, ctx);
      final existing = await find(cart.orderId);
      final pending = pendingQrisId(existing);
      if (pending != resolvedAttempt) {
        throw const PosStateException('gateway_unconfirmed');
      }
      if (existing != null && _closedStatuses.contains(existing.status)) {
        throw const PosStateException('order_closed');
      }
      await _checkTable(cart);
      final now = clock.now().toUtc();
      final number =
          existing?.orderNumber ??
          cart.orderNumber ??
          await _nextNumber(ctx, now);
      final version =
          (existing != null && existing.version > cart.version
              ? existing.version
              : cart.version) +
          1;
      final saved = cart.copyWith(orderNumber: number, version: version);
      final payload = buildOrderPayload(
        cart: saved,
        bill: bill,
        config: ctx.config,
        cashierId: ctx.staff.employeeId,
        orderNumber: number,
        status: OrderStatus.held,
        version: saved.version,
        shiftId: ctx.shiftId,
        uuid: _uuid,
      );
      await _save(saved, payload, bill, ctx, OrderStatus.held, now);
      return saved;
    });
  }

  /// Finishes the sale: payments must cover the bill exactly (change only
  /// on cash), a shift must be open, kasbon needs a customer.
  Future<LocalOrderRow> complete({
    required Cart cart,
    required Bill bill,
    required Settlement settlement,
    required SaleContext ctx,
  }) async {
    if (!ctx.staff.can('pos.sell')) {
      throw const PosPermissionException('pos.sell');
    }
    if (cart.isEmpty) throw const PosStateException('empty');
    if (ctx.shiftId == null) throw const PosStateException('shift_required');
    if (!settlement.isComplete) throw const PosStateException('not_paid');
    if (settlement.kasbonAmount.rupiah > 0) {
      if (!ctx.config.kasbonEnabled) {
        throw const PosStateException('kasbon_disabled');
      }
      if (cart.customer == null) {
        throw const PosStateException('kasbon_requires_customer');
      }
      if (!ctx.staff.can('kasbon.manage')) {
        throw const PosPermissionException('kasbon.manage');
      }
    }

    return await _db.transaction(() async {
      await _requireOpenShift(ctx);
      await _checkDiscounts(cart, bill, ctx);
      final existing = await find(cart.orderId);
      final pending = pendingQrisId(existing);
      if (cart.pendingQris != null ||
          (pending != null &&
              !cart.gatewayTenders.any((t) => t.id == pending))) {
        throw const PosStateException('gateway_unconfirmed');
      }
      final settledIds = settlement.payments.map((p) => p.tender.id).toSet();
      if (settledIds.length != settlement.payments.length ||
          settlement.paidTotal + settlement.kasbonAmount != bill.grandTotal) {
        throw const PosStateException('not_paid');
      }
      final original = existing == null
          ? null
          : Cart.fromJson(
              (jsonDecode(existing.cartJson) as Map).cast<String, dynamic>(),
            );
      final requiredTenders = [
        ...cart.gatewayTenders,
        if (original != null) ...original.gatewayTenders,
        if (original != null) ...original.splitTenders,
      ];
      for (final t in requiredTenders) {
        if (!settlement.payments.any(
          (p) =>
              p.tender.id == t.id &&
              p.tender.kind == t.kind &&
              p.tender.methodId == t.methodId &&
              p.tender.amount == t.amount &&
              p.tender.provider == t.provider &&
              p.tender.providerRef == t.providerRef,
        )) {
          throw const PosStateException('gateway_unconfirmed');
        }
      }
      if (ctx.config.paymentOptions.isNotEmpty) {
        final optionsById = {
          for (final o in ctx.config.paymentOptions) o.id: o,
        };
        for (final p in settlement.payments) {
          final t = p.tender;
          final opt = optionsById[t.methodId];
          if (opt == null) {
            final recoveredGateway =
                original != null &&
                original.gatewayTenders.any(
                  (g) =>
                      g.id == t.id &&
                      g.methodId == t.methodId &&
                      g.kind == t.kind &&
                      g.amount == t.amount &&
                      g.provider != null &&
                      (g.providerRef?.trim().isNotEmpty ?? false),
                );
            if (!recoveredGateway) throw const PosStateException('not_paid');
            continue;
          }
          if (opt.kind != t.kind) {
            throw const PosStateException('not_paid');
          }
          if (opt.gateway != null) {
            if (t.provider != opt.gateway ||
                (t.providerRef?.trim().isEmpty ?? true)) {
              throw const PosStateException('gateway_unconfirmed');
            }
          } else if (opt.requiresReference &&
              (t.reference?.trim().isEmpty ?? true)) {
            throw const PosStateException('not_paid');
          }
        }
      }
      if (existing != null && _closedStatuses.contains(existing.status)) {
        throw const PosStateException('order_closed');
      }
      if (bill.pointsRedeemed > 0) {
        final balance = cart.customer == null
            ? 0
            : await _pointsBalance(cart.customer!.id);
        final problem = ctx.config.business.loyalty.check(
          points: bill.pointsRedeemed,
          balance: balance,
        );
        if (problem != null || cart.customer == null) {
          throw const PosStateException('points');
        }
      }
      await _checkTable(cart);
      final now = clock.now().toUtc();
      final number =
          existing?.orderNumber ??
          cart.orderNumber ??
          await _nextNumber(ctx, now);
      final version =
          (existing != null && existing.version > cart.version
              ? existing.version
              : cart.version) +
          1;
      final saved = cart.copyWith(orderNumber: number, version: version);
      final payload = buildOrderPayload(
        cart: saved,
        bill: bill,
        config: ctx.config,
        cashierId: ctx.staff.employeeId,
        orderNumber: number,
        status: OrderStatus.completed,
        version: saved.version,
        shiftId: ctx.shiftId,
        settlement: settlement,
        completedAt: now,
        uuid: _uuid,
      );
      for (final line in saved.lines.where((l) => l.trackStock)) {
        await addLocalStock(_db, line.variantId, -line.quantity.milli, now);
      }
      final row = await _save(
        saved,
        payload,
        bill,
        ctx,
        OrderStatus.completed,
        now,
      );
      await _customerEffects(payload, sign: 1, now: now);
      await receiptJobs.schedule(row);
      return row;
    });
  }

  /// Cancels a held bill. The person needs `pos.void`; otherwise
  /// [approvedBy] (someone who has it) cancels on their behalf.
  Future<void> cancelHeld({
    required LocalOrderRow order,
    required SaleContext ctx,
    required String reason,
    String? approvedBy,
  }) async {
    final why = reason.trim();
    if (why.length < 3) {
      throw const PosStateException('reason_required');
    }
    final canVoid = ctx.staff.can('pos.void');
    if (!canVoid && approvedBy == null) {
      throw const PosPermissionException('pos.void');
    }
    return await _db.transaction(() async {
      final current = await find(order.id);
      if (current == null || current.status != OrderStatus.held.code) {
        throw const PosStateException('not_held');
      }
      final saved = jsonDecode(current.cartJson) as Map;
      if (saved['pending_qris'] != null) {
        throw const PosStateException('gateway_unconfirmed');
      }
      if ((saved['gateway_tenders'] as List?)?.isNotEmpty ?? false) {
        throw const PosStateException('gateway_paid');
      }
      final requiredPerms = <String>{
        if (!canVoid) 'pos.void',
        if (current.printedAt != null && !ctx.staff.can('pos.void_after_print'))
          'pos.void_after_print',
      };
      if (requiredPerms.isNotEmpty) {
        if (approvedBy == null) {
          throw requiredPerms.contains('pos.void')
              ? const PosPermissionException('pos.void')
              : const PosStateException('approval_required');
        }
        await _requireApprover(approvedBy, ctx, requiredPerms);
      }
      final now = clock.now().toUtc();
      final payload = (jsonDecode(current.payloadJson) as Map)
          .cast<String, dynamic>();
      final version = current.version + 1;
      payload
        ..['status'] = OrderStatus.cancelled.code
        ..['version'] = version
        ..['payments'] = const <Object>[]
        ..['cancel'] = {
          'cancelled_by': canVoid ? ctx.staff.employeeId : approvedBy,
          'reason': why,
          'approved_by': approvedBy,
          'cancelled_at': now.toUtc().toIso8601String(),
        };
      await (_db.update(
        _db.localOrders,
      )..where((o) => o.id.equals(current.id))).write(
        LocalOrdersCompanion(
          status: Value(OrderStatus.cancelled.code),
          version: Value(version),
          payloadJson: Value(jsonEncode(payload)),
          updatedAt: Value(now),
        ),
      );
      await _db.syncQueueDao.enqueue(
        entity: 'order',
        action: 'upsert',
        clientUuid: _uuid.v7(),
        payload: payload,
      );
    });
  }

  /// Voids a completed sale: the stock comes back and the cash leaves the
  /// drawer of the shift open now. The person needs `pos.void`, or
  /// [approver] (who has it) voids on their behalf. After the receipt was
  /// printed, [approver] must hold `pos.void_after_print`.
  Future<void> voidOrder({
    required LocalOrderRow order,
    required SaleContext ctx,
    required String reason,
    StaffMember? approver,
  }) async {
    if (ctx.shiftId == null) throw const PosStateException('shift_required');
    final why = reason.trim();
    if (why.length < 3) {
      throw const PosStateException('reason_required');
    }
    final canVoid = ctx.staff.can('pos.void');
    if (approver != null && !approver.isActive) {
      throw const PosPermissionException('pos.void');
    }
    if (!canVoid && !(approver?.can('pos.void') ?? false)) {
      throw const PosPermissionException('pos.void');
    }
    return await _db.transaction(() async {
      await _requireOpenShift(ctx);
      final current = await find(order.id);
      if (current == null || current.status != OrderStatus.completed.code) {
        throw const PosStateException('not_completed');
      }
      final output = await receiptJobs.read(current.id);
      if (output?.state == 'sending' || output?.drawer == 'sending') {
        throw const PosStateException('print_busy');
      }
      final printed = current.printedAt != null || output?.state == 'uncertain';
      if (printed && approver == null) {
        throw const PosStateException('approval_required');
      }
      if (printed && !approver!.can('pos.void_after_print')) {
        throw const PosPermissionException('pos.void_after_print');
      }
      if (printed && approver!.employeeId == ctx.staff.employeeId) {
        final staffRows = await (_db.select(
          _db.localStaff,
        )..where((s) => s.isActive.equals(true))).get();
        final hasColleague = staffRows
            .map(StaffMember.fromRow)
            .any(
              (s) =>
                  s.employeeId != ctx.staff.employeeId &&
                  s.can('pos.void_after_print'),
            );
        if (hasColleague) {
          throw const PosStateException('independent_approval');
        }
      }
      final refunds = await (_db.select(
        _db.localRefunds,
      )..where((r) => r.orderId.equals(current.id))).get();
      if (refunds.isNotEmpty) {
        throw const PosStateException('void_after_refund');
      }
      final kasbon = await (_db.select(
        _db.localReceivables,
      )..where((r) => r.orderId.equals(current.id))).getSingleOrNull();
      if (kasbon != null && kasbon.paidAmount > 0) {
        throw const PosStateException('void_with_kasbon_payments');
      }
      final now = clock.now().toUtc();
      await _customerEffects(
        (jsonDecode(current.payloadJson) as Map).cast<String, dynamic>(),
        sign: -1,
        now: now,
      );
      final by = canVoid ? ctx.staff : approver!;
      await (_db.update(
        _db.localOrders,
      )..where((o) => o.id.equals(current.id))).write(
        LocalOrdersCompanion(
          status: const Value('voided'),
          voidedAt: Value(now),
          voidReason: Value(why),
          voidedByName: Value(by.fullName),
          voidedShiftId: Value(ctx.shiftId),
          updatedAt: Value(now),
        ),
      );
      final cart = Cart.fromJson(
        (jsonDecode(current.cartJson) as Map).cast<String, dynamic>(),
      );
      for (final line in cart.lines.where((l) => l.trackStock)) {
        await addLocalStock(_db, line.variantId, line.quantity.milli, now);
      }
      await _db.syncQueueDao.enqueue(
        entity: 'order',
        action: 'void',
        clientUuid: _uuid.v7(),
        payload: {
          'order_id': current.id,
          'voided_by': by.employeeId,
          'approved_by': approver?.employeeId,
          'reason': why,
          'shift_id': ctx.shiftId,
          'voided_at': now.toUtc().toIso8601String(),
          'receipt_printed_at': current.printedAt?.toUtc().toIso8601String(),
        },
      );
    });
  }

  Future<int> _pointsBalance(String customerId) async =>
      (await (_db.select(
            _db.localCustomers,
          )..where((c) => c.id.equals(customerId))).getSingleOrNull())
          ?.pointsBalance ??
      0;

  /// A sale's points and kasbon on this terminal's copy: [sign] 1 when it
  /// completes, -1 when it is voided. The server does the same on its side;
  /// the next pull brings its figures once the outbox is empty.
  Future<void> _customerEffects(
    Map<String, dynamic> payload, {
    required int sign,
    required DateTime now,
  }) async {
    final customerId = payload['customer_id'] as String?;
    if (customerId == null) return;
    final earned = (payload['points_earned'] as num? ?? 0).toInt();
    final redeemed = (payload['points_redeemed'] as num? ?? 0).toInt();
    final delta = sign * (earned - redeemed);
    if (delta != 0) {
      await _db.customUpdate(
        'UPDATE local_customers SET points_balance = points_balance + ? '
        'WHERE id = ?',
        variables: [Variable.withInt(delta), Variable.withString(customerId)],
        updates: {_db.localCustomers},
      );
    }
    final orderId = payload['id'] as String;
    if (sign < 0) {
      await (_db.update(
        _db.localReceivables,
      )..where((r) => r.orderId.equals(orderId))).write(
        LocalReceivablesCompanion(
          status: const Value('void'),
          updatedAt: Value(now),
        ),
      );
      return;
    }
    final kasbon = [
      for (final p in payload['payments'] as List? ?? const [])
        if ((p as Map)['method_type'] == 'kasbon') (p['amount'] as num).toInt(),
    ].fold(0, (a, b) => a + b);
    final due = payload['kasbon_due_date'] as String?;
    if (kasbon > 0 && due != null) {
      await _db
          .into(_db.localReceivables)
          .insertOnConflictUpdate(
            LocalReceivablesCompanion.insert(
              orderId: orderId,
              customerId: customerId,
              amount: kasbon,
              paidAmount: 0,
              dueDate: DateTime.parse('${due}T00:00:00Z'),
              status: 'open',
              updatedAt: now,
            ),
          );
    }
  }

  /// The operator checked the output and found the receipt. This action
  /// sends neither a receipt nor a drawer pulse.
  Future<void> confirmReceiptFound(String orderId) => _db.transaction(() async {
    final order = await find(orderId);
    if (order?.status != 'completed' ||
        (await receiptJobs.read(orderId))?.state != 'uncertain') {
      throw const PosStateException('order_closed');
    }
    await markPrinted(orderId);
    await _db.customUpdate(
      "UPDATE receipt_jobs SET state='sent' "
      "WHERE order_id=? AND state='uncertain'",
      variables: [Variable(orderId)],
      updates: {_db.localOrders},
    );
  });

  /// The receipt went to a printer: later voids need approval.
  Future<void> markPrinted(String orderId) => _db.transaction(() async {
    final order = await (_db.select(
      _db.localOrders,
    )..where((o) => o.id.equals(orderId))).getSingle();
    if (order.status != OrderStatus.completed.code) return;
    if (order.printedAt != null) return;
    final now = clock.now().toUtc();
    await (_db.update(_db.localOrders)..where((o) => o.id.equals(orderId)))
        .write(LocalOrdersCompanion(printedAt: Value(now)));
    await _db.syncQueueDao.enqueue(
      entity: 'order',
      action: 'mark_printed',
      clientUuid: _uuid.v7(),
      payload: {
        'order_id': orderId,
        'printed_at': now.toUtc().toIso8601String(),
      },
    );
  });

  Future<LocalOrderRow> _save(
    Cart cart,
    Map<String, dynamic> payload,
    Bill bill,
    SaleContext ctx,
    OrderStatus status,
    DateTime now,
  ) async {
    final existing = await (_db.select(
      _db.localOrders,
    )..where((o) => o.id.equals(cart.orderId))).getSingleOrNull();
    final row = LocalOrderRow(
      id: cart.orderId,
      orderNumber: cart.orderNumber!,
      status: status.code,
      version: cart.version,
      cartJson: jsonEncode(cart.toJson()),
      payloadJson: jsonEncode(payload),
      grandTotal: bill.grandTotal.rupiah,
      itemCount: cart.itemCount,
      customerName: cart.customer?.name,
      cashierName: ctx.staff.fullName,
      shiftId: ctx.shiftId,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
      completedAt: status == OrderStatus.completed ? now : null,
      printedAt: existing?.printedAt,
    );
    await _db.into(_db.localOrders).insertOnConflictUpdate(row);
    await _db.syncQueueDao.enqueue(
      entity: 'order',
      action: 'upsert',
      clientUuid: _uuid.v7(),
      payload: payload,
    );
    return row;
  }

  Stream<List<LocalOrderRow>> watch({
    required Set<String> statuses,
    DateTime? since,
  }) {
    final select = _db.select(_db.localOrders)
      ..where((o) => o.status.isIn(statuses));
    final sinceUtc = since?.toUtc();
    if (sinceUtc != null) {
      // Drift stores DateTimes as ISO-8601 text; local and UTC strings do not
      // compare consistently in SQLite, so apply a safe +/-1 day SQL bound and
      // filter/sort accurately by UTC instant in Dart.
      select.where(
        (o) => o.updatedAt.isBiggerOrEqualValue(
          sinceUtc.subtract(const Duration(days: 1)),
        ),
      );
    }
    select.orderBy([(o) => OrderingTerm.desc(o.updatedAt)]);
    return select.watch().map((rows) {
      return (sinceUtc == null
            ? List<LocalOrderRow>.of(rows)
            : rows
                  .where((o) => !o.updatedAt.toUtc().isBefore(sinceUtc))
                  .toList())
        ..sort((a, b) => b.updatedAt.toUtc().compareTo(a.updatedAt.toUtc()));
    });
  }

  Stream<LocalOrderRow?> watchOne(String id) => (_db.select(
    _db.localOrders,
  )..where((o) => o.id.equals(id))).watchSingleOrNull();

  Future<LocalOrderRow?> find(String id) => (_db.select(
    _db.localOrders,
  )..where((o) => o.id.equals(id))).getSingleOrNull();
}
