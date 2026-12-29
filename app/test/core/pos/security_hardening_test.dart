import 'dart:convert';

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/auth/terminal_repository.dart';
import 'package:cashiera/core/catalog/catalog_item.dart';
import 'package:cashiera/core/catalog/catalog_pull_service.dart';
import 'package:cashiera/core/catalog/catalog_source.dart';
import 'package:cashiera/core/catalog/terminal_catalog_repository.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/pos_config.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _KasbonSyncSource implements CatalogSource {
  final rows = <String, List<Map<String, dynamic>>>{};

  @override
  Future<List<Map<String, dynamic>>> fetchChanged(
    MirrorSpec spec, {
    required DateTime since,
    required String storeId,
    required int offset,
    required int limit,
  }) async => offset == 0 ? (rows[spec.table] ?? const []) : const [];

  @override
  Future<List<Tombstone>> fetchTombstones({
    required int afterId,
    int limit = 1000,
  }) async => const [];
}

class _LockedSession extends SessionController {
  @override
  Future<SessionState> build() async => SessionState(
    AppMode.terminalLocked,
    device: LocalDeviceRow(
      deviceId: 'dev-1',
      deviceCode: 'T1',
      storeId: 'store-a',
      name: 'Kasir 1',
      pairedAt: DateTime.utc(2026, 11, 5),
    ),
  );
}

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
  basePrice: Money(15000),
  priceOverride: null,
  isTaxable: true,
  trackStock: false,
  stock: Qty.zero,
  reorderPoint: null,
  isAvailable: true,
);

void main() {
  test('CartController locks mutations while gateway payment is active', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final ctrl = container.read(cartControllerProvider.notifier)
      ..add(_sampleItem);
    final lineId = container.read(cartControllerProvider).lines.single.id;

    // Lock via confirmed gateway tender.
    ctrl
      ..addGatewayTender(
        const Tender(
          id: 'qr-1',
          methodId: 'm-qr',
          kind: TenderKind.qris,
          amount: Money(10000),
          provider: 'midtrans',
          providerRef: 'ref-1',
        ),
      )
      ..add(_sampleItem)
      ..step(lineId, 2)
      ..setQuantity(lineId, const Qty(5000))
      ..setLineDiscount(lineId, const DiscountSpec.percent(1000))
      ..setBillDiscount(const DiscountSpec.fixed(1000))
      ..setCustomer(const CartCustomer(id: 'c-1', name: 'Budi'))
      ..setVoucher('HEMAT10')
      ..setPointsToRedeem(10)
      ..seatAt(tableId: 't-1', tableName: 'Meja 1', guests: 2)
      ..remove(lineId);

    final cart = container.read(cartControllerProvider);
    expect(cart.lines, hasLength(1));
    expect(cart.lines.single.quantity, Qty.one);
    expect(cart.lines.single.manualDiscount, isNull);
    expect(cart.billDiscount, isNull);
    expect(cart.customer, isNull);
    expect(cart.voucherCode, isNull);
    expect(cart.pointsToRedeem, 0);
    expect(cart.tableId, isNull);

    // Clear resets and unlocks.
    ctrl.clear();
    expect(container.read(cartControllerProvider).lines, isEmpty);
  });

  test(
    'LIKE queries escape % and _ wildcards in customer and catalog search',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final now = DateTime.utc(2026, 11, 5);

      await db
          .into(db.localCustomers)
          .insert(
            LocalCustomersCompanion.insert(
              id: 'c-1',
              name: 'Andi Biasa',
              phone: const Value('081234567890'),
              isActive: true,
              updatedAt: now,
            ),
          );
      await db
          .into(db.localCustomers)
          .insert(
            LocalCustomersCompanion.insert(
              id: 'c-2',
              name: 'Diskon 50%_VIP',
              phone: const Value('081999999999'),
              isActive: true,
              updatedAt: now,
            ),
          );

      final posRepo = PosConfigRepository(db);
      expect((await posRepo.searchCustomers('%').first).map((c) => c.id), [
        'c-2',
      ]);
      expect((await posRepo.searchCustomers('_').first).map((c) => c.id), [
        'c-2',
      ]);

      await db
          .into(db.units)
          .insert(
            UnitsCompanion.insert(
              id: 'u-pcs',
              code: 'pcs',
              name: 'Pcs',
              allowDecimal: false,
              updatedAt: now,
            ),
          );
      await db
          .into(db.products)
          .insert(
            ProductsCompanion.insert(
              id: 'p-1',
              unitId: 'u-pcs',
              name: 'Teh Tawar',
              productType: 'standard',
              trackStock: false,
              isTaxable: true,
              isActive: true,
              updatedAt: now,
            ),
          );
      await db
          .into(db.products)
          .insert(
            ProductsCompanion.insert(
              id: 'p-2',
              unitId: 'u-pcs',
              name: 'Susu 100%_Asli',
              productType: 'standard',
              trackStock: false,
              isTaxable: true,
              isActive: true,
              updatedAt: now,
            ),
          );
      await db
          .into(db.productVariants)
          .insert(
            ProductVariantsCompanion.insert(
              id: 'v-1',
              productId: 'p-1',
              name: 'Default',
              sku: 'TEH-1',
              price: 5000,
              cost: 2000,
              sortOrder: 0,
              isActive: true,
              updatedAt: now,
            ),
          );
      await db
          .into(db.productVariants)
          .insert(
            ProductVariantsCompanion.insert(
              id: 'v-2',
              productId: 'p-2',
              name: 'Default',
              sku: 'SUSU-1',
              price: 8000,
              cost: 4000,
              sortOrder: 0,
              isActive: true,
              updatedAt: now,
            ),
          );

      final catalog = TerminalCatalogRepository(db);
      expect((await catalog.watchItems(search: '%').first).map((i) => i.sku), [
        'SUSU-1',
      ]);
      expect((await catalog.watchItems(search: '_').first).map((i) => i.sku), [
        'SUSU-1',
      ]);
    },
  );

  test(
    'SessionController.unlock refuses staff with no terminal routes',
    () async {
      final container = ProviderContainer(
        overrides: [sessionControllerProvider.overrideWith(_LockedSession.new)],
      );
      addTearDown(container.dispose);

      await container.read(sessionControllerProvider.future);
      container
          .read(sessionControllerProvider.notifier)
          .unlock(
            const StaffMember(
              employeeId: 'e-audit',
              fullName: 'Auditor',
              roleCode: 'auditor',
              permissions: {'audit.view'},
              pinHash: null,
            ),
          );
      expect(
        container.read(sessionControllerProvider).value!.mode,
        AppMode.terminalLocked,
      );
    },
  );

  test(
    'synced receivable_payments unblock refunds on remotely repaid kasbon',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final now = DateTime.utc(2026, 11, 5, 10);

      await db
          .into(db.localOrders)
          .insert(
            LocalOrdersCompanion.insert(
              id: 'ord-k1',
              orderNumber: 'PST-T1-0001',
              status: 'completed',
              version: 1,
              cartJson: jsonEncode(
                Cart(
                  orderId: 'ord-k1',
                  startedAt: now,
                  lines: const [
                    CartLine(
                      id: 'line-1',
                      variantId: 'v-1',
                      productId: 'p-1',
                      productName: 'Kopi Susu',
                      variantName: 'Default',
                      sku: 'KOPI-1',
                      unitCode: 'pcs',
                      allowDecimal: false,
                      trackStock: false,
                      isTaxable: false,
                      unitPrice: Money(20000),
                      unitCost: Money(10000),
                      quantity: Qty.one,
                    ),
                  ],
                ).toJson(),
              ),
              payloadJson: jsonEncode({
                'grand_total': 20000,
                'paid_total': 0,
                'points_earned': 0,
                'items': [
                  {
                    'id': 'line-1',
                    'product_name': 'Kopi Susu',
                    'variant_name': 'Default',
                    'quantity': '1.000',
                    'net_amount': 20000,
                  },
                ],
                'payments': [
                  {'method_type': 'kasbon', 'amount': 20000, 'status': 'paid'},
                ],
              }),
              grandTotal: 20000,
              itemCount: 1,
              cashierName: 'Eko',
              createdAt: now,
              updatedAt: now,
              completedAt: Value(now),
            ),
          );

      final src = _KasbonSyncSource()
        ..rows['receivables'] = [
          {
            'id': 'rec-1',
            'order_id': 'ord-k1',
            'customer_id': 'cust-1',
            'store_id': 'store-a',
            'amount': 20000,
            'paid_amount': 20000,
            'due_date': '2026-11-20',
            'status': 'paid',
            'updated_at': now.toIso8601String(),
          },
        ]
        ..rows['receivable_payments'] = [
          {
            'id': 'rp-remote-1',
            'receivable_id': 'rec-1',
            'store_id': 'store-a',
            'shift_id': null,
            'amount': 20000,
            'method_type': 'transfer',
            'reference': 'TRF-REMOTE-1',
            'paid_at': now.toIso8601String(),
            'created_at': now.toIso8601String(),
          },
        ];

      await CatalogPullService(db: db, source: src, storeId: 'store-a').pull();

      final order = await (db.select(
        db.localOrders,
      )..where((o) => o.id.equals('ord-k1'))).getSingle();
      final info = await RefundService(db).info(order);
      expect(info.refundable, const Money(20000));
      expect(info.available('transfer'), 20000);
    },
  );

  test(
    'AuditService.drawerNoSale enforces dual-control when colleague exists',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final now = DateTime.utc(2026, 11, 5);
      const m1 = StaffMember(
        employeeId: 'e-m1',
        fullName: 'Manager 1',
        roleCode: 'manager',
        permissions: {'pos.open_drawer'},
        pinHash: null,
      );
      const m2 = StaffMember(
        employeeId: 'e-m2',
        fullName: 'Manager 2',
        roleCode: 'manager',
        permissions: {'pos.open_drawer'},
        pinHash: null,
      );
      for (final s in [m1, m2]) {
        await db
            .into(db.localStaff)
            .insert(
              LocalStaffCompanion.insert(
                employeeId: s.employeeId,
                fullName: s.fullName,
                roleCode: s.roleCode,
                permissions: jsonEncode(s.permissions.toList()),
                isActive: true,
                syncedAt: now,
              ),
            );
      }

      final audit = AuditService(db);
      await expectLater(
        audit.log(
          storeId: 'store-a',
          action: AuditService.drawerNoSale,
          actor: m1,
          approver: m1,
          details: const {'reason': 'Self test'},
        ),
        throwsA(
          isA<PosStateException>().having(
            (e) => e.code,
            'code',
            'independent_approval',
          ),
        ),
      );
      await audit.log(
        storeId: 'store-a',
        action: AuditService.drawerNoSale,
        actor: m1,
        approver: m2,
        details: const {'reason': 'Colleague approved'},
      );
    },
  );

  test(
    'TerminalRepository.clearSyncRecovery purges archived cross-store rows',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final repo = TerminalRepository(db);
      await db.customStatement('''
      CREATE TABLE IF NOT EXISTS sync_recovery (
      client_uuid TEXT PRIMARY KEY, device_id TEXT, store_id TEXT,
      entity TEXT NOT NULL, action TEXT NOT NULL, payload TEXT NOT NULL,
      created_at INTEGER NOT NULL, status TEXT NOT NULL,last_error TEXT)''');
      await db.customStatement(
        "INSERT INTO sync_recovery VALUES ('u1','d1','s1','order','upsert', "
        "'{}',1,'FAILED',null)",
      );
      await repo.clearSyncRecovery();
      final tables = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='table' "
            "AND name='sync_recovery'",
          )
          .get();
      expect(tables, isEmpty);
    },
  );
}
