import 'package:cashiera/features/back_office/data/catalog_admin_models.dart';
import 'package:cashiera/features/back_office/data/customers_admin_repository.dart';
import 'package:cashiera/features/back_office/data/pos_admin_repository.dart';
import 'package:cashiera/features/back_office/presentation/admin_shifts_screen.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ProductDraft.toJson preserves description, product_type, '
      'kitchen_station and image_path', () {
    final draft = ProductDraft(
      id: 'p-1',
      unitId: 'u-1',
      name: 'Nasi Goreng Spesial',
      description: 'Dengan telur mata sapi',
      productType: 'service',
      kitchenStation: 'kitchen',
      imagePath: 'products/nasi-goreng.jpg',
      categoryId: 'c-1',
      variants: [
        VariantDraft(id: 'v-1', sku: 'NGS-01', price: 25000, cost: 12000),
      ],
    );

    final json = draft.toJson();
    expect(json['description'], 'Dengan telur mata sapi');
    expect(json['product_type'], 'service');
    expect(json['kitchen_station'], 'kitchen');
    expect(json['image_path'], 'products/nasi-goreng.jpg');
  });

  test('ProductDraft.toJson defaults product_type to standard', () {
    final draft = ProductDraft(
      id: 'p-2',
      unitId: 'u-1',
      name: 'Air Mineral',
      variants: [VariantDraft(id: 'v-2', sku: 'AIR-01', price: 4000)],
    );
    expect(draft.toJson()['product_type'], 'standard');
  });

  test(
    'AdminVoucher.copy isolates edits and clears max_discount for fixed',
    () {
      final original = AdminVoucher(
        id: 'v-1',
        code: 'HEMAT10',
        discountType: 'percent',
        discountValue: 1000,
        maxDiscount: 20000,
        endsAt: DateTime.utc(2026, 12, 2),
      );
      final edited = original.copy()
        ..discountType = 'fixed'
        ..discountValue = 5000;

      expect(original.discountType, 'percent');
      expect(original.maxDiscount, 20000);
      expect(edited.toJson()['max_discount'], isNull);
    },
  );

  test(
    'StoreSettingsDraft, AdminCustomer and LoyaltySettings copy cleanly',
    () {
      final settings = StoreSettingsDraft.fromJson({
        'store_id': 's-1',
        'tax_enabled': true,
        'tax_name': 'PPN',
        'tax_rate_bps': 1100,
        'tax_inclusive': true,
        'service_charge_enabled': false,
        'service_charge_bps': 0,
        'service_charge_taxable': false,
        'rounding_mode': 'none',
        'rounding_unit': 100,
        'discount_approval_bps': 2000,
        'kasbon_enabled': true,
        'receipt_header': 'Header',
        'receipt_footer': 'Terima kasih',
        'receipt_paper_mm': 58,
      });
      final settingsCopy = settings.copy()..taxEnabled = false;
      expect(settings.taxEnabled, isTrue);
      expect(settingsCopy.taxEnabled, isFalse);

      final customer = AdminCustomer(
        id: 'c-1',
        name: 'Sari',
        email: 'sari@example.com',
        kasbonLimit: const Money(50000),
      );
      final customerCopy = customer.copy()..name = 'Changed';
      expect(customer.name, 'Sari');
      expect(customerCopy.email, 'sari@example.com');

      final loyalty = LoyaltySettings(
        enabled: true,
        earnAmount: 10000,
        pointValue: 100,
        minRedeemPoints: 10,
        kasbonDueDays: 30,
      );
      final loyaltyCopy = loyalty.copy()..kasbonDueDays = 14;
      expect(loyalty.kasbonDueDays, 30);
      expect(loyaltyCopy.kasbonDueDays, 14);
    },
  );

  test('sanitizeFileName removes illegal filesystem characters', () {
    expect(
      sanitizeFileName('Laporan Z Toko/Cabang: "Utama"* 2026-11-06'),
      'Laporan Z Toko Cabang Utama 2026-11-06',
    );
    expect(sanitizeFileName('///:::'), 'report');
  });
}
