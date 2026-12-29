import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/core/printing/printer_service.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:cashiera/core/printing/receipt_printing.dart';
import 'package:cashiera/core/printing/transport_io.dart';
import 'package:cashiera/features/sell/presentation/receipt_screen.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/till_harness.dart' show FakePrinterTransport;
import '../pos/order_service_test.dart'
    show cash, cashier, config, mie, price, store;

const printer = PrinterSetting(
  name: 'Simulated',
  connection: PrinterConnection.network,
  address: '127.0.0.1',
  autoPrint: true,
  opensCashDrawer: true,
);

class _SlowWriter extends FakePrinterTransport {
  final entered = Completer<void>();
  final unblock = Completer<void>();
  int calls = 0;
  @override
  Future<void> send(PrinterSetting printer, Uint8List bytes) async {
    if (++calls == 1) {
      entered.complete();
      await unblock.future;
      throw const PrinterException('send_failed');
    }
    await super.send(printer, bytes);
  }
}

void main() {
  late AppDatabase db;
  late OrderService orders;
  late FakePrinterTransport fake;
  late ReceiptPrinting receipts;
  late ReceiptLabels labels;
  late File file;

  Future<void> open() async {
    db = AppDatabase(NativeDatabase(file));
    orders = OrderService(db);
    fake = FakePrinterTransport();
    receipts = ReceiptPrinting(
      printers: PrinterService(PrinterRepository(db), fake),
      orders: orders,
      audit: AuditService(db),
    );
    await PrinterRepository(db).save(printer);
  }

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('cashiera-print-');
    addTearDown(() => dir.delete(recursive: true));
    file = File('${dir.path}/test.sqlite');
    await open();
    addTearDown(() => db.close());
    labels = receiptLabels(
      await AppLocalizations.delegate.load(const Locale('en')),
    );
  });
  Future<LocalOrderRow> sell({int paidCash = 10500}) async {
    final shift = await ShiftService(db)
        .open(storeId: store, staff: cashier, openingCash: Money.zero);
    final cart = Cart(
      orderId: 'sale',
      startedAt: DateTime.now(),
      lines: [mie()],
    );
    final bill = price(cart);
    return await orders.complete(
      cart: cart,
      bill: bill,
      ctx: SaleContext(
        config: config,
        deviceCode: 'T1',
        staff: cashier,
        shiftId: shift.id,
      ),
      settlement: settle(bill.grandTotal, [
        if (paidCash > 0) cash(paidCash),
        if (paidCash < 10500)
          Tender(
            id: 'q',
            methodId: 'q',
            kind: TenderKind.qris,
            amount: Money(10500 - paidCash),
            provider: 'demo',
            providerRef: 'test-qr',
          ),
      ]),
    );
  }

  Future<bool> send(
    LocalOrderRow row, {
    bool auto = false,
    bool checked = false,
  }) => receipts.printOrder(
    order: row,
    receipt: ReceiptData.fromOrder(row, config),
    labels: labels,
    staff: cashier,
    storeId: store,
    checkedPaper: checked,
    automaticPrinter: auto ? printer : null,
  );
  Matcher code(String c) =>
      throwsA(isA<PrinterException>().having((e) => e.code, 'reason', c));

  test(
    'loopback TCP captures two paper widths and one isolated drawer pulse',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final data = <List<int>>[];
      final done = Completer<void>();
      server.listen((client) async {
        final bytes = await client.fold<List<int>>(
          [],
          (b, chunk) => b..addAll(chunk),
        );
        data.add(bytes);
        await client.close();
        if (data.length == 3 && !done.isCompleted) done.complete();
      });
      final service = PrinterService(
        PrinterRepository(db),
        DevicePrinterTransport(allowLoopbackForTest: true),
      );
      final target = printer.copyWith(address: '127.0.0.1:${server.port}');
      for (final width in [58, 80]) {
        await service.print(
          ReceiptDocument([
            const PrintDrawer(),
            const PrintRule(),
            for (var i = 0; i < 120; i++) PrintText('Item $i'),
            const PrintText('End of receipt'),
          ]),
          using: target.copyWith(paperMm: width),
        );
      }
      await service.kickDrawer(using: target);
      await done.future.timeout(const Duration(seconds: 5));
      final docs = data
          .where((b) => b.length > 100)
          .map(latin1.decode)
          .toList();
      expect(docs, hasLength(2));
      for (final columns in [32, 48]) {
        expect(
          docs.where(
            (s) =>
                s.contains('-' * columns) && !s.contains('-' * (columns + 1)),
          ),
          hasLength(1),
        );
      }
      for (final doc in docs) {
        expect(doc, contains('Item 119'));
        expect(doc, contains('End of receipt'));
        expect(doc, isNot(contains(String.fromCharCodes([27, 112]))));
      }
      expect(
        data.singleWhere((b) => b.length < 100),
        EscPosEncoder.drawerKick(),
      );
    },
  );

  test(
    'a slow failed writer releases the next job without interleaving',
    () async {
      final writer = _SlowWriter();
      final service = PrinterService(PrinterRepository(db), writer);
      final first = expectLater(service.kickDrawer(), code('send_failed'));
      await writer.entered.future;
      final second = service.print(const ReceiptDocument([PrintText('next')]));
      await Future<void>.delayed(Duration.zero);
      expect(writer.calls, 1);
      writer.unblock.complete();
      await first;
      await second;
      expect(writer.text, contains('next'));
    },
  );

  test(
    'two automatic callbacks spend one drawer and one receipt claim',
    () async {
      final row = await sell(paidCash: 3500);
      expect((await orders.receiptJobs.read(row.id))?.state, 'queued');
      await Future.wait([
        for (var i = 0; i < 2; i++) receipts.saleDrawer(row, printer),
      ]);
      final results = await Future.wait([
        send(row, auto: true),
        send(row, auto: true),
      ]);
      expect(results.where((sent) => sent), hasLength(1));
      expect(fake.sent, hasLength(2));
      expect(fake.sent.first, EscPosEncoder.drawerKick());
      await send(row); // Deliberately reuse the initially unprinted snapshot.
      expect(latin1.decode(fake.sent.last), contains(labels.copy));
      expect(
        fake.sent.where(
          (bytes) => bytes.length == EscPosEncoder.drawerKick().length,
        ),
        hasLength(1),
      );
      expect(await db.select(db.localOrders).get(), hasLength(1));
    },
  );

  test(
    'digital sale and history never pulse, cancelled output stays unprinted',
    () async {
      final row = await sell(paidCash: 0);
      await receipts.saleDrawer(row, printer);
      expect(fake.sent, isEmpty);
      expect(
        await receipts.output(
          order: row,
          staff: cashier,
          storeId: store,
          channel: 'system',
          send: (copy) async => false,
        ),
        isFalse,
      );
      expect((await orders.find(row.id))!.printedAt, isNull);
      await send(row);
      expect(fake.text, isNot(contains(labels.copy)));
      for (final channel in ['system', 'pdf']) {
        expect(
          await receipts.output(
            order: row,
            staff: cashier,
            storeId: store,
            channel: channel,
            send: (copy) async => copy,
          ),
          isTrue,
        );
      }
      final entries = (await db.select(db.syncQueue).get()).where(
        (q) => q.entity == 'audit',
      );
      expect(
        entries.map(
          (q) => ((jsonDecode(q.payload) as Map)['details'] as Map)['channel'],
        ),
        ['system', 'pdf'],
      );
    },
  );

  test(
    'disconnected receipt retries as original and never retries drawer',
    () async {
      final row = await sell();
      fake.fail = const PrinterException('connect_failed');
      await expectLater(
        receipts.saleDrawer(row, printer),
        code('check_drawer'),
      );
      await expectLater(send(row, auto: true), code('connect_failed'));
      final saved = await orders.receiptJobs.read(row.id);
      expect(saved?.state, 'failed');
      expect(saved?.drawer, 'failed');
      fake.fail = null;
      await receipts.saleDrawer(row, printer);
      await send(row);
      expect(fake.sent, hasLength(1));
      expect(fake.text, isNot(contains(labels.copy)));
      expect((await orders.find(row.id))!.orderNumber, row.orderNumber);
    },
  );

  test('restart after dispatch requires a check and a marked copy', () async {
    final row = await sell();
    final jobs = orders.receiptJobs;
    expect(await jobs.claimDrawer(row.id, printer), isTrue);
    await jobs.atomic(
      () =>
          jobs.begin(row.id, automatic: true, printer: printer, checked: false),
    );
    await db.close();
    await open();
    expect((await orders.receiptJobs.read(row.id))?.drawer, 'uncertain');
    await receipts.saleDrawer(row, printer);
    expect(await send(row, auto: true), isFalse);
    await expectLater(send(row), code('check_paper'));
    expect(fake.sent, isEmpty);
    await send(row, checked: true);
    expect(fake.sent, hasLength(1));
    expect(fake.text, contains(labels.copy));
    expect(fake.text, contains(row.orderNumber));
    expect((await orders.receiptJobs.read(row.id))?.state, 'sent');
  });

  test('DevicePrinterTransport blocks SSRF targets, non-printer ports and '
      'oversized payloads', () async {
    final transport = DevicePrinterTransport();
    final small = Uint8List.fromList(const [0x1B, 0x40]);

    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('10.0.0.5'),
      ),
      isTrue,
    );
    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('172.16.0.1'),
      ),
      isTrue,
    );
    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('192.168.1.50'),
      ),
      isTrue,
    );
    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('fd00::1'),
      ),
      isTrue,
    );
    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('127.0.0.1'),
      ),
      isFalse,
    );
    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('169.254.169.254'),
      ),
      isFalse,
    );
    expect(
      DevicePrinterTransport.isAllowedPrinterAddress(
        InternetAddress('8.8.8.8'),
      ),
      isFalse,
    );

    for (final addr in const [
      '127.0.0.1:9100',
      '169.254.169.254:9100',
      '8.8.8.8:9100',
      '192.168.1.50:22',
    ]) {
      await expectLater(
        transport.send(printer.copyWith(address: addr), small),
        code('invalid_address'),
        reason: addr,
      );
    }

    await expectLater(
      transport.send(
        printer.copyWith(address: '192.168.1.50:9100'),
        Uint8List(DevicePrinterTransport.maxPayloadBytes + 1),
      ),
      code('send_failed'),
    );
  });
}
