import 'package:cashiera/core/design_system/theme.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/features/back_office/data/payments_admin_repository.dart';
import 'package:cashiera/features/back_office/presentation/back_office_providers.dart';
import 'package:cashiera/features/back_office/presentation/gateway_payments_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Reports implements PaymentsAdminRepository {
  bool fail = false;
  final calls = <(bool, String?)>[];

  @override
  Future<GatewayChargeReport> gatewayCharges({
    required DateTime from,
    required DateTime to,
    String? storeId,
    bool onlyUnmatched = false,
    String? before,
  }) async {
    calls.add((onlyUnmatched, before));
    if (fail) throw StateError('internal report details');
    final first = before == null && !onlyUnmatched;
    return GatewayChargeReport.fromJson({
      'paid_count': 551,
      'paid_total': 2204000,
      'unmatched_count': 1,
      'unmatched_total': 4000,
      'return_count': 1,
      'return_total': 2000,
      'has_more': first,
      'rows': [
        {
          'charge_id': first ? 'new' : 'old',
          'store_code': 'PST',
          'amount': 4000,
          'status': 'paid',
          'created_at': '2026-10-01T07:00:00Z',
          'matched': first,
          'return_due': first ? 2000 : 0,
        },
      ],
    });
  }
}

Widget _app(_Reports reports) => ProviderScope(
  retry: (_, _) => null,
  overrides: [
    paymentsAdminProvider.overrideWithValue(reports),
    backOfficeStoresProvider.overrideWith((ref) async => const []),
  ],
  child: MaterialApp(
    theme: AppTheme.light(),
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: const Scaffold(body: GatewayPaymentsScreen()),
  ),
);

void main() {
  testWidgets('full totals survive paging and filtering starts at page one', (
    tester,
  ) async {
    final reports = _Reports();
    await tester.pumpWidget(_app(reports));
    await tester.pumpAndSettle();
    void totals() {
      expect(find.text('Paid Rp 2.204.000 (551)'), findsOneWidget);
      expect(find.text('Without a sale Rp 4.000 (1)'), findsOneWidget);
      expect(find.text('To return to customers Rp 2.000 (1)'), findsOneWidget);
    }

    totals();
    expect(find.byKey(const Key('charge-new')), findsOneWidget);
    for (final direction in ['next', 'previous', 'next']) {
      await tester.tap(find.byKey(Key('gateway-$direction')));
      await tester.pumpAndSettle();
      totals();
    }
    expect(find.byKey(const Key('charge-old')), findsOneWidget);
    await tester.tap(find.byKey(const Key('gateway-unmatched')));
    await tester.pumpAndSettle();
    expect(reports.calls, [
      (false, null),
      (false, 'new'),
      (false, null),
      (false, 'new'),
      (true, null),
    ]);
    expect(find.byKey(const Key('gateway-previous')), findsNothing);
    totals();
  });

  testWidgets(
    'report errors hide totals and internal details until retry succeeds',
    (tester) async {
      final reports = _Reports()..fail = true;
      await tester.pumpWidget(_app(reports));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('gateway-paid-total')), findsNothing);
      expect(find.textContaining('internal report details'), findsNothing);
      reports.fail = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('gateway-paid-total')), findsOneWidget);
    },
  );
}
