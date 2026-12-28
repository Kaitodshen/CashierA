@Tags(['screenshots'])
library;

import 'dart:convert';

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/till_harness.dart';
import 'shells_screenshot_test.dart' show loadFonts, phone, shot, tablet;

/// Review screenshots of the five main screens on the terminal, written to
/// `test/screenshots/out/` (git-ignored). Not goldens: nothing is compared.

/// Three categories with eight more products, and two customers (one with
/// kasbon), for fuller screens.
Future<void> sampleData(AppDatabase db) async {
  await db.batch((b) {
    for (final (i, (type, name)) in [
      ('qris', 'QRIS'),
      ('card', 'Kartu / EDC'),
    ].indexed) {
      b.insert(
        db.mirrorRecords,
        MirrorRecordsCompanion.insert(
          sourceTable: 'payment_methods',
          pk: 'm-$type',
          data: jsonEncode({
            'id': 'm-$type',
            'code': type,
            'name': name,
            'method_type': type,
            'requires_reference': false,
            'sort_order': i,
            'is_active': true,
          }),
          updatedAt: DateTime(2026),
        ),
      );
    }
  });
  await db.batch((b) {
    for (final (i, name) in ['Makanan', 'Minuman', 'Perawatan'].indexed) {
      b.insert(
        db.categories,
        CategoriesCompanion.insert(
          id: 'c-$i',
          name: name,
          sortOrder: i,
          isActive: true,
          updatedAt: at,
        ),
      );
    }
    for (final (category, name, variant, sku, price, stock) in [
      (1, 'Teh Botol Manis', '350 ml', 'TEH-BTL-350', 6000, 3),
      (1, 'Kopi Susu Gula Aren', '250 ml', 'KOPI-SGA-250', 18000, 42),
      (1, 'Air Mineral', '600 ml', 'AIR-600', 4000, 120),
      (0, 'Keripik Singkong Balado', '180 g', 'KRP-BLD-180', 14500, 26),
      (0, 'Beras Pandan Wangi', '5 kg', 'BRS-PDW-5', 78500, 14),
      (2, 'Sabun Cair Sereh', '450 ml', 'SBN-SRH-450', 27500, 2),
      (2, 'Sampo Lidah Buaya', '170 ml', 'SMP-LDB-170', 23000, 31),
      (2, 'Pasta Gigi Siwak', '190 g', 'PST-SWK-190', 12900, 58),
    ]) {
      b
        ..insert(
          db.products,
          ProductsCompanion.insert(
            id: 'p-$sku',
            unitId: 'u-pcs',
            categoryId: Value('c-$category'),
            name: name,
            productType: 'standard',
            trackStock: true,
            isTaxable: true,
            isActive: true,
            updatedAt: at,
          ),
        )
        ..insert(
          db.productVariants,
          ProductVariantsCompanion.insert(
            id: 'v-$sku',
            productId: 'p-$sku',
            name: variant,
            sku: sku,
            price: price,
            cost: price * 7 ~/ 10,
            sortOrder: 1,
            isActive: true,
            updatedAt: at,
          ),
        )
        ..insert(
          db.storeVariantSettings,
          StoreVariantSettingsCompanion.insert(
            variantId: 'v-$sku',
            isAvailable: true,
            reorderPointMilli: const Value(5000),
            updatedAt: at,
          ),
        )
        ..insert(
          db.stockLevels,
          StockLevelsCompanion.insert(
            variantId: 'v-$sku',
            quantityMilli: stock * 1000,
            updatedAt: at,
          ),
        );
    }
    b.update(
      db.products,
      const ProductsCompanion(categoryId: Value('c-0')),
      where: (p) => p.id.equals('p-mie'),
    );
    for (final (id, name, phone, points) in [
      ('c-sari', 'Sari Wulandari', '081200000001', 120),
      ('c-rudi', 'Rudi Hartono', '081200000002', 45),
    ]) {
      b.insert(
        db.localCustomers,
        LocalCustomersCompanion.insert(
          id: id,
          name: name,
          phone: Value(phone),
          pointsBalance: Value(points),
          isActive: true,
          updatedAt: at,
        ),
      );
    }
    b.insert(
      db.localReceivables,
      LocalReceivablesCompanion.insert(
        orderId: 'o-old',
        receivableId: const Value('r-1'),
        customerId: 'c-rudi',
        amount: 35000,
        paidAmount: 0,
        dueDate: DateTime.utc(2026, 12),
        status: 'open',
        updatedAt: at,
      ),
    );
  });
}

Future<void> snap(WidgetTester t, String name) => expectLater(
  find.byType(MaterialApp),
  matchesGoldenFile('out/terminal_$name.png'),
);

void main() {
  setUpAll(loadFonts);

  for (final (name, size) in [('tablet', tablet), ('phone', phone)]) {
    shot('register with two cart lines $name', (t) async {
      final (db, _) = await openTill(t, size);
      await sampleData(db);
      await t.pumpAndSettle();
      await tapKey(t, 'sell-item-AIR-600');
      await tapKey(t, 'sell-item-AIR-600');
      await tapKey(t, 'sell-item-KRP-BLD-180');
      await snap(t, 'register_$name');
      await finish(t);
    });

    shot('overview after one sale $name', (t) async {
      final (db, c) = await openTill(t, tablet);
      await sampleData(db);
      await t.pumpAndSettle();
      await tapKey(t, 'sell-item-MIE-GRG-ORI');
      await tapKey(t, 'sell-pay');
      await tapKey(t, 'pay-method-cash');
      await tapKey(t, 'pay-quick-0');
      await tapKey(t, 'pay-finish');
      await waitForToasts(t);
      t.view.physicalSize = size;
      await go(t, c, AppRoutes.shift);
      await snap(t, 'overview_$name');
      await finish(t);
    });

    for (final (page, location) in [
      ('catalog', AppRoutes.catalog),
      ('members', AppRoutes.customers),
      ('settings', AppRoutes.printer),
    ]) {
      shot('$page $name', (t) async {
        final (db, c) = await openTill(t, size);
        await sampleData(db);
        await go(t, c, location);
        await snap(t, '${page}_$name');
        await finish(t);
      });
    }
  }
}
