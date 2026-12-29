import 'dart:convert';
import 'dart:typed_data';

import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/core/printing/printer_service.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:cashiera/core/printing/receipt_printing.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:uuid/uuid.dart';

/// Deliberately isolated from PaymentGateway and the native device transport.
/// An event here is a test input, never a provider credential or a real QR.
enum Outcome {
  approved,
  duplicate,
  screenshot,
  offline,
  wrongAmount,
  wrongBill,
  declined,
  expired,
  cancelled,
  paidDuringCancel,
}

enum PrinterCondition {
  ready,
  unplugged,
  noPaper,
  coverOpen,
  powerOff,
  uncertain,
  drawerUnknown,
}

/// No connection is made. Simulated faults are injected at the byte boundary
/// so the normal receipt, copy, audit and recovery paths run in the browser.
class _PracticeWriter implements PrinterTransport {
  new(this.condition);
  final PrinterCondition condition;
  int bytes = 0;
  @override
  bool get canDiscover => false;
  @override
  Future<List<DiscoveredPrinter>> discover({
    Duration timeout = const Duration(seconds: 6),
  }) async => [];
  @override
  Future<void> send(PrinterSetting printer, Uint8List data) async {
    final pulse = data.length == EscPosEncoder.drawerKick().length;
    if (condition == PrinterCondition.unplugged ||
        condition == PrinterCondition.powerOff) {
      throw const PrinterException('connect_failed');
    }
    if (!pulse && condition == PrinterCondition.noPaper) {
      throw const PrinterException('paper_out');
    }
    if (!pulse && condition == PrinterCondition.coverOpen) {
      throw const PrinterException('cover_open');
    }
    bytes = data.length;
    if (pulse
        ? condition == PrinterCondition.drawerUnknown
        : condition == PrinterCondition.uncertain) {
      throw const PrinterException('send_failed');
    }
  }
}

enum PrintState { queued, failed, unsure, sent }

typedef Details = Map<String, dynamic>;

class PracticeBill {
  new(this.cart, this.total, this.shift);

  factory read(Details data) {
    final bill =
        PracticeBill(
            Cart.fromJson(data['cart'] as Details),
            Money(data['total'] as int),
            data['shift'] as String,
          )
          ..pending = data['pending'] == null
              ? null
              : tenderFromJson(data['pending'] as Details)
          ..payments.addAll(
            (data['payments'] as List).cast<Details>().map(tenderFromJson),
          )
          ..events.addAll((data['events'] as List).cast<String>())
          ..completed = data['completed'] as bool
          ..printState = PrintState.values.byName(data['print'] as String)
          ..printer = PrinterCondition.values.byName(data['printer'] as String)
          ..copies = data['copies'] as int
          ..bytes = data['bytes'] as int
          ..drawerState = data['drawerState'] as String? ?? 'none'
          ..drawer = data['drawer'] as bool;
    return bill;
  }

  final Cart cart;
  final Money total;
  final String shift;
  final payments = <Tender>[];
  final events = <String>[];
  Tender? pending;
  bool completed = false;
  bool drawer = false;
  String drawerState = 'none';
  int copies = 0;
  int bytes = 0;
  PrintState printState = PrintState.queued;
  PrinterCondition printer = PrinterCondition.ready;

  Settlement get balance => settle(total, payments);
  bool get canEdit => pending == null && payments.isEmpty && !completed;

  Details toJson() => {
    'cart': cart.toJson(),
    'total': total.rupiah,
    'shift': shift,
    'payments': payments.map(tenderToJson).toList(),
    'pending': pending == null ? null : tenderToJson(pending!),
    'completed': completed,
    'print': printState.name,
    'printer': printer.name,
    'copies': copies,
    'bytes': bytes,
    'drawer': drawer,
    'drawerState': drawerState,
    'events': events,
  };

  void start(PaymentOption method, int amount) {
    if (pending != null || completed || balance.isComplete) {
      throw StateError('Check the original payment first.');
    }
    final cash = method.kind == TenderKind.cash;
    if (!cash &&
        (method.gateway != 'demo' ||
            !{TenderKind.qris, TenderKind.card}.contains(method.kind))) {
      throw StateError('Only test methods are available.');
    }
    if (amount <= 0 || (!cash && amount > balance.remaining.rupiah)) {
      throw StateError('Check the payment amount.');
    }
    final id = const Uuid().v7();
    final payment = Tender(
      id: id,
      methodId: method.id,
      kind: method.kind,
      amount: Money(amount),
      provider: cash ? null : 'demo',
      providerRef: cash ? null : 'TEST-$id',
      reference: cash ? null : 'DEMO-${id.substring(id.length - 8)}',
    );
    if (cash) {
      payments.add(payment);
      events.add('Cash counted · ${payment.amount.format()}');
    } else {
      pending = payment;
      events.add('${method.name} requested · ${payment.amount.format()}');
    }
  }

  void receive(Outcome event, String attempt) {
    final request = pending;
    if (completed || request == null || request.id != attempt) return;
    switch (event) {
      case Outcome.screenshot:
        events.add('Customer screenshot ignored · waiting for provider');
      case Outcome.offline:
        events.add(
          'Connection lost · check this payment before collecting again',
        );
      case Outcome.declined:
      case Outcome.expired:
      case Outcome.cancelled:
        events.add('Provider confirmed unpaid · ${event.name}');
        pending = null;
      case Outcome.wrongAmount:
      case Outcome.wrongBill:
      case Outcome.approved:
      case Outcome.duplicate:
      case Outcome.paidDuringCancel:
        final billId = event == Outcome.wrongBill ? 'other' : cart.orderId;
        final amount =
            request.amount.rupiah + (event == Outcome.wrongAmount ? 1 : 0);
        _confirm(request, billId, amount);
        if (event == Outcome.duplicate) _confirm(request, billId, amount);
        if (event == Outcome.paidDuringCancel) {
          events.add('Payment won the cancellation race');
        }
    }
  }

  void _confirm(Tender request, String order, int amount) {
    if (payments.any((t) => t.id == request.id)) {
      events.add('Duplicate ignored · no additional charge');
      return;
    }
    if (pending?.id != request.id ||
        order != cart.orderId ||
        amount != request.amount.rupiah ||
        amount > balance.remaining.rupiah) {
      events.add(
        'Mismatch blocked · '
        '${order != cart.orderId ? 'wrong bill' : 'wrong amount'}',
      );
      return;
    }
    payments.add(request);
    pending = null;
    events.add('Test approval · ${request.amount.format()}');
  }
}

/// A single till owns one checkout at a time. Persist the verified amounts
/// before completing, so a restart never requires another payment.
class PracticeRegister {
  new(this.db);
  final AppDatabase db;
  PracticeBill? current;
  bool _working = false;

  ReceiptPrinting _printing(_PracticeWriter writer) => ReceiptPrinting(
    printers: PrinterService(PrinterRepository(db), writer),
    orders: OrderService(db),
    audit: AuditService(db),
  );

  Future<void> restore() async {
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS practice_checkout '
      '(id INTEGER PRIMARY KEY CHECK (id=1), data TEXT NOT NULL)',
    );
    final row = await db
        .customSelect('SELECT data FROM practice_checkout')
        .getSingleOrNull();
    current = row == null
        ? null
        : PracticeBill.read(jsonDecode(row.read<String>('data')) as Details);
    // A practice bill parked by the older build may have an uncertain
    // receipt but no native job yet. Preserve its copy-only restriction.
    if (current?.printState == PrintState.unsure) {
      await db.customStatement(
        'INSERT OR IGNORE INTO receipt_jobs(order_id,state,drawer) '
        "VALUES(?,'uncertain','none')",
        [current!.cart.orderId],
      );
    }
  }

  Future<void> _write(
    Future<PracticeBill?> Function(PracticeBill? previous) change,
  ) async {
    if (_working) throw StateError('Checkout is already saving.');
    _working = true;
    try {
      final next = await db.transaction(() async {
        final previous = current == null
            ? null
            : PracticeBill.read(current!.toJson());
        final value = await change(previous);
        if (value == null) {
          await db.customStatement('DELETE FROM practice_checkout');
        } else {
          await db.customStatement(
            'INSERT OR REPLACE INTO practice_checkout VALUES (1, ?)',
            [jsonEncode(value.toJson())],
          );
        }
        return value;
      });
      current = next;
    } finally {
      _working = false;
    }
  }

  Future<void> request({
    required Cart cart,
    required Bill bill,
    required SaleContext ctx,
    required PaymentOption method,
    required int amount,
    required PrinterCondition printer,
  }) => _write((previous) async {
    if (ctx.shiftId == null) throw StateError('Open a shift first.');
    if (previous != null &&
        (previous.cart.orderId != cart.orderId ||
            previous.total != bill.grandTotal ||
            previous.shift != ctx.shiftId)) {
      throw StateError(
        'The original bill or shift changed. Review the saved checkout.',
      );
    }
    final saved =
        previous ??
        PracticeBill(
          await OrderService(db).hold(cart: cart, bill: bill, ctx: ctx),
          bill.grandTotal,
          ctx.shiftId!,
        );
    return saved
      ..printer = printer
      ..start(method, amount);
  });

  Future<void> receive(Outcome outcome, String id) =>
      _write((value) async => value?..receive(outcome, id));

  Future<void> finish(Bill bill, SaleContext ctx) => _write((value) async {
    if (value == null || value.completed) return value;
    if (value.pending != null ||
        !value.balance.isComplete ||
        bill.grandTotal != value.total ||
        ctx.shiftId != value.shift) {
      throw StateError(
        'Keep the bill on hold until the full amount is verified.',
      );
    }
    final orders = OrderService(db);
    final order = await orders.complete(
      cart: value.cart,
      bill: bill,
      ctx: ctx,
      settlement: value.balance,
    );
    value
      ..completed = true
      ..drawer = ReceiptPrinting.tookCash(order)
      ..events.add('Sale ${order.orderNumber} saved once');
    if (value.drawer) {
      final printer = await PrinterRepository(db).current();
      if (printer != null && printer.opensCashDrawer) {
        try {
          await _printing(_PracticeWriter(value.printer))
              .saleDrawer(order, printer);
        } on PrinterException {
          // The drawer result is persisted independently of the receipt.
        }
        value.drawerState = (await orders.receiptJobs.read(order.id))!.drawer;
        value.events.add('Cash drawer · one request · ${value.drawerState}');
      }
    }
    return value;
  });

  /// Run the normal receipt encoder but never send bytes outside the demo.
  /// Retry only the job, never the sale or drawer command.
  Future<void> printReceipt(
    PosConfig config,
    ReceiptLabels labels, {
    required StaffMember staff,
    required PrinterCondition condition,
    bool checkedPaper = false,
  }) => _write((value) async {
    if (value == null ||
        !value.completed ||
        value.printState == PrintState.sent) {
      return value;
    }
    final copy = value.printState == PrintState.unsure;
    if (copy && !checkedPaper) {
      throw StateError('Check the paper before printing a copy.');
    }
    final orders = OrderService(db);
    final row = await orders.find(value.cart.orderId);
    if (row == null || row.status != 'completed') {
      throw StateError('Check the sale first.');
    }
    value.printer = condition;
    final writer = _PracticeWriter(condition);
    try {
      await _printing(writer).printOrder(
        order: row,
        receipt: ReceiptData.fromOrder(row, config),
        labels: labels,
        staff: staff,
        storeId: config.storeId,
        checkedPaper: checkedPaper,
      );
      value.bytes = writer.bytes;
      if (copy) value.copies++;
      value
        ..printState = PrintState.sent
        ..events.add('${copy ? 'Copy' : 'Receipt'} sent to simulated printer');
    } on PrinterException catch (e) {
      if (e.beforeDispatch) {
        if (!copy) value.printState = PrintState.failed;
        value.events.add(switch (condition) {
          PrinterCondition.coverOpen => 'Cover open',
          PrinterCondition.noPaper => 'Out of paper',
          PrinterCondition.powerOff => 'Printer powered off',
          PrinterCondition.unplugged => 'Ethernet disconnected',
          _ => 'Check receipt printer settings',
        });
      } else {
        if (copy && writer.bytes > 0) value.copies++;
        value
          ..printState = PrintState.unsure
          ..events.add('Output uncertain · check the paper');
      }
    }
    return value;
  });

  Future<void> paperFound() => _write((value) async {
    if (value == null ||
        !value.completed ||
        value.printState != PrintState.unsure) {
      throw StateError('No uncertain receipt to check.');
    }
    final orders = OrderService(db);
    await orders.confirmReceiptFound(value.cart.orderId);
    value
      ..printState = PrintState.sent
      ..events.add('Cashier found the receipt · no second print');
    return value;
  });

  Future<void> leave() => _write((bill) async {
    if (bill != null && !bill.completed && !bill.canEdit) {
      throw StateError('Resolve this payment before leaving.');
    }
    return null;
  });
}
