import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/features/sell/presentation/receipt_screen.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/pos_preview/register.dart';
import 'core/pos/order_service_test.dart' show cashier, config, mie, price;

void main() {
  const qr = PaymentOption(
    id: 'q',
    code: 'qris_dynamic',
    name: 'QRIS',
    kind: TenderKind.qris,
    requiresReference: false,
    gateway: 'demo',
  );
  const edc = PaymentOption(
    id: 'd',
    code: 'debit_card',
    name: 'BCA EDC',
    kind: TenderKind.card,
    requiresReference: true,
    gateway: 'demo',
  );
  const cash = PaymentOption(
    id: 'c',
    code: 'cash',
    name: 'Cash',
    kind: TenderKind.cash,
    requiresReference: false,
  );
  final cart = Cart(
    orderId: 'test-order',
    startedAt: DateTime.utc(2026),
    lines: [mie()],
  );
  final bill = price(cart);
  final total = bill.grandTotal.rupiah;
  late AppDatabase db;
  late PracticeRegister till;
  late SaleContext ctx;
  late AppLocalizations l10n;
  Future<void> restart() async {
    till = PracticeRegister(db);
    await till.restore();
  }

  Future<void> start(
    PaymentOption method, {
    int? amount,
    PrinterCondition condition = PrinterCondition.ready,
  }) => till.request(
    cart: cart,
    bill: bill,
    ctx: ctx,
    method: method,
    amount: amount ?? total,
    printer: condition,
  );
  Future<void> respond(Outcome outcome) =>
      till.receive(outcome, till.current!.pending!.id);
  Future<void> printJob(PrinterCondition condition, {bool checked = false}) =>
      till.printReceipt(
        config,
        receiptLabels(l10n),
        staff: cashier,
        condition: condition,
        checkedPaper: checked,
      );
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    await PrinterRepository(db).save(
      const PrinterSetting(
        name: 'Practice',
        connection: PrinterConnection.network,
        address: '192.0.2.10:9100',
        autoPrint: true,
        opensCashDrawer: true,
      ),
    );
    final shift = await ShiftService(db)
        .open(storeId: config.storeId, staff: cashier, openingCash: Money.zero);
    ctx = SaleContext(
      config: config,
      deviceCode: 'T1',
      staff: cashier,
      shiftId: shift.id,
    );
    await db
        .into(db.stockLevels)
        .insert(
          StockLevelsCompanion.insert(
            variantId: 'v-mie',
            quantityMilli: 10000,
            updatedAt: DateTime.utc(2026),
          ),
        );
    await restart();
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });
  tearDown(() => db.close());

  for (final event in [
    Outcome.offline,
    Outcome.screenshot,
    Outcome.wrongBill,
    Outcome.wrongAmount,
  ]) {
    test('${event.name} holds the bill across a restart', () async {
      await start(qr);
      final id = till.current!.pending!.id;
      await respond(event);
      await restart();
      expect(till.current!.pending!.id, id);
      expect(till.current!.payments, isEmpty);
      await expectLater(start(cash), throwsStateError);
      await expectLater(till.finish(bill, ctx), throwsStateError);
      await expectLater(till.leave(), throwsStateError);
      expect(
        (await db.select(db.stockLevels).getSingle()).quantityMilli,
        10000,
      );
    });
  }
  for (final event in [Outcome.cancelled, Outcome.expired, Outcome.declined]) {
    test('${event.name} unlocks payment but ignores a stale result', () async {
      await start(qr);
      final old = till.current!.pending!.id;
      await respond(event);
      await start(edc);
      await till.receive(Outcome.approved, old);
      expect(till.current!.pending!.kind, TenderKind.card);
      expect(till.current!.payments, isEmpty);
      await respond(Outcome.approved);
      await till.finish(bill, ctx);
      expect(till.current!.drawer, isFalse);
    });
  }
  for (final event in [Outcome.duplicate, Outcome.paidDuringCancel]) {
    test('${event.name} applies one sale even after interruption', () async {
      await start(qr);
      await respond(event);
      await restart();
      expect(till.current!.payments, hasLength(1));
      expect(till.current!.completed, isFalse);
      await till.finish(bill, ctx);
      await restart();
      await till.finish(bill, ctx);
      expect(till.current!.completed, isTrue);
      expect(till.current!.drawer, isFalse);
      expect((await db.select(db.stockLevels).getSingle()).quantityMilli, 7000);
      expect((await db.select(db.localOrders).getSingle()).status, 'completed');
    });
  }
  test(
    'split, cash change, failed prints and retry stay on one receipt',
    () async {
      await start(qr, amount: total - 1000);
      await respond(Outcome.approved);
      await restart();
      await expectLater(start(edc, amount: 1001), throwsStateError);
      await expectLater(till.leave(), throwsStateError);
      await start(cash, amount: 5000);
      await till.finish(bill, ctx);
      expect(till.current!.balance.changeTotal.rupiah, 4000);
      final number = till.current!.cart.orderNumber;
      for (final fault in [
        PrinterCondition.noPaper,
        PrinterCondition.unplugged,
        PrinterCondition.powerOff,
        PrinterCondition.coverOpen,
      ]) {
        await printJob(fault);
        await restart();
        expect(till.current!.printState, PrintState.failed);
        expect(till.current!.completed, isTrue);
      }
      await printJob(PrinterCondition.ready);
      await printJob(PrinterCondition.ready);
      expect(
        till.current!.events.where((e) => e.contains('drawer')),
        hasLength(1),
      );
      expect(till.current!.bytes, greaterThan(0));
      expect(till.current!.copies, 0);
      expect((await db.select(db.localOrders).getSingle()).orderNumber, number);
      expect((await db.select(db.stockLevels).getSingle()).quantityMilli, 7000);
    },
  );
  test('uncertain print requires paper check and marks the copy', () async {
    await start(cash);
    await till.finish(bill, ctx);
    await printJob(PrinterCondition.uncertain);
    await restart();
    await expectLater(printJob(PrinterCondition.ready), throwsStateError);
    await printJob(PrinterCondition.ready, checked: true);
    expect(till.current!.copies, 1);
    final audit = (await db.select(db.syncQueue).get()).where(
      (q) => q.entity == 'audit',
    );
    expect(audit.single.payload, contains('receipt.reprinted'));
    await till.leave();
    await restart();
    expect(till.current, isNull);
    expect((await db.select(db.localOrders).getSingle()).printedAt, isNotNull);
  });
  test(
    'a paper check resolves an uncertain receipt without resending',
    () async {
      await start(cash, condition: PrinterCondition.drawerUnknown);
      await till.finish(bill, ctx);
      expect(till.current!.drawerState, 'uncertain');
      await printJob(PrinterCondition.uncertain);
      await restart();
      await till.paperFound();
      await printJob(PrinterCondition.ready);
      final saved = await OrderService(db).receiptJobs.read(cart.orderId);
      expect(saved?.drawer, 'uncertain');
      expect(saved?.state, 'sent');
      expect(saved?.attempts, 1);
      expect(till.current!.copies, 0);
      expect(
        till.current!.events.where((e) => e.contains('drawer')),
        hasLength(1),
      );
    },
  );
}
