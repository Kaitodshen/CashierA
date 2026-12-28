import 'dart:ui' show ImageFilter;

import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/visual_effects.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The fill of a surface. The names go back to the earlier glass design;
/// surfaces are now plain and opaque.
enum GlassLevel {
  subtle(AppColors.panel),
  regular(AppColors.white),
  solid(AppColors.white);

  new(this.color);
  final Color color;
}

/// The back office uses flat, bordered cards instead of terminal shadows.
class AdminSurfaces extends InheritedWidget {
  const new({required super.child, super.key});
  @override
  bool updateShouldNotify(AdminSurfaces oldWidget) => false;
}

/// A flat white surface with a hairline edge.
class GlassCard extends StatelessWidget {
  const new({
    required this.child,
    this.level = GlassLevel.regular,
    this.padding = const EdgeInsets.all(AppSpacing.xl),
    this.radius = AppRadius.card,
    this.onTap,
    super.key,
  });

  final Widget child;
  final GlassLevel level;
  final EdgeInsetsGeometry padding;
  final double radius;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final admin =
        context.dependOnInheritedWidgetOfExactType<AdminSurfaces>() != null;
    final content = Padding(padding: padding, child: child);
    // A Material, so that list tiles and ink inside show on the card's fill.
    return Material(
      color: admin ? Colors.white : level.color,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(admin ? 16 : radius),
        side: const BorderSide(color: AppColors.hairline),
      ),
      child: onTap == null ? content : InkWell(onTap: onTap, child: content),
    );
  }
}

/// The fill and edge of a surface, for widgets that draw their own box.
BoxDecoration glassDecoration({
  GlassLevel level = GlassLevel.regular,
  double radius = AppRadius.card,
}) => BoxDecoration(
  color: level.color,
  borderRadius: BorderRadius.circular(radius),
  border: Border.all(color: AppColors.hairline),
);

/// A quiet top-bar button for status and quick actions (Held Orders, Lock, …).
class GlassPill extends StatelessWidget {
  const new({required this.child, this.tint, this.onTap, super.key});

  final Widget child;

  /// Text and icon colour; defaults to the body text colour.
  final Color? tint;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(AppRadius.pill);
    final color = tint ?? AppColors.text;
    final pill = Container(
      height: 40,
      decoration: BoxDecoration(
        color: AppColors.panel,
        borderRadius: shape,
        border: Border.all(color: AppColors.hairline),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        child: IconTheme.merge(
          data: IconThemeData(color: color, size: 18),
          child: DefaultTextStyle.merge(
            style: TextStyle(
              fontFamily: AppFonts.label,
              fontWeight: FontWeight.w600,
              fontSize: 13,
              color: color,
            ),
            child: Center(widthFactor: 1, child: child),
          ),
        ),
      ),
    );
    if (onTap == null) return pill;
    // 40 dp high inside a 48 dp hit area.
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: shape,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AppSizes.minTouch),
          child: Center(widthFactor: 1, child: pill),
        ),
      ),
    );
  }
}

/// Real blur behind [child] while visual effects are on; otherwise [child]
/// unchanged.
class GlassBlur extends ConsumerWidget {
  const new({required this.child, required this.borderRadius, super.key});

  final Widget child;
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(visualEffectsProvider).value ?? true;
    if (!on) return child;
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 6, sigmaY: 6),
        child: child,
      ),
    );
  }
}

/// A dialog. The page behind it is blurred while visual effects are on.
class GlassDialog extends StatelessWidget {
  const new({
    required this.title,
    required this.content,
    this.actions = const [],
    super.key,
  });

  final Widget title;
  final Widget content;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final dialog = Dialog(
      // Forms read best at a phone-like width, even on a wide terminal.
      constraints: const BoxConstraints(maxWidth: 560),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DefaultTextStyle.merge(
              style: Theme.of(context).textTheme.headlineMedium,
              child: title,
            ),
            const SizedBox(height: AppSpacing.lg),
            Flexible(child: content),
            if (actions.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.xl),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                children: actions,
              ),
            ],
          ],
        ),
      ),
    );
    return Stack(
      children: [
        // Taps beside the dialog still reach the barrier.
        const Positioned.fill(
          child: IgnorePointer(
            child: GlassBlur(
              borderRadius: BorderRadius.zero,
              child: SizedBox.expand(),
            ),
          ),
        ),
        dialog,
      ],
    );
  }
}

/// A bottom sheet in the style of the cards.
Future<T?> showGlassSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool useRootNavigator = false,
  bool showDragHandle = false,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useRootNavigator: useRootNavigator,
    showDragHandle: showDragHandle,
    builder: (context) => SafeArea(top: false, child: builder(context)),
  );
}
