import 'package:flutter/widgets.dart';

/// Colors of the CashierA register design (cloverleaf_pos_pro.html): cerulean
/// blue on white cards over a very light blue ground.
abstract final class AppColors {
  static const primary = Color(0xFF005E96);
  static const primaryHover = Color(0xFF0277BD);

  /// Selected and informative pills.
  static const primarySoft = Color(0xFFC0DDFE);
  static const onPrimarySoft = Color(0xFF183652);

  /// Discounts and the held-orders count.
  static const tertiary = Color(0xFF7F4F00);
  static const tertiaryContainer = Color(0xFFA06500);
  static const onTertiaryContainer = Color(0xFFFFF7F1);

  static const success = Color(0xFF1F7A4D);
  static const successSoft = Color(0xFFD8EEDF);
  static const warning = Color(0xFFA06500);
  static const warningSoft = Color(0xFFFFEBCF);
  static const warningText = Color(0xFF7F4F00);
  static const error = Color(0xFFBA1A1A);
  static const errorSoft = Color(0xFFFFDAD6);
  static const onErrorSoft = Color(0xFF93000A);

  /// In-between states (in transit, ordered, cleaning).
  static const info = Color(0xFF45617D);

  static const text = Color(0xFF181C20);
  static const Color textStrong = text;
  static const textSecondary = Color(0xFF404751);
  static const textMuted = Color(0xFF404751);

  static const hairline = Color(0xFFC0C7D2);

  static const ground = Color(0xFFF7F9FF);

  /// Quiet fills inside a card: rows, pills, picture backgrounds.
  static const panel = Color(0xFFF1F3FA);
  static const panelHigh = Color(0xFFE6E8EE);

  static const white = Color(0xFFFFFFFF);
}

abstract final class AppSpacing {
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 24.0;
  static const xxl = 32.0;
}

abstract final class AppRadius {
  static const card = 16.0;
  static const tile = 16.0;
  static const control = 12.0;
  static const small = 4.0;
  static const pill = 999.0;
}

abstract final class AppMotion {
  static const fast = Duration(milliseconds: 150);
  static const normal = Duration(milliseconds: 250);
}

abstract final class AppFonts {
  /// Titles, totals and prices.
  static const headline = 'Outfit';
  static const body = 'Public Sans';
  static const String label = body;

  /// Codes, quantities and small amounts.
  static const mono = 'Fira Code';
}

abstract final class AppTypography {
  /// Money, quantities and codes line up in columns.
  static const tabular = [FontFeature.tabularFigures()];

  static const mono = TextStyle(
    fontFamily: AppFonts.mono,
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w500,
    fontFeatures: tabular,
  );
  static const monoSmall = TextStyle(
    fontFamily: AppFonts.mono,
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w500,
    fontFeatures: tabular,
  );
}

abstract final class AppSizes {
  /// Minimum touch target (dp).
  static const minTouch = 48.0;

  /// Widths at or above this use the wide layouts (sidebar, split views).
  static const splitBreakpoint = 600.0;
}

extension BreakpointContext on BuildContext {
  bool get isWide => MediaQuery.sizeOf(this).width >= AppSizes.splitBreakpoint;
}
