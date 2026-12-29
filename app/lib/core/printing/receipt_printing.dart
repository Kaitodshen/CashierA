import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/core/printing/printer_service.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:cashiera/core/printing/receipt_jobs.dart';
import 'package:cashiera/core/printing/slips.dart';

/// One durable claim across thermal, system print and PDF sharing.
class ReceiptPrinting {
  new({required this._printers, required this._orders, required this._audit});

  final PrinterService _printers;
  final OrderService _orders;
  final AuditService _audit;

  static bool tookCash(LocalOrderRow order) => ReceiptJobs.tookCash(order);

  /// A failed or interrupted drawer pulse must never be retried by a print.
  Future<void> saleDrawer(LocalOrderRow order, PrinterSetting printer) async {
    if (!printer.opensCashDrawer || !tookCash(order)) return;
    final jobs = _orders.receiptJobs;
    if (!await jobs.claimDrawer(order.id, printer)) return;
    try {
      await _printers.kickDrawer(using: printer);
    } on Object catch (e) {
      await jobs.finishDrawer(
        order.id,
        e is PrinterException && e.beforeDispatch ? 'failed' : 'uncertain',
      );
      throw const PrinterException('check_drawer');
    }
    await jobs.finishDrawer(order.id, 'sent');
  }

  /// [send] returns false when a platform dialog was cancelled.
  Future<bool> output({
    required LocalOrderRow order,
    required StaffMember staff,
    required String storeId,
    required String channel,
    required Future<bool> Function(bool copy) send,
    PrinterSetting? automaticPrinter,
    bool checkedPaper = false,
  }) async {
    final jobs = _orders.receiptJobs;
    final id = order.id;
    final claim = await jobs.atomic(() async {
      final fresh = await _orders.find(id);
      if (fresh == null ||
          fresh.status != order.status ||
          fresh.orderNumber != order.orderNumber) {
        throw const PosStateException('order_closed');
      }
      if (fresh.status != 'completed') return (old: 'skip', copy: false);
      if (automaticPrinter != null && fresh.printedAt != null) return null;
      final old = await jobs.begin(
        id,
        automatic: automaticPrinter != null,
        printer: automaticPrinter,
        checked: checkedPaper,
      );
      if (old == null) return null;
      return (
        old: old,
        copy: fresh.printedAt != null || old == 'uncertain' || old == 'sent',
      );
    });
    if (claim == null) return false;
    if (claim.old == 'skip') return await send(false);

    Future<void> record(String state) => jobs.atomic(() async {
      if (state == 'sent') await _orders.markPrinted(id);
      if (claim.copy && (state == 'sent' || state == 'uncertain')) {
        await _audit.log(
          storeId: storeId,
          action: AuditService.receiptReprinted,
          actor: staff,
          entityType: 'order',
          entityId: id,
          details: {
            'order_number': order.orderNumber,
            'channel': channel,
            'dispatch': state,
          },
        );
      }
      await jobs.finish(id, state);
    });

    bool sent;
    try {
      sent = await send(claim.copy);
    } on Object catch (e) {
      if (e is PrinterException && e.beforeDispatch) {
        await jobs.finish(id, claim.copy ? claim.old : 'failed');
      } else {
        await record('uncertain');
      }
      rethrow;
    }
    if (!sent) {
      await jobs.finish(id, claim.old);
      return false;
    }
    await record('sent');
    return true;
  }

  Future<bool> printOrder({
    required LocalOrderRow order,
    required ReceiptData receipt,
    required ReceiptLabels labels,
    required StaffMember staff,
    required String storeId,
    PrinterSetting? automaticPrinter,
    bool checkedPaper = false,
  }) => output(
    order: order,
    staff: staff,
    storeId: storeId,
    channel: 'thermal',
    automaticPrinter: automaticPrinter,
    checkedPaper: checkedPaper,
    send: (copy) async {
      await _printers.print(
        receiptDocument(receipt, labels, copy: copy),
        using: automaticPrinter,
      );
      return true;
    },
  );
}
