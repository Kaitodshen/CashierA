import 'dart:convert';

import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:drift/drift.dart';

typedef ReceiptJob = ({String state, String drawer, int attempts});

/// Persist claims before I/O, and commit the result afterwards. No network
/// or platform dialog is ever awaited inside a database transaction.
class ReceiptJobs {
  new(this._db);
  final AppDatabase _db;

  static bool tookCash(LocalOrderRow row) =>
      row.status == 'completed' &&
      ((jsonDecode(row.payloadJson) as Map)['payments'] as List? ?? const [])
          .any(
            (p) =>
                (p as Map)['method_type'] == 'cash' &&
                p['status'] == 'paid' &&
                (p['amount'] as num) > 0,
          );

  /// Part of the transaction that records the sale and deducts stock.
  Future<void> schedule(LocalOrderRow row) async {
    final p =
        await (_db.select(_db.localPrinters)
              ..where((p) => p.id.equals(PrinterRepository.receiptId)))
            .getSingleOrNull();
    final auto = p?.autoPrint ?? false;
    final drawer = p != null && p.opensCashDrawer && tookCash(row);
    await _db.customStatement(
      '''
      INSERT INTO receipt_jobs(order_id,state,drawer,automatic,destination)
      VALUES(?,?,?,?,?)
    ''',
      [
        row.id,
        if (auto) 'queued' else 'manual',
        if (drawer) 'queued' else 'none',
        if (auto) 1 else 0,
        if (p == null) null else '${p.connection}:${p.address}',
      ],
    );
  }

  Selectable<ReceiptJob> _query(String id) => _db
      .customSelect(
        'SELECT state,drawer,attempts FROM receipt_jobs WHERE order_id=?',
        variables: [Variable(id)],
        readsFrom: {_db.localOrders},
      )
      .map(
        (r) => (
          state: r.read<String>('state'),
          drawer: r.read<String>('drawer'),
          attempts: r.read<int>('attempts'),
        ),
      );

  Future<ReceiptJob?> read(String id) => _query(id).getSingleOrNull();
  Stream<ReceiptJob?> watch(String id) => _query(id).watchSingleOrNull();
  Future<T> atomic<T>(Future<T> Function() fn) => _db.transaction(fn);

  Future<int> _update(String sql, List<Variable<Object>> args) =>
      _db.customUpdate(sql, variables: args, updates: {_db.localOrders});

  /// A manual retry cannot enter here. Spend the claim even when the
  /// destination changed or a connection failed before any bytes went out.
  Future<bool> claimDrawer(String id, PrinterSetting printer) async {
    final destination = '${printer.connection.code}:${printer.address}';
    final changed = await _update(
      '''
      UPDATE receipt_jobs SET drawer='sending'
      WHERE order_id=? AND drawer='queued' AND destination=?
        AND EXISTS (SELECT 1 FROM local_orders
          WHERE id=receipt_jobs.order_id AND status='completed' AND printed_at IS NULL)
    ''',
      [Variable(id), Variable(destination)],
    );
    return changed == 1;
  }

  Future<void> finishDrawer(String id, String result) async {
    await _update(
      "UPDATE receipt_jobs SET drawer=? WHERE order_id=? AND drawer='sending'",
      [Variable(result), Variable(id)],
    );
  }

  /// Called in a transaction with the fresh order check. A row can be
  /// absent for a sale recorded before the upgrade.
  Future<String?> begin(
    String id, {
    required bool automatic,
    required bool checked,
    PrinterSetting? printer,
  }) async {
    if (!automatic) {
      await _db.customStatement(
        '''
        INSERT OR IGNORE INTO receipt_jobs(order_id,state,drawer)
        VALUES(?,'manual','none')
      ''',
        [id],
      );
    }
    final old = await read(id);
    if (old == null || (automatic && old.state != 'queued')) return null;
    if (old.state == 'sending') throw const PrinterException('busy');
    if (old.state == 'uncertain' && !checked) {
      throw const PrinterException('check_paper');
    }
    final changed = await _update(
      '''
      UPDATE receipt_jobs SET state='sending', attempts=attempts+1, automatic=0
      WHERE order_id=? AND state=? AND (?=0 OR (automatic=1 AND destination=?))
    ''',
      [
        Variable(id),
        Variable(old.state),
        Variable(automatic ? 1 : 0),
        Variable(
          printer == null
              ? ''
              : '${printer.connection.code}:${printer.address}',
        ),
      ],
    );
    return changed == 1 ? old.state : null;
  }

  Future<void> finish(String id, String result) async {
    await _update(
      "UPDATE receipt_jobs SET state=? WHERE order_id=? AND state='sending'",
      [Variable(result), Variable(id)],
    );
  }
}
