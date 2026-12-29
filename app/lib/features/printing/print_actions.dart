import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/pos/receipt.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:cashiera/core/printing/receipt_printing.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:printing/printing.dart';

String printerErrorText(AppLocalizations l10n, PrinterException e) =>
    switch (e.code) {
      'not_configured' => l10n.printNotConfigured,
      'unsupported' => l10n.printUnsupported,
      'connect_failed' => l10n.printConnectFailed,
      'send_failed' || 'check_paper' => l10n.printCheckPaper,
      'check_drawer' => l10n.drawerCheck,
      'busy' => l10n.printBusy,
      'invalid_address' => l10n.printInvalidAddress,
      'no_drawer' => l10n.drawerNotSet,
      _ => l10n.printFailed(kDebugMode ? '$e' : e.code),
    };

String refundProblemText(AppLocalizations l10n, RefundProblem p) => switch (p) {
  RefundProblem.empty => l10n.refundNothing,
  RefundProblem.quantity => l10n.refundQuantity,
  RefundProblem.exceedsPaid => l10n.refundExceedsPaid,
  RefundProblem.zero => l10n.refundZero,
};

/// Cashier-facing text for anything the till services throw.
String posErrorText(AppLocalizations l10n, Object e) => switch (e) {
  PosStateException(:final code) => switch (code) {
    'print_busy' => l10n.printBusy,
    'shift_required' => l10n.payShiftRequired,
    'not_paid' => l10n.payNotPaid,
    'kasbon_requires_customer' => l10n.payKasbonCustomer,
    'approval_required' => l10n.sellNeedsApproval,
    'gateway_paid' => l10n.sellClearPaidQris,
    'gateway_unconfirmed' => l10n.qrisUnconfirmed,
    'refund_method_limit' => l10n.refundMethodLimit,
    'independent_approval' => l10n.independentApproval,
    'shift_note_required' => l10n.closeNoteRequired,
    'split_pending' => l10n.shiftUnfinishedSplit,
    'order_closed' => l10n.posErrOrderClosed,
    'not_held' => l10n.posErrNotHeld,
    'kasbon_disabled' => l10n.posErrKasbonDisabled,
    'shift_closed' => l10n.posErrShiftClosed,
    'reason_required' => l10n.reasonShort,
    'not_completed' => l10n.posErrNotCompleted,
    'void_after_refund' => l10n.posErrVoidAfterRefund,
    'refund_method' => l10n.posErrRefundMethod,
    'void_with_kasbon_payments' => l10n.posErrVoidKasbonPaid,
    'points' => l10n.posErrPoints,
    'table_occupied' => l10n.posErrTableOccupied,
    'table_has_open_order' => l10n.posErrTableHasBill,
    _ => l10n.sellEmpty,
  },
  PosPermissionException(:final permission) => l10n.posErrPermission(
    permission,
  ),
  DrawerShortException(:final available) => l10n.shiftDrawerShort(
    available.format(),
  ),
  RefundRejected(:final problem) => refundProblemText(l10n, problem),
  PrinterException() => printerErrorText(l10n, e),
  _ => _unknownPosError(l10n, e),
};

String _unknownPosError(AppLocalizations l10n, Object e) {
  if (kDebugMode) {
    debugPrint('posErrorText unexpected error: $e');
    return l10n.commonError('$e');
  }
  return l10n.commonError('unexpected_error');
}

/// Sends [doc] to the receipt printer. Shows what went wrong and returns
/// false when it did not print; never throws.
Future<bool> printSlip(
  BuildContext context,
  WidgetRef ref,
  ReceiptDocument doc,
) async {
  try {
    await ref.read(printerServiceProvider).print(doc);
    return true;
  } on PrinterException catch (e) {
    if (context.mounted) {
      AppToast.error(context, printerErrorText(context.l10n, e));
    }
    return false;
  }
}

/// Opens the drawer when the printer drives one. Silent when there is no
/// printer or it has no drawer; shows other errors.
Future<void> openDrawerIfAny(BuildContext context, WidgetRef ref) async {
  final printerService = ref.read(printerServiceProvider);
  final printer = await ref.read(printerRepositoryProvider).current();
  if (printer == null || !printer.opensCashDrawer) return;
  try {
    await printerService.kickDrawer(using: printer);
  } on PrinterException catch (e) {
    if (context.mounted) {
      AppToast.error(context, printerErrorText(context.l10n, e));
    }
  }
}

/// Receipt history, system printing and sharing all use the same claim.
Future<void> printReceipt(
  BuildContext context,
  WidgetRef ref,
  LocalOrderRow order, {
  required ReceiptLabels labels,
  bool share = false,
  bool automatic = false,
}) async {
  final l10n = context.l10n;
  final ctx = ref.read(saleContextProvider);
  if (ctx == null) return;
  final orders = ref.read(orderServiceProvider);
  final printers = ref.read(printerServiceProvider);
  final printing = ReceiptPrinting(
    printers: printers,
    orders: orders,
    audit: ref.read(auditServiceProvider),
  );
  final sync = ref.read(syncSchedulerProvider.notifier);
  try {
    final printer = await printers.current();
    if (automatic) {
      if (printer == null) return;
      try {
        await printing.saleDrawer(order, printer);
      } on PrinterException {
        if (context.mounted) AppToast.error(context, l10n.drawerCheck);
      }
      if (!printer.autoPrint) return;
    }
    var checked = false;
    if (!automatic &&
        (await orders.receiptJobs.read(order.id))?.state == 'uncertain') {
      if (!context.mounted) return;
      checked =
          await showDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: Text(l10n.receiptReprint),
              content: Text(l10n.printCheckPaper),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: Text(l10n.commonCancel),
                ),
                FilledButton(
                  key: const Key('receipt-checked-copy'),
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(l10n.printCheckedCopy),
                ),
              ],
            ),
          ) ??
          false;
      if (!checked) return;
    }
    final receipt = ReceiptData.fromOrder(order, ctx.config);
    if (share || printer == null) {
      await printing.output(
        order: order,
        staff: ctx.staff,
        storeId: ctx.config.storeId,
        channel: share ? 'pdf' : 'system',
        checkedPaper: checked,
        send: (copy) async {
          final bytes = await buildReceiptPdf(receipt, labels, copy: copy);
          if (share) {
            return await Printing.sharePdf(
              bytes: bytes,
              filename: '${receipt.orderNumber}.pdf',
            );
          }
          return await Printing.layoutPdf(
            name: receipt.orderNumber,
            onLayout: (_) async => bytes,
          );
        },
      );
      return;
    }
    final sent = await printing.printOrder(
      order: order,
      receipt: receipt,
      labels: labels,
      staff: ctx.staff,
      storeId: ctx.config.storeId,
      checkedPaper: checked,
      automaticPrinter: automatic ? printer : null,
    );
    if (sent && context.mounted) AppToast.success(context, l10n.receiptPrinted);
  } on Exception catch (e) {
    if (context.mounted) AppToast.error(context, posErrorText(l10n, e));
  } finally {
    sync.syncNow().ignore();
  }
}

/// Opens the drawer without a sale: a colleague with `pos.open_drawer`
/// approves with their PIN, then it is audited.
Future<void> openDrawerNoSale(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  final ctx = ref.read(saleContextProvider);
  if (ctx == null) return;
  final printer = await ref.read(printerRepositoryProvider).current();
  if (!context.mounted) return;
  if (printer == null) {
    AppToast.error(context, l10n.printNotConfigured);
    return;
  }
  if (!printer.opensCashDrawer) {
    AppToast.error(context, l10n.drawerNotSet);
    return;
  }
  final reason = await showTextDialog(
    context,
    title: l10n.drawerReasonTitle,
    label: l10n.shiftMovementReason,
    minLength: 3,
    maxLength: 250,
    tooShort: l10n.reasonShort,
  );
  if (reason == null || !context.mounted) return;
  final roster = ref.read(rosterProvider).value ?? const <StaffMember>[];
  final requireColleague = roster.any(
    (s) =>
        s.isActive &&
        s.employeeId != ctx.staff.employeeId &&
        s.can('pos.open_drawer'),
  );
  final approver = await showApprovalDialog(
    context,
    permission: 'pos.open_drawer',
    excludeEmployeeId: requireColleague ? ctx.staff.employeeId : null,
    reason: l10n.drawerApprovalReason(reason),
  );
  if (approver == null || !context.mounted) return;
  final printerService = ref.read(printerServiceProvider);
  final auditService = ref.read(auditServiceProvider);
  final sync = ref.read(syncSchedulerProvider.notifier);
  try {
    await auditService.log(
      storeId: ctx.config.storeId,
      action: AuditService.drawerNoSale,
      actor: ctx.staff,
      approver: approver,
      entityType: 'shift',
      entityId: ctx.shiftId,
      details: {'reason': reason, 'event': 'requested'},
    );
    sync.syncNow().ignore();
    await printerService.kickDrawer(using: printer);
    if (context.mounted) AppToast.success(context, l10n.drawerOpened);
  } on Exception catch (e) {
    if (context.mounted) AppToast.error(context, posErrorText(l10n, e));
  }
}
