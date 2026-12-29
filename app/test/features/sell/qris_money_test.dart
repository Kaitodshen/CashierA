import 'dart:convert';

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/payments/payment_gateway.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/till_harness.dart';
import 'qris_flow_test.dart' show addDynamicQris, startQris;

/// The network drops when [offline] is set.
class _OfflineGateway extends MockGateway {
  bool offline = false;

  @override
  Future<QrisCharge> cancel(String chargeId) => offline
      ? Future.error(const GatewayException('offline'))
      : super.cancel(chargeId);

  @override
  Future<QrisCharge> createQris(QrisRequest request) => offline
      ? Future.error(const GatewayException('offline'))
      : super.createQris(request);
}

void main() {
  const size = Size(1280, 1400);
  final leave = find.byKey(const Key('qris-leave'));

  testWidgets(
    'offline QR recovers both the original cash portion and the same QR',
    (tester) async {
      final gateway = _OfflineGateway();
      final (db, container) = await openTill(
        tester,
        size,
        overrides: [paymentGatewayProvider.overrideWithValue(gateway)],
      );
      await addDynamicQris(db);
      await tester.pumpAndSettle();
      await tapKey(tester, 'sell-item-MIE-GRG-ORI');
      await tapKey(tester, 'sell-item-MIE-GRG-ORI');
      await tapKey(tester, 'sell-pay');
      await tapKey(tester, 'pay-method-cash');
      await tester.enterText(find.byKey(const Key('pay-amount')), '2000');
      await tapKey(tester, 'pay-add');
      await tapKey(tester, 'pay-method-qris_dynamic');
      await tapKey(tester, 'pay-qris-create');
      expect(leave, findsNothing, reason: 'cancel first');

      gateway.offline = true;
      await tapKey(tester, 'qris-cancel');
      expect(find.byKey(const Key('qris-code')), findsOneWidget);
      await tapKey(tester, 'qris-leave');
      expect(find.byKey(const Key('qris-code')), findsNothing);
      expect(find.textContaining('belum dibatalkan'), findsOneWidget);
      expect(container.read(cartControllerProvider).gatewayTenders, isEmpty);
      await waitForToasts(tester);

      final original = gateway.requests.single;
      expect(original.amount.rupiah, 5000);
      final saved = await db.select(db.localOrders).getSingle();
      expect(saved.status, 'held');
      expect(
        ((jsonDecode(saved.cartJson) as Map)['pending_qris'] as Map)['id'],
        original.chargeId,
      );
      expect(original.orderNumber, saved.orderNumber);
      expect(original.orderVersion, saved.version);
      container.invalidate(cartControllerProvider);
      await go(tester, container, AppRoutes.orders);
      await tapKey(tester, 'terminal-nav-held');
      await tapKey(tester, 'order-${saved.orderNumber}');
      expect(
        container
            .read(cartControllerProvider)
            .splitTenders
            .single
            .amount
            .rupiah,
        2000,
      );
      expect(find.byKey(const Key('pay-method-cash')), findsNothing);
      expect(
        container.read(cartControllerProvider).pendingQris?.id,
        original.chargeId,
      );
      gateway
        ..offline = false
        ..markPaid(original.chargeId);
      await tapKey(tester, 'qris-recover');
      expect(gateway.requests.last.chargeId, original.chargeId);
      expect(container.read(cartControllerProvider).pendingQris, isNull);
      expect(
        container.read(cartControllerProvider).gatewayTenders.single.id,
        original.chargeId,
      );
      await waitForToasts(tester);
      await tapKey(tester, 'pay-finish');
      final sale = await lastQueued(db, 'order.upsert');
      expect(sale['status'], 'completed');
      expect(
        (sale['payments'] as List).map((p) => (p as Map)['amount']),
        unorderedEquals([2000, 5000]),
      );
      await waitForToasts(tester);
      await finish(tester);
    },
  );

  testWidgets('a paid QRIS bill is saved at once and survives a restart', (
    tester,
  ) async {
    final gateway = MockGateway();
    final (db, container) = await openTill(
      tester,
      size,
      overrides: [paymentGatewayProvider.overrideWithValue(gateway)],
    );
    await addDynamicQris(db);
    await tester.pumpAndSettle();
    await startQris(tester);
    final id = gateway.requests.single.chargeId;
    gateway.markPaid(id);
    await tester.pumpAndSettle();
    await waitForToasts(tester);

    final saved = await db.select(db.localOrders).getSingle();
    expect(saved.status, 'held');
    final tenders = (jsonDecode(saved.cartJson) as Map)['gateway_tenders'];
    expect(((tenders as List).single as Map)['id'], id);
    expect((await lastQueued(db, 'order.upsert'))['status'], 'held');

    // The app dies: the cart in memory is gone.
    container.invalidate(cartControllerProvider);
    await go(tester, container, AppRoutes.orders);
    await tester.tap(find.byKey(const Key('terminal-nav-held')));
    await tester.pumpAndSettle();
    expect(find.text('QRIS dibayar'), findsOneWidget);
    await tapKey(tester, 'order-${saved.orderNumber}');
    await go(tester, container, AppRoutes.pay);
    await tapKey(tester, 'pay-finish');
    final order = await lastQueued(db, 'order.upsert');
    expect(order['id'], saved.id);
    expect(order['status'], 'completed');
    expect(((order['payments'] as List).single as Map)['id'], id);
    await waitForToasts(tester);
    await finish(tester);
  });

  testWidgets('a big discount is approved before the customer pays', (
    tester,
  ) async {
    final gateway = MockGateway();
    final (db, container) = await openTill(
      tester,
      size,
      overrides: [paymentGatewayProvider.overrideWithValue(gateway)],
    );
    await addDynamicQris(db);
    await tester.pumpAndSettle();
    await tapKey(tester, 'sell-item-MIE-GRG-ORI');
    container
        .read(cartControllerProvider.notifier)
        .setBillDiscount(const PercentDiscount(5000));
    await go(tester, container, AppRoutes.pay);
    await tapKey(tester, 'pay-method-qris_dynamic');
    await tapKey(tester, 'pay-qris-create');
    expect(gateway.requests, isEmpty);
    await approveAs(tester, manager);
    expect(gateway.requests, hasLength(1));
    await tapKey(tester, 'qris-cancel');
    await waitForToasts(tester);
    await finish(tester);
  });

  testWidgets('voiding a QRIS sale says the money must be returned by hand', (
    tester,
  ) async {
    final gateway = MockGateway();
    final (db, _) = await openTill(
      tester,
      size,
      overrides: [paymentGatewayProvider.overrideWithValue(gateway)],
    );
    await addDynamicQris(db);
    await tester.pumpAndSettle();
    await startQris(tester);
    gateway.markPaid(gateway.requests.single.chargeId);
    await tester.pumpAndSettle();
    await waitForToasts(tester);
    await tapKey(tester, 'pay-finish');
    await waitForToasts(tester);
    final notice = find.byKey(const Key('receipt-return-qris'));
    expect(notice, findsNothing);

    await tapKey(tester, 'receipt-void');
    await tester.enterText(
      find.byKey(const Key('text-dialog-field')),
      'Salah input',
    );
    await tapKey(tester, 'text-dialog-save');
    if (find.byKey(const Key('approver-e-budi')).evaluate().isNotEmpty) {
      await approveAs(tester, manager);
    }
    expect((await db.select(db.localOrders).getSingle()).status, 'voided');
    expect(notice, findsOneWidget);
    expect(
      find.descendant(of: notice, matching: find.textContaining('Rp 7.000')),
      findsOneWidget,
    );
    await waitForToasts(tester);
    await finish(tester);
  });
}
