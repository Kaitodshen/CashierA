import 'dart:convert';

import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:clock/clock.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const store = 'store-pst';

const config = PosConfig(
  storeId: store,
  storeCode: 'PST',
  storeName: 'CashierA Pusat',
  utcOffsetMinutes: 7 * 60,
  pricing: PricingSettings(taxRateBps: 1100),
  taxName: 'PPN',
  taxEnabled: true,
  discountApprovalBps: 2000,
  kasbonEnabled: true,
  receiptFooter: 'Terima kasih',
  paperMm: 58,
  business: BusinessInfo(name: 'CashierA'),
  paymentOptions: [],
);

const cashier = StaffMember(
  employeeId: 'e-eko',
  fullName: 'Eko Saputra',
  roleCode: 'cashier',
  permissions: {
    'pos.sell',
    'pos.discount',
    'shift.manage',
    'customer.manage',
    'kasbon.manage',
  },
  pinHash: null,
);

CartLine mie({String qty = '3'}) => CartLine(
  id: 'line-mie',
  variantId: 'v-mie',
  productId: 'p-mie',
  productName: 'Mie Goreng Instan',
  variantName: 'Original',
  sku: 'MIE-GRG-ORI',
  unitCode: 'pcs',
  allowDecimal: false,
  unitPrice: const Money(3500),
  unitCost: const Money(2700),
  isTaxable: true,
  trackStock: true,
  quantity: Qty.parse(qty),
);

Tender cash(int amount) => Tender(
  id: 'pay-cash',
  methodId: 'm-cash',
  kind: TenderKind.cash,
  amount: Money(amount),
);

Bill price(Cart cart) => calculateBill(
  lines: [for (final l in cart.lines) l.toPricing()],
  settings: config.pricing,
  billDiscount: cart.billDiscount,
);

void main() {
  late AppDatabase db;
  late OrderService orders;
  late ShiftService shifts;
  // 2026-11-06 01:30 UTC = 08:30 WIB.
  final now = DateTime.utc(2026, 11, 6, 1, 30);

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    orders = OrderService(db);
    shifts = ShiftService(db);
    await db
        .into(db.stockLevels)
        .insert(
          StockLevelsCompanion.insert(
            variantId: 'v-mie',
            quantityMilli: 10000,
            updatedAt: now,
          ),
        );
    await db
        .into(db.localStaff)
        .insert(
          LocalStaffCompanion.insert(
            employeeId: 'e-budi',
            fullName: 'Budi Santoso',
            roleCode: 'manager',
            permissions: jsonEncode([
              'pos.sell',
              'pos.discount',
              'pos.discount_override',
              'pos.void',
              'pos.void_after_print',
            ]),
            isActive: true,
            syncedAt: now,
          ),
        );
  });

  tearDown(() => db.close());

  Future<List<Map<String, dynamic>>> queued(String entity) async => [
    for (final row in await (db.select(
      db.syncQueue,
    )..orderBy([(q) => OrderingTerm.asc(q.id)])).get())
      if (row.entity == entity)
        (jsonDecode(row.payload) as Map).cast<String, dynamic>(),
  ];

  Future<SaleContext> context() async {
    final shift = await withClock(
      Clock.fixed(now),
      () => shifts.open(
        storeId: store,
        staff: cashier,
        openingCash: const Money(200000),
      ),
    );
    return SaleContext(
      config: config,
      deviceCode: 'T1',
      staff: cashier,
      shiftId: shift.id,
    );
  }

  test('an open shift never authorizes non-sales staff', () async {
    final sale = await context();
    final kitchen = SaleContext(
      config: config,
      deviceCode: 'T1',
      shiftId: sale.shiftId,
      staff: const StaffMember(
        employeeId: 'k',
        fullName: 'Dapur',
        roleCode: 'kitchen',
        permissions: {'kitchen.view'},
        pinHash: null,
      ),
    );
    final cart = Cart(orderId: 'food', startedAt: now, lines: [mie()]);
    final bill = price(cart);
    await expectLater(
      orders.hold(cart: cart, bill: bill, ctx: kitchen),
      throwsA(isA<PosPermissionException>()),
    );
    await expectLater(
      orders.complete(
        cart: cart,
        bill: bill,
        ctx: kitchen,
        settlement: settle(bill.grandTotal, [cash(20000)]),
      ),
      throwsA(isA<PosPermissionException>()),
    );
    expect(await queued('order'), isEmpty);
  });

  test('opening a shift queues shift.open once', () async {
    await context();
    await withClock(
      Clock.fixed(now),
      () => shifts.open(
        storeId: store,
        staff: cashier,
        openingCash: const Money(5),
      ),
    );
    final opened = await queued('shift');
    expect(opened, hasLength(1), reason: 'a second open returns the first');
    expect(opened.single['opening_cash'], 200000);
  });

  test('hold, then finish: one order, two versions, stock once', () async {
    final ctx = await context();
    var cart = Cart(orderId: 'order-1', startedAt: now, lines: [mie()]);

    cart = await withClock(
      Clock.fixed(now),
      () => orders.hold(cart: cart, bill: price(cart), ctx: ctx),
    );
    expect(cart.orderNumber, 'PST-T1-261106-0001');
    expect(cart.version, 1);

    final bill = price(cart);
    final done = await withClock(
      Clock.fixed(now.add(const Duration(minutes: 3))),
      () => orders.complete(
        cart: cart,
        bill: bill,
        settlement: settle(bill.grandTotal, [cash(20000)]),
        ctx: ctx,
      ),
    );
    expect(done.status, 'completed');
    expect(done.version, 2);

    final sent = await queued('order');
    expect(sent.map((p) => p['id']), ['order-1', 'order-1']);
    expect(sent.map((p) => p['status']), ['held', 'completed']);
    expect(sent.map((p) => p['version']), [1, 2]);
    expect(sent.first['payments'], isEmpty);
    final payment = (sent.last['payments'] as List).single as Map;
    expect(payment['amount'], 10500);
    expect(payment['tendered_amount'], 20000);
    expect(payment['change_amount'], 9500);
    expect(sent.last['shift_id'], ctx.shiftId);
    expect(sent.last['order_number'], 'PST-T1-261106-0001');

    expect(await db.select(db.localOrders).get(), hasLength(1));
    final stock = await db.select(db.stockLevels).getSingle();
    expect(stock.quantityMilli, 7000, reason: '10 - 3, deducted once');
  });

  test('order numbers count per business date in store time', () async {
    final ctx = await context();
    Future<String> sell(String id, DateTime at) async {
      final cart = Cart(
        orderId: id,
        startedAt: at,
        lines: [mie(qty: '1')],
      );
      final bill = price(cart);
      final row = await withClock(
        Clock.fixed(at),
        () => orders.complete(
          cart: cart,
          bill: bill,
          settlement: settle(bill.grandTotal, [cash(3500)]),
          ctx: ctx,
        ),
      );
      return row.orderNumber;
    }

    expect(await sell('a', now), 'PST-T1-261106-0001');
    expect(await sell('b', now), 'PST-T1-261106-0002');
    // 17:30 UTC on the 6th is already 00:30 on the 7th in Jakarta.
    expect(
      await sell('c', DateTime.utc(2026, 11, 6, 17, 30)),
      'PST-T1-261107-0001',
    );
  });

  test('a sale needs an open shift and full payment', () async {
    const noShift = SaleContext(
      config: config,
      deviceCode: 'T1',
      staff: cashier,
    );
    final cart = Cart(orderId: 'x', startedAt: now, lines: [mie()]);
    final bill = price(cart);
    await expectLater(
      orders.complete(
        cart: cart,
        bill: bill,
        settlement: settle(bill.grandTotal, [cash(20000)]),
        ctx: noShift,
      ),
      throwsA(
        isA<PosStateException>().having(
          (e) => e.code,
          'code',
          'shift_required',
        ),
      ),
    );
    final ctx = await context();
    await expectLater(
      orders.complete(
        cart: cart,
        bill: bill,
        settlement: settle(bill.grandTotal, [cash(5000)]),
        ctx: ctx,
      ),
      throwsA(
        isA<PosStateException>().having((e) => e.code, 'code', 'not_paid'),
      ),
    );
    expect(await queued('order'), isEmpty, reason: 'nothing half-saved');
  });

  test('kasbon needs a customer', () async {
    final ctx = await context();
    final cart = Cart(orderId: 'k', startedAt: now, lines: [mie()]);
    final bill = price(cart);
    final kasbon = settle(bill.grandTotal, [
      Tender(
        id: 'pay-k',
        methodId: 'm-kasbon',
        kind: TenderKind.kasbon,
        amount: bill.grandTotal,
      ),
    ]);
    await expectLater(
      orders.complete(cart: cart, bill: bill, settlement: kasbon, ctx: ctx),
      throwsA(
        isA<PosStateException>().having(
          (e) => e.code,
          'code',
          'kasbon_requires_customer',
        ),
      ),
    );

    final withCustomer = cart.copyWith(
      customer: const CartCustomer(id: 'c-1', name: 'Bu Sari'),
    );
    await withClock(
      Clock.fixed(now),
      () => orders.complete(
        cart: withCustomer,
        bill: bill,
        settlement: kasbon,
        ctx: ctx,
      ),
    );
    final sent = (await queued('order')).single;
    expect(sent['customer_id'], 'c-1');
    expect(sent['paid_total'], 0);
    expect(sent['kasbon_due_date'], '2026-12-06', reason: '30 days');
  });

  test('a big manual discount needs an approver', () async {
    final ctx = await context();
    final cart = Cart(
      orderId: 'd',
      startedAt: now,
      lines: [mie()],
      billDiscount: const DiscountSpec.percent(2500),
    );
    final bill = price(cart);
    final settlement = settle(bill.grandTotal, [cash(10000)]);
    await expectLater(
      orders.complete(cart: cart, bill: bill, settlement: settlement, ctx: ctx),
      throwsA(
        isA<PosStateException>().having(
          (e) => e.code,
          'code',
          'approval_required',
        ),
      ),
    );
    await withClock(
      Clock.fixed(now),
      () => orders.complete(
        cart: cart.copyWith(approvedBy: 'e-budi'),
        bill: bill,
        settlement: settlement,
        ctx: ctx,
      ),
    );
    final discount =
        ((await queued('order')).single['discounts'] as List).single as Map;
    expect(discount['source'], 'manual');
    expect(discount['approved_by'], 'e-budi');
    expect(discount['amount'], 2625);
  });

  test('cancelling a held bill sends a newer cancelled snapshot', () async {
    final ctx = await context();
    final cart = Cart(orderId: 'h', startedAt: now, lines: [mie()]);
    await withClock(
      Clock.fixed(now),
      () => orders.hold(cart: cart, bill: price(cart), ctx: ctx),
    );
    final held = (await orders.find('h'))!;
    await expectLater(
      orders.cancelHeld(order: held, ctx: ctx, reason: 'Batal beli'),
      throwsA(isA<PosPermissionException>()),
      reason: 'the cashier has no pos.void in this test',
    );
    await orders.cancelHeld(
      order: held,
      ctx: ctx,
      reason: 'Batal beli',
      approvedBy: 'e-budi',
    );
    final last = (await queued('order')).last;
    expect(last['status'], 'cancelled');
    expect(last['version'], 2);
    expect((last['cancel'] as Map)['cancelled_by'], 'e-budi');
    expect((await orders.find('h'))!.status, 'cancelled');
  });

  test('carts survive a round trip through JSON', () {
    final cart = Cart(
      orderId: 'o',
      startedAt: now,
      orderNumber: 'PST-T1-261106-0009',
      version: 3,
      lines: [
        mie().copyWith(
          manualDiscount: const DiscountSpec.fixed(500),
          note: 'pedas',
        ),
      ],
      customer: const CartCustomer(id: 'c', name: 'Pak Budi', phone: '0812'),
      billDiscount: const DiscountSpec.percent(500),
      voucherCode: 'HEMAT10',
    );
    final back = Cart.fromJson(
      (jsonDecode(jsonEncode(cart.toJson())) as Map).cast<String, dynamic>(),
    );
    expect(back.toJson(), cart.toJson());
  });

  test('customers added on the till are local at once and queued', () async {
    final added = await CustomerService(db).quickAdd(
      staff: cashier,
      storeId: store,
      name: '  Bu Sari ',
      phone: '0812-3456-7890',
    );
    expect(added.name, 'Bu Sari');
    expect(added.phone, '081234567890');
    final row = await db.select(db.localCustomers).getSingle();
    expect(row.id, added.id);
    expect((await queued('customer')).single['employee_id'], 'e-eko');
    expect(
      () => CustomerService(db)
          .quickAdd(staff: cashier, storeId: store, name: 'X', phone: '12ab'),
      throwsArgumentError,
    );
  });

  test('complete and hold refuse already closed orders', () async {
    final ctx = await context();
    final cart = Cart(
      orderId: 'dup',
      startedAt: now,
      lines: [mie(qty: '2')],
    );
    final bill = price(cart);
    final settlement = settle(bill.grandTotal, [cash(10000)]);
    await withClock(
      Clock.fixed(now),
      () => orders.complete(
        cart: cart,
        bill: bill,
        settlement: settlement,
        ctx: ctx,
      ),
    );
    expect((await db.select(db.stockLevels).getSingle()).quantityMilli, 8000);

    await expectLater(
      orders.complete(cart: cart, bill: bill, settlement: settlement, ctx: ctx),
      throwsA(
        isA<PosStateException>().having((e) => e.code, 'code', 'order_closed'),
      ),
    );
    await expectLater(
      orders.hold(cart: cart, bill: bill, ctx: ctx),
      throwsA(
        isA<PosStateException>().having((e) => e.code, 'code', 'order_closed'),
      ),
    );
    expect(
      (await db.select(db.stockLevels).getSingle()).quantityMilli,
      8000,
      reason: 'stock not deducted twice',
    );
    expect(await queued('order'), hasLength(1));
  });

  test(
    'complete upserts missing stock_levels row and checks kasbonEnabled',
    () async {
      final ctx = await context();
      final newItem = CartLine(
        id: 'line-new',
        variantId: 'v-missing',
        productId: 'p-new',
        productName: 'Baru',
        variantName: 'Default',
        sku: 'BARU-1',
        unitCode: 'pcs',
        allowDecimal: false,
        unitPrice: const Money(5000),
        unitCost: const Money(2000),
        isTaxable: true,
        trackStock: true,
        quantity: Qty.parse('2'),
      );
      final cart = Cart(
        orderId: 'missing-stock',
        startedAt: now,
        lines: [newItem],
      );
      final bill = price(cart);
      await withClock(
        Clock.fixed(now),
        () => orders.complete(
          cart: cart,
          bill: bill,
          settlement: settle(bill.grandTotal, [cash(10000)]),
          ctx: ctx,
        ),
      );
      final row = await (db.select(
        db.stockLevels,
      )..where((s) => s.variantId.equals('v-missing'))).getSingle();
      expect(row.quantityMilli, -2000);

      const noKasbonConfig = PosConfig(
        storeId: store,
        storeCode: 'PST',
        storeName: 'CashierA Pusat',
        utcOffsetMinutes: 7 * 60,
        pricing: PricingSettings(taxRateBps: 1100),
        taxName: 'PPN',
        taxEnabled: true,
        discountApprovalBps: 2000,
        kasbonEnabled: false,
        receiptFooter: 'Terima kasih',
        paperMm: 58,
        business: BusinessInfo(name: 'CashierA'),
        paymentOptions: [],
      );
      final noKasbonCtx = SaleContext(
        config: noKasbonConfig,
        deviceCode: 'T1',
        staff: cashier,
        shiftId: ctx.shiftId,
      );
      final kasbonCart = Cart(
        orderId: 'k-disabled',
        startedAt: now,
        lines: [mie(qty: '1')],
        customer: const CartCustomer(id: 'c-1', name: 'Bu Sari'),
      );
      final kasbonBill = price(kasbonCart);
      await expectLater(
        orders.complete(
          cart: kasbonCart,
          bill: kasbonBill,
          settlement: settle(kasbonBill.grandTotal, [
            Tender(
              id: 'pay-k',
              methodId: 'm-kasbon',
              kind: TenderKind.kasbon,
              amount: kasbonBill.grandTotal,
            ),
          ]),
          ctx: noKasbonCtx,
        ),
        throwsA(
          isA<PosStateException>().having(
            (e) => e.code,
            'code',
            'kasbon_disabled',
          ),
        ),
      );
    },
  );

  test('cancelHeld refuses a saved QRIS payment after a reload', () async {
    final ctx = await context();
    final cart = Cart(
      orderId: 'h-paid',
      startedAt: now,
      lines: [mie()],
      gatewayTenders: const [
        Tender(
          id: 'paid-qr',
          methodId: 'm-qd',
          kind: TenderKind.qris,
          amount: Money(1000),
          provider: 'midtrans',
        ),
      ],
    );
    await withClock(
      Clock.fixed(now),
      () => orders.hold(cart: cart, bill: price(cart), ctx: ctx),
    );
    final held = (await orders.find(cart.orderId))!;
    await expectLater(
      orders.cancelHeld(
        order: held,
        ctx: ctx,
        reason: 'cancel',
        approvedBy: 'e-budi',
      ),
      throwsA(
        isA<PosStateException>().having((e) => e.code, 'code', 'gateway_paid'),
      ),
    );
    expect((await orders.find(cart.orderId))!.status, 'held');
  });

  test(
    'cancelHeld validates reason, held status, and printed approval',
    () async {
      final ctx = await context();
      final cart = Cart(orderId: 'h-guard', startedAt: now, lines: [mie()]);
      await withClock(
        Clock.fixed(now),
        () => orders.hold(cart: cart, bill: price(cart), ctx: ctx),
      );
      final held = (await orders.find('h-guard'))!;
      await expectLater(
        orders.cancelHeld(
          order: held,
          ctx: ctx,
          reason: 'ab',
          approvedBy: 'e-budi',
        ),
        throwsA(
          isA<PosStateException>().having(
            (e) => e.code,
            'code',
            'reason_required',
          ),
        ),
      );

      // Simulate a legacy printed held bill and a staff with pos.void only.
      await (db.update(db.localOrders)..where((o) => o.id.equals('h-guard')))
          .write(LocalOrdersCompanion(printedAt: Value(now)));
      final voidOnlyCtx = SaleContext(
        config: config,
        deviceCode: 'T1',
        staff: const StaffMember(
          employeeId: 'e-v',
          fullName: 'V',
          roleCode: 'cashier',
          permissions: {'pos.sell', 'pos.void'},
          pinHash: null,
        ),
        shiftId: ctx.shiftId,
      );
      await expectLater(
        orders.cancelHeld(order: held, ctx: voidOnlyCtx, reason: 'Batal beli'),
        throwsA(
          isA<PosStateException>().having(
            (e) => e.code,
            'code',
            'approval_required',
          ),
        ),
      );

      await orders.cancelHeld(
        order: held,
        ctx: voidOnlyCtx,
        reason: 'Batal beli',
        approvedBy: 'e-budi',
      );
      // Cancelling again with stale snapshot fails with not_held.
      await expectLater(
        orders.cancelHeld(
          order: held,
          ctx: voidOnlyCtx,
          reason: 'Batal lagi',
          approvedBy: 'e-budi',
        ),
        throwsA(
          isA<PosStateException>().having((e) => e.code, 'code', 'not_held'),
        ),
      );
    },
  );

  test(
    'receiptTotals reconciles subtotal after item discounts with grand total',
    () {
      const receipt = ReceiptData(
        headerLines: ['CashierA'],
        orderNumber: 'PST-T1-261106-0001',
        dateText: '06/11/2026 08:30',
        cashierName: 'Eko',
        lines: [
          ReceiptLine(
            name: 'Mie Goreng',
            quantityText: '3 x Rp 3.500',
            amount: Money(10500),
            discounts: [('Promo', Money(3500))],
          ),
          ReceiptLine(
            name: 'Beras',
            quantityText: '1 x Rp 78.000',
            amount: Money(78000),
          ),
        ],
        billDiscounts: [('Diskon tagihan', Money(5000))],
        gross: Money(88500),
        serviceCharge: Money.zero,
        tax: Money.zero,
        taxBase: Money.zero,
        taxInclusive: true,
        taxName: 'PPN',
        taxRateText: '11%',
        rounding: Money.zero,
        grandTotal: Money(80000),
        payments: [],
        footer: 'Terima kasih',
        status: 'completed',
        itemCount: 4,
        paperMm: 58,
      );
      final labels = ReceiptLabels(
        cashier: 'Kasir',
        customer: 'Pelanggan',
        subtotal: 'Subtotal',
        service: 'Layanan',
        taxIncluded: (n, r) => 'Termasuk $n $r',
        taxAdded: (n, r) => '$n $r',
        taxBase: 'DPP',
        rounding: 'Pembulatan',
        total: 'Total',
        change: 'Kembali',
        tendered: 'Tunai',
        kasbonDue: (d) => 'Jatuh tempo $d',
        cancelled: 'BATAL',
        held: 'DITAHAN',
        voided: 'VOID',
        copy: 'SALINAN',
        items: (n) => '$n item',
        pointsEarned: (p) => 'Poin: $p',
      );
      final rows = receiptTotals(receipt, labels);
      expect(rows[0].$1, 'Subtotal');
      expect(rows[0].$2, 'Rp 85.000');
      expect(rows[1].$1, 'Diskon tagihan');
      expect(rows[1].$2, '-Rp 5.000');
      expect(rows[2].$1, 'Total');
      expect(rows[2].$2, 'Rp 80.000');
    },
  );

  test(
    'watch orders filters consistently across local and UTC timestamps',
    () async {
      final ctx = await context();
      final cart = Cart(
        orderId: 'tz-1',
        startedAt: now,
        lines: [mie(qty: '1')],
      );
      final bill = price(cart);
      await withClock(
        Clock.fixed(now),
        () => orders.complete(
          cart: cart,
          bill: bill,
          settlement: settle(bill.grandTotal, [cash(3500)]),
          ctx: ctx,
        ),
      );
      final foundUtc = await orders
          .watch(
            statuses: const {'completed'},
            since: now.subtract(const Duration(minutes: 1)),
          )
          .first;
      final foundLocal = await orders
          .watch(
            statuses: const {'completed'},
            since: now.subtract(const Duration(minutes: 1)).toLocal(),
          )
          .first;
      expect(foundUtc.map((o) => o.id), ['tz-1']);
      expect(foundLocal.map((o) => o.id), ['tz-1']);
    },
  );

  test(
    'rejects forged approvers, closed shifts and invalid payment tenders',
    () async {
      final ctx = await context();
      final overCart = Cart(
        orderId: 'forged-disc',
        startedAt: now,
        lines: [mie()],
        billDiscount: const DiscountSpec.percent(2500),
      );
      final overBill = price(overCart);
      await expectLater(
        orders.complete(
          cart: overCart.copyWith(approvedBy: 'e-unknown'),
          bill: overBill,
          settlement: settle(overBill.grandTotal, [cash(10000)]),
          ctx: ctx,
        ),
        throwsA(isA<PosPermissionException>()),
      );

      final heldCart = Cart(
        orderId: 'forged-cancel',
        startedAt: now,
        lines: [mie()],
      );
      await withClock(
        Clock.fixed(now),
        () => orders.hold(cart: heldCart, bill: price(heldCart), ctx: ctx),
      );
      final heldRow = (await orders.find('forged-cancel'))!;
      await expectLater(
        orders.cancelHeld(
          order: heldRow,
          ctx: ctx,
          reason: 'Batal',
          approvedBy: 'e-unknown',
        ),
        throwsA(isA<PosPermissionException>()),
      );

      // Configured payment options require matching method, reference and
      // gateway provider_ref.
      const strictConfig = PosConfig(
        storeId: store,
        storeCode: 'PST',
        storeName: 'CashierA Pusat',
        utcOffsetMinutes: 7 * 60,
        pricing: PricingSettings(taxRateBps: 1100),
        taxName: 'PPN',
        taxEnabled: true,
        discountApprovalBps: 2000,
        kasbonEnabled: true,
        receiptFooter: 'Terima kasih',
        paperMm: 58,
        business: BusinessInfo(name: 'CashierA'),
        paymentOptions: [
          PaymentOption(
            id: 'm-card',
            code: 'card',
            name: 'Kartu',
            kind: TenderKind.card,
            requiresReference: true,
          ),
          PaymentOption(
            id: 'm-qr',
            code: 'qris',
            name: 'QRIS',
            kind: TenderKind.qris,
            requiresReference: false,
            gateway: 'midtrans',
          ),
        ],
      );
      final strictCtx = SaleContext(
        config: strictConfig,
        deviceCode: 'T1',
        staff: cashier,
        shiftId: ctx.shiftId,
      );
      final payCart = Cart(
        orderId: 'strict-pay',
        startedAt: now,
        lines: [mie(qty: '1')],
      );
      final payBill = price(payCart);
      await expectLater(
        orders.complete(
          cart: payCart,
          bill: payBill,
          settlement: settle(payBill.grandTotal, [
            const Tender(
              id: 't-card',
              methodId: 'm-card',
              kind: TenderKind.card,
              amount: Money(3500),
            ),
          ]),
          ctx: strictCtx,
        ),
        throwsA(
          isA<PosStateException>().having((e) => e.code, 'code', 'not_paid'),
        ),
      );
      await expectLater(
        orders.complete(
          cart: payCart,
          bill: payBill,
          settlement: settle(payBill.grandTotal, [
            const Tender(
              id: 't-qr',
              methodId: 'm-qr',
              kind: TenderKind.qris,
              amount: Money(3500),
              provider: 'midtrans',
            ),
          ]),
          ctx: strictCtx,
        ),
        throwsA(
          isA<PosStateException>().having(
            (e) => e.code,
            'code',
            'gateway_unconfirmed',
          ),
        ),
      );

      // Closing the shift blocks subsequent completions and voids.
      final shift = (await shifts.openShift(store))!;
      await withClock(
        Clock.fixed(now),
        () => shifts.close(
          shift: shift,
          staff: cashier,
          counted: const Money(200000),
          config: config,
        ),
      );
      await expectLater(
        orders.complete(
          cart: payCart,
          bill: payBill,
          settlement: settle(payBill.grandTotal, [cash(3500)]),
          ctx: ctx,
        ),
        throwsA(
          isA<PosStateException>().having(
            (e) => e.code,
            'code',
            'shift_closed',
          ),
        ),
      );
    },
  );
}
