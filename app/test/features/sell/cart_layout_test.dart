import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/app/router.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/till_harness.dart';

const tablet = Size(1280, 900);

String amountText(WidgetTester t) => t
    .widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('pay-amount')),
        matching: find.byType(TextField),
        matchRoot: true,
      ),
    )
    .controller!
    .text;

void main() {
  testWidgets('picking cash and Pay opens payment with the due amount', (
    t,
  ) async {
    final (_, c) = await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    await tapKey(t, 'cart-tender-m-cash');
    expect(c.read(routerProvider).state.matchedLocation, AppRoutes.sell);
    await tapKey(t, 'sell-pay');
    expect(c.read(routerProvider).state.matchedLocation, AppRoutes.pay);
    expect(amountText(t).replaceAll('.', ''), '3500');
    await finish(t);
  });

  testWidgets('a cash preset shows the change and is filled in', (t) async {
    final (_, c) = await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    await tapKey(t, 'cart-cash-50000');
    expect(find.text('Kembalian: Rp 46.500'), findsOneWidget);
    await tapKey(t, 'sell-pay');
    expect(c.read(routerProvider).state.matchedLocation, AppRoutes.pay);
    expect(amountText(t).replaceAll('.', ''), '50000');
    await finish(t);
  });

  testWidgets('typed cash below the total shows what is missing', (t) async {
    await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    await t.enterText(find.byKey(const Key('cart-cash-input')), '3000');
    await t.pumpAndSettle();
    expect(find.text('Kurang: Rp 500'), findsOneWidget);
  });

  testWidgets('a note stays on the bill until it is removed', (t) async {
    final (_, c) = await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    await tapKey(t, 'sell-note');
    final id = c.read(cartControllerProvider).orderId;
    await t.enterText(find.byKey(ValueKey('sell-note-$id')), 'Tanpa kresek');
    await t.pumpAndSettle();
    expect(c.read(cartControllerProvider).note, 'Tanpa kresek');
    await tapKey(t, 'sell-note');
    expect(c.read(cartControllerProvider).note, isNull);
  });

  testWidgets('an unknown method in the URL is ignored', (t) async {
    final (_, c) = await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    await go(t, c, AppRoutes.payWith(methodId: 'nope', amount: 999999999));
    expect(t.takeException(), isNull);
    expect(find.byKey(const Key('pay-amount')), findsNothing);
    await finish(t);
  });

  testWidgets('F12 opens payment', (t) async {
    final (_, c) = await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    await t.sendKeyEvent(LogicalKeyboardKey.f12);
    await t.pumpAndSettle();
    expect(c.read(routerProvider).state.matchedLocation, AppRoutes.pay);
    await finish(t);
  });

  testWidgets('the ticket shows walk-in customer and item count', (t) async {
    await openTill(t, tablet);
    await tapKey(t, 'sell-item-MIE-GRG-ORI');
    expect(find.text('Pilih pelanggan (opsional)'), findsOneWidget);
    expect(find.text('1 barang'), findsWidgets);
  });
}
