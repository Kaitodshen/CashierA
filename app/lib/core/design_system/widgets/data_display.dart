import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';

/// The header of every page: title, subtitle, a status line and
/// actions. Actions move under the title below 720 px.
class PageHeader extends StatelessWidget {
  const new({
    required this.title,
    this.subtitle,
    this.status,
    this.actions = const [],
    super.key,
  });

  final String title;
  final String? subtitle;
  final Widget? status;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final texts = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(title, style: theme.textTheme.headlineLarge),
        if (subtitle != null) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            subtitle!,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: AppColors.textMuted,
            ),
          ),
        ],
        if (status != null) ...[const SizedBox(height: AppSpacing.sm), status!],
      ],
    );
    Widget buttons(WrapAlignment alignment) => Wrap(
      alignment: alignment,
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.sm,
      children: actions,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: LayoutBuilder(
        builder: (context, c) => c.maxWidth < 720 || actions.isEmpty
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  texts,
                  if (actions.isNotEmpty) ...[
                    const SizedBox(height: AppSpacing.lg),
                    buttons(WrapAlignment.start),
                  ],
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: texts),
                  const SizedBox(width: AppSpacing.lg),
                  Expanded(child: buttons(WrapAlignment.end)),
                ],
              ),
      ),
    );
  }
}

/// Tone of a status chip or stock bar.
enum StatusTone {
  success(AppColors.success, AppColors.successSoft, Color(0xFF14573A)),
  warning(AppColors.warning, AppColors.warningSoft, AppColors.warningText),
  error(AppColors.error, AppColors.errorSoft, AppColors.onErrorSoft),
  neutral(AppColors.textMuted, AppColors.panel, AppColors.textSecondary),
  primary(AppColors.primary, AppColors.primarySoft, AppColors.onPrimarySoft);

  new(this.color, this.soft, this.text);
  final Color color;
  final Color soft;
  final Color text;
}

/// A small label: Paid, Held, Low stock, QRIS, …
class StatusChip extends StatelessWidget {
  const new({
    required this.label,
    this.tone = StatusTone.neutral,
    this.textKey,
    super.key,
  });

  final String label;
  final StatusTone tone;

  /// Key of the label text, for tests that read it.
  final Key? textKey;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tone.soft,
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          label,
          key: textKey,
          style: TextStyle(
            fontFamily: AppFonts.label,
            fontWeight: FontWeight.w600,
            fontSize: 12,
            color: tone.text,
          ),
        ),
      ),
    );
  }
}

/// A thin stock-level bar.
class StockBar extends StatelessWidget {
  const new({required this.fraction, required this.tone, super.key});

  final double fraction;
  final StatusTone tone;

  double get clampedFraction => fraction.clamp(0, 1).toDouble();

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.pill),
      child: SizedBox(
        height: 4,
        child: LinearProgressIndicator(
          value: clampedFraction,
          color: tone.color,
          backgroundColor: AppColors.hairline,
        ),
      ),
    );
  }
}

/// Rupiah with fixed-width digits.
class MoneyText extends StatelessWidget {
  const new(this.amount, {this.style, super.key});

  final Money amount;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Text(
      amount.format(),
      style: (style ?? const TextStyle()).copyWith(
        fontFeatures: AppTypography.tabular,
      ),
    );
  }
}

/// Up to two initials of [name]; `?` when blank.
String initialsOf(String name) {
  final words = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  if (words.isEmpty) return '?';
  return words.take(2).map((w) => w.characters.first.toUpperCase()).join();
}

const List<Color> _avatarTints = [
  AppColors.primary,
  AppColors.info,
  AppColors.tertiaryContainer,
  AppColors.primaryHover,
];

/// A rounded square with the person's or product's initials.
class InitialsAvatar extends StatelessWidget {
  const new({required this.name, this.size = 48, super.key});

  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final tint = _avatarTints[name.trim().hashCode.abs() % _avatarTints.length];
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.3),
        color: tint,
      ),
      child: Text(
        initialsOf(name),
        style: TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: size * 0.38,
          color: AppColors.white,
        ),
      ),
    );
  }
}

/// The product picture. Without one, or when it cannot load (offline
/// terminals), the product's initials on a quiet fill.
class ProductThumb extends StatelessWidget {
  const new({
    required this.name,
    this.imageUrl,
    this.size = 96,
    this.fill = false,
    super.key,
  });

  final String name;
  final String? imageUrl;
  final double size;

  /// Fill the parent instead of a [size] square (product tiles).
  final bool fill;

  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: AppColors.panel,
      child: Center(
        child: Text(
          initialsOf(name),
          style: TextStyle(
            fontFamily: AppFonts.headline,
            fontWeight: FontWeight.w600,
            fontSize: fill ? 36 : size * 0.36,
            color: AppColors.primary,
          ),
        ),
      ),
    );
    final url = imageUrl;
    final picture = url == null || url.isEmpty
        ? fallback
        : Image.network(
            url,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            errorBuilder: (_, _, _) => fallback,
          );
    if (fill) return picture;
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.control),
      child: SizedBox.square(dimension: size, child: picture),
    );
  }
}

/// A small label over one figure.
class KpiCard extends StatelessWidget {
  const new({
    required this.label,
    required this.value,
    this.color = AppColors.text,
    this.valueKey,
    super.key,
  });

  final String label;
  final String value;
  final Color color;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return GlassCard(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.labelSmall?.copyWith(color: AppColors.textMuted),
          ),
          const SizedBox(height: AppSpacing.xs),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              key: valueKey,
              style: text.headlineLarge?.copyWith(
                color: color,
                fontFeatures: AppTypography.tabular,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A KPI card: label with its icon, value, optional change badge, footnote.
class StatCard extends StatelessWidget {
  const new({
    required this.icon,
    required this.label,
    required this.value,
    this.tint = AppColors.primary,
    this.badge,
    this.footnote,
    this.valueKey,
    super.key,
  });

  /// Key on the value text, for tests and screen readers.
  final Key? valueKey;
  final IconData icon;
  final String label;
  final String value;
  final Color tint;
  final String? badge;
  final String? footnote;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GlassCard(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: AppColors.textMuted,
                  ),
                ),
              ),
              if (badge != null) ...[
                StatusChip(label: badge!, tone: StatusTone.success),
                const SizedBox(width: AppSpacing.sm),
              ],
              Icon(icon, color: tint, size: 20),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          // A long amount gets smaller; it is never cut off.
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              key: valueKey,
              style: theme.textTheme.displaySmall?.copyWith(
                fontFeatures: AppTypography.tabular,
              ),
            ),
          ),
          if (footnote != null) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(
              footnote!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: AppColors.textMuted,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
