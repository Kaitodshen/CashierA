import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/app/router.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/till_harness.dart';

void main() {
  for (final size in const [
    Size(820, 1180),
    Size(1180, 820),
    Size(1024, 1366),
    Size(1366, 1024),
  ]) {
    testWidgets('iPad layout $size navigation, shift and PIN', (t) async {
      expect(defaultTargetPlatform.name, 'iOS');
      final (_, c) = await openTill(t, size);
      expect(t.takeException(), isNull);
      for (final entry in {
        'catalog': AppRoutes.catalog,
        'members': AppRoutes.customers,
        'settings': AppRoutes.printer,
        'overview': AppRoutes.shift,
        'register': AppRoutes.sell,
      }.entries) {
        await tapKey(t, 'terminal-nav-${entry.key}');
        expect(c.read(routerProvider).state.matchedLocation, entry.value);
        expect(t.takeException(), isNull, reason: entry.key);
      }
      if (find.byKey(const Key('terminal-more')).evaluate().isNotEmpty) {
        await tapKey(t, 'terminal-more');
      }
      await tapKey(t, 'terminal-lock');
      expect(c.read(routerProvider).state.matchedLocation, AppRoutes.lock);
      await tapKey(t, 'staff-e-eko');
      expect(t.takeException(), isNull);
      await finish(t);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
}
