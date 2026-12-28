import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:flutter/material.dart';

/// Sidebar widths of both shells.
abstract final class SidebarWidth {
  static const expanded = 240.0;
  static const collapsed = 80.0;
}

/// The CashierA logo tile at the top of a sidebar.
class LogoTile extends StatelessWidget {
  const new({required this.collapsed, this.trailing, super.key});

  final bool collapsed;

  /// The collapse toggle, shown to the right when expanded.
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final tile = Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.control),
        color: AppColors.primary,
      ),
      child: const Icon(Icons.point_of_sale, color: AppColors.white),
    );
    if (collapsed) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [tile, ?trailing],
      );
    }
    return Row(
      children: [
        tile,
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.appTitle,
                style: const TextStyle(
                  fontFamily: AppFonts.headline,
                  fontWeight: FontWeight.w600,
                  fontSize: 18,
                  color: AppColors.text,
                ),
              ),
              Text(
                l10n.shellTagline,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontFamily: AppFonts.label,
                  fontWeight: FontWeight.w500,
                  fontSize: 12,
                  color: AppColors.textMuted,
                ),
              ),
            ],
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// One sidebar destination; the selected one is blue. In the rail the label
/// sits under the icon.
class SidebarItem extends StatelessWidget {
  const new({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    required this.collapsed,
    this.shortLabel,
    this.badge = '',
    this.alert = false,
    super.key,
  });

  final IconData icon;
  final String label;

  /// For the narrow rail; defaults to [label].
  final String? shortLabel;

  /// A count in the corner of the rail item; empty for none.
  final String badge;

  /// The badge warns (red) instead of only counting.
  final bool alert;
  final bool selected;
  final VoidCallback onTap;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppColors.white : AppColors.textSecondary;
    final radius = BorderRadius.circular(AppRadius.control);
    final item = AnimatedContainer(
      duration: AppMotion.fast,
      decoration: BoxDecoration(
        borderRadius: radius,
        color: selected ? AppColors.primary : null,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: collapsed
              ? SizedBox(
                  height: 56,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Badge(
                        isLabelVisible: badge.isNotEmpty,
                        label: Text(badge),
                        backgroundColor: alert
                            ? AppColors.errorSoft
                            : AppColors.tertiaryContainer,
                        textColor: alert
                            ? AppColors.onErrorSoft
                            : AppColors.onTertiaryContainer,
                        child: Icon(icon, color: color, size: 24),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          shortLabel ?? label,
                          maxLines: 1,
                          style: TextStyle(
                            fontFamily: AppFonts.label,
                            fontWeight: FontWeight.w600,
                            fontSize: 12,
                            color: color,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              : SizedBox(
                  height: AppSizes.minTouch,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.lg,
                    ),
                    child: Row(
                      children: [
                        Icon(icon, color: color, size: 22),
                        const SizedBox(width: AppSpacing.md),
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: AppFonts.label,
                              fontWeight: FontWeight.w600,
                              fontSize: 15,
                              color: color,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: collapsed ? Tooltip(message: label, child: item) : item,
    );
  }
}

/// The sidebar frame: logo, destinations, and a footer card.
class AppSidebar extends StatelessWidget {
  const new({
    required this.collapsed,
    required this.items,
    this.toggle,
    this.footer,
    super.key,
  });

  final bool collapsed;
  final List<Widget> items;
  final Widget? toggle;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final width = collapsed ? SidebarWidth.collapsed : SidebarWidth.expanded;
    return AnimatedContainer(
      duration: AppMotion.normal,
      width: width,
      decoration: const BoxDecoration(
        color: AppColors.white,
        border: Border(right: BorderSide(color: AppColors.hairline)),
      ),
      clipBehavior: Clip.hardEdge,
      // Laid out at its final width: the edge slides over the content.
      child: OverflowBox(
        alignment: Alignment.centerLeft,
        minWidth: width,
        maxWidth: width,
        child: SafeArea(
          right: false,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: collapsed ? AppSpacing.sm : AppSpacing.md,
              vertical: AppSpacing.lg,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!collapsed) ...[
                  LogoTile(collapsed: collapsed, trailing: toggle),
                  const SizedBox(height: AppSpacing.xl),
                ],
                Expanded(child: ListView(children: items)),
                if (footer != null && !collapsed) footer!,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The footer card of a sidebar: status dot, a title and a subtitle.
class SidebarFooterCard extends StatelessWidget {
  const new({
    required this.title,
    required this.subtitle,
    required this.online,
    super.key,
  });

  final String title;
  final String subtitle;
  final bool online;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: online ? AppColors.success : AppColors.error,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: AppFonts.label,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                    color: AppColors.text,
                  ),
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: AppFonts.label,
                    fontSize: 12,
                    color: AppColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
          Icon(
            online ? Icons.wifi : Icons.wifi_off,
            size: 18,
            color: online ? AppColors.success : AppColors.error,
          ),
        ],
      ),
    );
  }
}
