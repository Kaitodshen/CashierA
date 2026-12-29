import 'dart:convert';

import 'package:cashiera/core/catalog/catalog_item.dart';
import 'package:cashiera/core/design_system/theme.dart';
import 'package:cashiera/core/design_system/visual_effects.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/till_harness.dart';

const _sampleItem = CatalogItem(
  variantId: 'v-1',
  productId: 'p-1',
  productName: 'Kopi Susu',
  variantName: 'Default',
  sku: 'KOPI-1',
  barcode: null,
  categoryId: null,
  unitCode: 'pcs',
  allowDecimal: false,
  basePrice: Money(20000),
  priceOverride: null,
  isTaxable: true,
  trackStock: false,
  stock: Qty.zero,
  reorderPoint: null,
  isAvailable: true,
);

void main() {
  testWidgets('scanner preserves leading zeros and ignores unknown codes', (
    tester,
  ) async {
    final (db, container) = await openTill(tester, const Size(1280, 900));
    await db.customStatement(
      "UPDATE product_variants SET barcode='001234' WHERE sku='MIE-GRG-ORI'",
    );
    Future<void> scan(String value) async {
      await tester.enterText(find.byKey(const Key('sell-search')), value);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
    }

    await scan('1234');
    expect(container.read(cartControllerProvider).isEmpty, isTrue);
    await waitForToasts(tester);
    await scan('001234');
    await scan('001234');
    expect(
      container.read(cartControllerProvider).lines.single.quantity,
      const Qty(2000),
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a full cash sale works offline, from shift to receipt', (
    tester,
  ) async {
    final (db, _) = await openTill(tester, const Size(1280, 900));

    // Scan once (Enter), tap twice.
    await tester.enterText(
      find.byKey(const Key('sell-search')),
      '2000000000213',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sell-item-MIE-GRG-ORI')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('cart-plus-MIE-GRG-ORI')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const Key('sell-total'))).data,
      'Rp 10.500',
    );

    await tester.tap(find.byKey(const Key('sell-pay')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pay-method-cash')));
    await tester.pumpAndSettle();
    // Quick amounts for 10.500: exact, 15.000, 20.000, 50.000.
    await tester.tap(find.byKey(const Key('pay-quick-1')));
    await tester.pumpAndSettle();
    expect(find.text('Kembalian Rp 4.500'), findsOneWidget);
    await tester.tap(find.byKey(const Key('pay-finish')));
    await tester.pumpAndSettle();

    // Receipt with the change on top.
    expect(find.byKey(const Key('receipt-change')), findsOneWidget);
    expect(
      find.textContaining(RegExp(r'^PST-T1-[0-9]{6}-0001$')),
      findsWidgets,
    );

    final queue = await db.select(db.syncQueue).get();
    expect(queue.map((q) => '${q.entity}.${q.action}'), [
      'shift.open',
      'order.upsert',
    ]);
    final order = jsonDecode(queue.last.payload) as Map<String, dynamic>;
    expect(order['status'], 'completed');
    expect(order['grand_total'], 10500);
    expect(order['tax_total'], 1041);
    expect(order['paid_total'], 10500);
    expect(order['change_total'], 4500);
    expect(order['shift_id'], isNotNull);
    expect((await db.select(db.stockLevels).getSingle()).quantityMilli, 7000);

    // Leave the screens so periodic timers stop before the test ends.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone layout: hold a bill, resume it, pay exact', (
    tester,
  ) async {
    final (db, container) = await openTill(tester, const Size(400, 860));

    await tapKey(tester, 'sell-item-MIE-GRG-ORI');
    await tapKey(tester, 'sell-open-cart');
    await tapKey(tester, 'sell-hold');
    expect(find.textContaining('ditahan'), findsOneWidget);
    // The toast covers the app bar for 4 seconds.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // Held orders moved from the old sell app bar to the shell top bar.
    await tapKey(tester, 'terminal-held-orders');
    await tester.tap(find.text('Ditahan (1)'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(RegExp('^PST-T1-')).first);
    await tester.pumpAndSettle();

    // Back on the cashier screen with the held bill.
    await tapKey(tester, 'sell-pay-bar');
    await tapKey(tester, 'pay-method-cash');
    await tapKey(tester, 'pay-quick-0');
    await tapKey(tester, 'pay-finish');
    expect(find.byKey(const Key('receipt-new-sale')), findsOneWidget);

    final orders = [
      for (final q in await db.select(db.syncQueue).get())
        if (q.entity == 'order') jsonDecode(q.payload) as Map<String, dynamic>,
    ];
    expect(orders.map((o) => o['status']), ['held', 'completed']);
    expect(orders.map((o) => o['id']).toSet(), hasLength(1));
    expect(orders.last['version'], 2);
    expect(orders.last['change_total'], 0);
    expect(container.read(cartControllerProvider).isEmpty, isTrue);

    await tester.pumpWidget(const SizedBox());
  });

  test('cart mutations clear manager approval and customer switch resets '
      'points; step ignores missing lineId', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final cart = container.read(cartControllerProvider.notifier)
      ..add(_sampleItem)
      ..setBillDiscount(const PercentDiscount(5000))
      ..setApprover('e-budi');
    expect(container.read(cartControllerProvider).approvedBy, 'e-budi');

    // Adding an item clears approval.
    cart.add(_sampleItem);
    expect(container.read(cartControllerProvider).approvedBy, isNull);

    // Changing quantity / stepping clears approval.
    final lineId = container.read(cartControllerProvider).lines.single.id;
    cart
      ..setApprover('e-budi')
      ..step(lineId, 1);
    expect(container.read(cartControllerProvider).approvedBy, isNull);

    cart
      ..setApprover('e-budi')
      ..setQuantity(lineId, const Qty(4000));
    expect(container.read(cartControllerProvider).approvedBy, isNull);

    // Discounts, vouchers, and points clear approval.
    cart
      ..setApprover('e-budi')
      ..setLineDiscount(lineId, const FixedDiscount(1000));
    expect(container.read(cartControllerProvider).approvedBy, isNull);

    cart
      ..setApprover('e-budi')
      ..setVoucher('PROMO');
    expect(container.read(cartControllerProvider).approvedBy, isNull);

    cart
      ..setCustomer(const CartCustomer(id: 'c-1', name: 'A'))
      ..setPointsToRedeem(20)
      ..setApprover('e-budi')
      ..setCustomer(const CartCustomer(id: 'c-2', name: 'B'));
    expect(container.read(cartControllerProvider).pointsToRedeem, 0);
    expect(container.read(cartControllerProvider).approvedBy, isNull);

    // Removing line clears approval; stepping a missing line does not throw.
    cart
      ..setApprover('e-budi')
      ..remove(lineId);
    expect(container.read(cartControllerProvider).approvedBy, isNull);
    expect(() => cart.step(lineId, -1), returnsNormally);
  });

  testWidgets('optional single-select modifier can be deselected', (
    tester,
  ) async {
    List<CartModifier>? picked;
    const groups = [
      ModifierGroupOption(
        id: 'g-1',
        name: 'Topping',
        minSelect: 0,
        maxSelect: 1,
        options: [
          ModifierOption(id: 'o-1', name: 'Boba', priceDelta: Money(5000)),
        ],
      ),
    ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          visualEffectsProvider.overrideWith((ref) => Stream.value(true)),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          locale: const Locale('id'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  picked = await showModifierSheet(
                    context,
                    item: _sampleItem,
                    groups: groups,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    // Select, then tap again to deselect.
    await tester.tap(find.text('Boba +Rp 5.000'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Boba +Rp 5.000'));
    await tester.pumpAndSettle();

    await tapKey(tester, 'modifier-add');
    expect(picked, isEmpty);
  });
}
