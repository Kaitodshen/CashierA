import 'package:cashiera/core/design_system/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final theme = AppTheme.light();

  test('palette and fonts follow the register design', () {
    expect(theme.brightness, Brightness.light);
    expect(theme.colorScheme.primary, const Color(0xFF005E96));
    expect(theme.colorScheme.secondary, const Color(0xFF1F7A4D));
    expect(theme.colorScheme.error, const Color(0xFFBA1A1A));
    expect(theme.colorScheme.onSurface, const Color(0xFF181C20));
    expect(theme.textTheme.bodyMedium!.fontFamily, 'Public Sans');
    expect(theme.textTheme.labelLarge!.fontFamily, 'Public Sans');
    expect(theme.textTheme.headlineLarge!.fontFamily, 'Outfit');
    // The page background is painted by AppBackground, not the scaffold.
    expect(theme.scaffoldBackgroundColor, Colors.transparent);
  });

  test('buttons keep 48 dp touch targets and are pills', () {
    final style = theme.filledButtonTheme.style!;
    expect(style.minimumSize!.resolve({}), const Size(48, 48));
    expect(style.shape!.resolve({}), isA<StadiumBorder>());
  });
}
