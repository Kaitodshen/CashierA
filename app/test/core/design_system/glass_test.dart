import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/design_system/visual_effects.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('GlassBlur blurs only while visual effects are on', (t) async {
    for (final on in [true, false]) {
      await t.pumpWidget(
        ProviderScope(
          key: ValueKey(on),
          overrides: [
            visualEffectsProvider.overrideWith((ref) => Stream.value(on)),
          ],
          child: const MaterialApp(
            home: GlassBlur(
              borderRadius: BorderRadius.zero,
              child: SizedBox(width: 10, height: 10),
            ),
          ),
        ),
      );
      await t.pump();
      expect(find.byType(BackdropFilter), on ? findsOneWidget : findsNothing);
    }
  });

  test('visual effects default on and persist off', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = VisualEffectsRepository(db);
    expect(await repo.watch().first, isTrue);
    await repo.set(enabled: false);
    expect(await repo.watch().first, isFalse);
    await repo.set(enabled: true);
    expect(await repo.watch().first, isTrue);
  });

  test('surfaces are opaque and flat', () {
    for (final level in GlassLevel.values) {
      final box = glassDecoration(level: level);
      expect(box.color!.a, 1);
      expect(box.boxShadow, isNull);
    }
  });

  testWidgets('GlassDialog blurs the page and still closes from outside', (
    t,
  ) async {
    await t.pumpWidget(
      ProviderScope(
        overrides: [
          visualEffectsProvider.overrideWith((ref) => Stream.value(true)),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) =>
                    const GlassDialog(title: Text('t'), content: Text('c')),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsOneWidget);
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(find.byType(GlassDialog), findsNothing);
  });

  testWidgets('the whole GlassCard is tappable, not just its content', (
    t,
  ) async {
    var taps = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Row(
          children: [
            Expanded(
              child: GlassCard(
                key: const Key('wide'),
                onTap: () => taps++,
                child: const Text('x'),
              ),
            ),
          ],
        ),
      ),
    );
    final rect = t.getRect(find.byKey(const Key('wide')));
    await t.tapAt(rect.centerRight - const Offset(8, 0));
    expect(taps, 1);
  });

  testWidgets('GlassCard is tappable only with onTap', (t) async {
    var taps = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            GlassCard(onTap: () => taps++, child: const Text('tap me')),
            const GlassCard(level: GlassLevel.solid, child: Text('static')),
          ],
        ),
      ),
    );
    await t.tap(find.text('tap me'));
    expect(taps, 1);
    expect(
      find.ancestor(of: find.text('static'), matching: find.byType(InkWell)),
      findsNothing,
    );
  });
}
