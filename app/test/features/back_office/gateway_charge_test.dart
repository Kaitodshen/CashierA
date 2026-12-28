import 'package:cashiera/features/back_office/data/payments_admin_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Map<String, dynamic> row(Object? returnDue) => {
    'charge_id': 'c-1',
    'store_code': 'PST',
    'amount': 8000,
    'status': 'paid',
    'created_at': '2026-12-22T03:00:00Z',
    'matched': true,
    'return_due': ?returnDue,
  };

  test('a voided QRIS sale carries what must go back to the customer', () {
    expect(GatewayChargeRow.fromJson(row(8000)).returnDue.rupiah, 8000);
    expect(GatewayChargeRow.fromJson(row(0)).returnDue.rupiah, 0);
  });

  test('a server without the new column asks for nothing', () {
    expect(GatewayChargeRow.fromJson(row(null)).returnDue.rupiah, 0);
  });
}
