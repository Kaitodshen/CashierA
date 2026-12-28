import 'package:cashiera/app/access.dart';
import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/app/shell/sidebar.dart';
import 'package:cashiera/app/shell/terminal_nav.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/l10n/app_language.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/pos_home/presentation/widgets/terminal_status_chip.dart';
import 'package:cashiera/features/sell/presentation/cart_panel.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

IconData _icon(TerminalSection s) => switch (s) {
  TerminalSection.register => Icons.storefront_outlined,
  TerminalSection.held => Icons.pause_circle_outline,
  TerminalSection.history => Icons.receipt_long_outlined,
  TerminalSection.overview => Icons.account_balance_wallet_outlined,
  TerminalSection.catalog => Icons.inventory_2_outlined,
  TerminalSection.members => Icons.loyalty_outlined,
  TerminalSection.settings => Icons.settings_outlined,
};

String _label(AppLocalizations l10n, TerminalSection s, {bool short = false}) =>
    switch (s) {
      TerminalSection.register =>
        short ? l10n.navRegisterShort : l10n.navRegister,
      TerminalSection.held => short ? l10n.navHeldShort : l10n.navHeld,
      TerminalSection.history => short ? l10n.navHistoryShort : l10n.navHistory,
      TerminalSection.overview => l10n.railShift,
      TerminalSection.catalog => l10n.railStock,
      TerminalSection.members => l10n.sectionMembers,
      TerminalSection.settings => l10n.sectionSettings,
    };

/// The frame of every terminal screen after PIN login: the five-item
/// sidebar (bottom bar on phones) and the top bar with Tables, Held Orders,
/// Kitchen, Lock and the sync status.
class TerminalShell extends StatefulWidget {
  const new({required this.child, super.key});

  final Widget child;

  @override
  State<TerminalShell> createState() => _TerminalShellState();
}

class _TerminalShellState extends State<TerminalShell> {
  @override
  Widget build(BuildContext context) {
    final location = GoRouterState.of(context).matchedLocation;
    final section = terminalSectionFor(
      location,
      held: GoRouterState.of(context).uri.queryParameters['tab'] == 'held',
    );
    final wide = context.isWide;

    return _PayShortcut(
      active: location == AppRoutes.sell,
      child: wide
          ? _wide(context, location, section)
          : _narrow(location, section),
    );
  }

  Widget _narrow(String location, TerminalSection? section) => Scaffold(
    body: Column(
      children: [
        _TopBar(location: location, compact: true),
        Expanded(child: _withoutTopPadding(context, widget.child)),
      ],
    ),
    bottomNavigationBar: _BottomBar(section: section),
  );

  Widget _wide(
    BuildContext context,
    String location,
    TerminalSection? section,
  ) {
    return Scaffold(
      body: Column(
        children: [
          _TopBar(location: location, compact: false),
          Expanded(
            child: _withoutTopPadding(
              context,
              Row(
                children: [
                  _TerminalSidebar(section: section),
                  Expanded(
                    child: MediaQuery.removePadding(
                      context: context,
                      removeTop: true,
                      removeLeft: true,
                      child: widget.child,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The top bar already pads for the status bar; what is below must not add
/// it again.
Widget _withoutTopPadding(BuildContext context, Widget child) =>
    MediaQuery.removePadding(context: context, removeTop: true, child: child);

/// F12 on Register opens payment, with the same rule as the Pay button.
/// It sits above the top bar, where the scan field usually has focus.
class _PayShortcut extends ConsumerWidget {
  const new({required this.active, required this.child});

  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!active) return child;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f12): () {
          if (canStartPayment(ref, context.l10n)) {
            context.go(ref.read(tenderChoiceProvider.notifier).route());
          }
        },
      },
      child: child,
    );
  }
}

class _TerminalSidebar extends ConsumerWidget {
  const new({required this.section});

  final TerminalSection? section;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final held = ref.watch(heldOrdersProvider).value?.length ?? 0;
    final staff = ref.watch(sessionControllerProvider).value?.staff;
    final low = ref.watch(lowStockProvider).value ?? 0;
    return AppSidebar(
      collapsed: true,
      items: [
        for (final s in TerminalSection.values)
          if (staff != null && canOpenTerminal(staff, s.route))
            SidebarItem(
              key: Key('terminal-nav-${s.name}'),
              icon: _icon(s),
              label: _label(l10n, s),
              shortLabel: _label(l10n, s, short: true),
              badge: switch (s) {
                TerminalSection.held => heldBadge(held),
                TerminalSection.catalog => heldBadge(low),
                _ => '',
              },
              alert: s == TerminalSection.catalog,
              selected: s == section,
              collapsed: true,
              onTap: () => context.go(s.route),
            ),
      ],
    );
  }
}

class _TopBar extends ConsumerWidget {
  const new({required this.location, required this.compact});

  final String location;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final session = ref.watch(sessionControllerProvider).value;
    final config = ref.watch(posConfigProvider).value;
    final held = ref.watch(heldOrdersProvider).value?.length ?? 0;
    final staff = session?.staff;
    final sell = staff != null && canOpenTerminal(staff, AppRoutes.sell);
    final fnb = config?.fnbMode ?? false;
    final kitchen = fnb && (staff?.can('kitchen.view') ?? false);
    final storeName = config?.storeName ?? session?.store?.store.name;
    final badge = heldBadge(held);
    final shift = ref.watch(openShiftProvider).value;
    final opened = shift == null
        ? null
        : config?.localTime(shift.openedAt) ?? shift.openedAt.toLocal();
    final terminal = [
      if (session?.device case final d?) l10n.posTerminal(d.deviceCode),
      if (opened != null)
        '${l10n.shiftTitle} ${DateFormat.Hm().format(opened)}',
    ].join(' · ');

    void lock() => ref.read(sessionControllerProvider.notifier).lock();

    final english = Localizations.localeOf(context).languageCode == 'en';
    void switchLanguage() => ref
        .read(appLanguageRepositoryProvider)
        .set(english ? 'id' : 'en')
        .ignore();
    final languagePill = Tooltip(
      message: l10n.languageSwitch,
      child: GlassPill(
        key: const Key('terminal-language'),
        onTap: switchLanguage,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.translate),
            const SizedBox(width: AppSpacing.sm),
            Text(english ? 'EN' : 'ID'),
          ],
        ),
      ),
    );
    final kitchenPill = GlassPill(
      key: const Key('terminal-kitchen'),
      onTap: () => context.go(AppRoutes.kitchen),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.soup_kitchen_outlined),
          const SizedBox(width: AppSpacing.sm),
          Text(l10n.shellKitchen),
        ],
      ),
    );
    final tablesPill = GlassPill(
      key: const Key('terminal-tables'),
      onTap: () => context.go(AppRoutes.tables),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.table_restaurant_outlined),
          const SizedBox(width: AppSpacing.sm),
          Text(l10n.navTables),
        ],
      ),
    );
    final lockPill = GlassPill(
      key: const Key('terminal-lock'),
      onTap: lock,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.lock_outline),
          const SizedBox(width: AppSpacing.sm),
          Text(l10n.shellLock),
        ],
      ),
    );

    return Container(
      decoration: const BoxDecoration(
        color: AppColors.white,
        border: Border(bottom: BorderSide(color: AppColors.hairline)),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.sm,
          ),
          child: LayoutBuilder(
            builder: (context, c) {
              // Under 900 px the pills fold into one menu.
              final roomy = c.maxWidth >= 900;
              return Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: AppColors.primary,
                      borderRadius: BorderRadius.circular(AppRadius.control),
                    ),
                    child: const Icon(
                      Icons.point_of_sale,
                      color: AppColors.white,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            if (roomy) ...[
                              Text(
                                l10n.appTitle,
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineSmall,
                              ),
                              const SizedBox(width: AppSpacing.sm),
                              Flexible(
                                child: StatusChip(
                                  label: storeName ?? l10n.shellRetailPos,
                                  tone: StatusTone.primary,
                                ),
                              ),
                            ] else
                              Expanded(
                                child: Text(
                                  storeName ?? l10n.shellRetailPos,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.titleMedium
                                      ?.copyWith(fontFamily: AppFonts.headline),
                                ),
                              ),
                          ],
                        ),
                        if (terminal.isNotEmpty || staff != null)
                          Text(
                            roomy
                                ? terminal
                                : [?staff?.fullName, terminal].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.monoSmall.copyWith(
                              color: AppColors.textMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.md),
                  if (roomy) ...[
                    if (fnb && sell) ...[
                      tablesPill,
                      const SizedBox(width: AppSpacing.sm),
                    ],
                    if (kitchen) ...[
                      kitchenPill,
                      const SizedBox(width: AppSpacing.sm),
                    ],
                    languagePill,
                    const SizedBox(width: AppSpacing.sm),
                  ] else ...[
                    // Held orders stays one tap away on narrow screens.
                    if (sell) _HeldIconButton(badge: badge),
                    _OverflowMenu(
                      tables: fnb && sell,
                      sync:
                          staff != null &&
                          canOpenTerminal(staff, AppRoutes.sync),
                      kitchen: kitchen,
                      onLock: lock,
                      onLanguage: switchLanguage,
                    ),
                  ],
                  // Always shown: it also keeps the outbox draining.
                  if (roomy) ...[
                    const TerminalStatusChip(),
                    if (staff != null) ...[
                      const SizedBox(width: AppSpacing.sm),
                      GlassPill(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.person_outline),
                            const SizedBox(width: AppSpacing.sm),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 140),
                              child: Text(
                                staff.fullName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(width: AppSpacing.sm),
                    lockPill,
                  ] else if (compact)
                    const TerminalStatusChip(short: true)
                  else
                    const Flexible(child: TerminalStatusChip()),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _HeldIconButton extends StatelessWidget {
  const new({required this.badge});

  final String badge;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      key: const Key('terminal-held-orders'),
      tooltip: context.l10n.shellHeldOrders,
      onPressed: () => context.go(AppRoutes.ordersHeld),
      icon: Badge(
        isLabelVisible: badge.isNotEmpty,
        label: Text(badge),
        backgroundColor: AppColors.tertiaryContainer,
        textColor: AppColors.onTertiaryContainer,
        child: const Icon(Icons.pause_circle_outline, color: AppColors.text),
      ),
    );
  }
}

class _OverflowMenu extends StatelessWidget {
  const new({
    required this.tables,
    required this.kitchen,
    required this.sync,
    required this.onLock,
    required this.onLanguage,
  });

  final bool tables;
  final bool kitchen;
  final bool sync;
  final VoidCallback onLock;
  final VoidCallback onLanguage;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return PopupMenuButton<String>(
      key: const Key('terminal-more'),
      tooltip: l10n.shellMore,
      icon: const Icon(Icons.more_vert, color: AppColors.text),
      onSelected: (v) => switch (v) {
        'tables' => context.go(AppRoutes.tables),
        'kitchen' => context.go(AppRoutes.kitchen),
        'sync' => context.go(AppRoutes.sync),
        'language' => onLanguage(),
        _ => onLock(),
      },
      itemBuilder: (_) => [
        if (tables)
          PopupMenuItem(
            key: const Key('terminal-tables'),
            value: 'tables',
            child: Text(l10n.navTables),
          ),
        if (kitchen)
          PopupMenuItem(
            key: const Key('terminal-kitchen'),
            value: 'kitchen',
            child: Text(l10n.shellKitchen),
          ),
        if (sync) PopupMenuItem(value: 'sync', child: Text(l10n.posOpenSync)),
        PopupMenuItem(
          key: const Key('terminal-language'),
          value: 'language',
          child: Text(l10n.languageSwitch),
        ),
        PopupMenuItem(
          key: const Key('terminal-lock'),
          value: 'lock',
          child: Text(l10n.shellLock),
        ),
      ],
    );
  }
}

class _BottomBar extends ConsumerWidget {
  const new({required this.section});

  final TerminalSection? section;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final staff = ref.watch(sessionControllerProvider).value?.staff;
    final items = phoneSections
        .where((s) => staff != null && canOpenTerminal(staff, s.route))
        .toList();
    if (items.length < 2) return const SizedBox.shrink();
    return NavigationBar(
      key: const Key('terminal-bottom-bar'),
      selectedIndex: items.contains(section) ? items.indexOf(section!) : 0,
      onDestinationSelected: (i) => context.go(items[i].route),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      destinations: [
        for (final s in items)
          NavigationDestination(
            key: Key('terminal-nav-${s.name}'),
            icon: Icon(_icon(s)),
            label: _label(l10n, s, short: true),
          ),
      ],
    );
  }
}
