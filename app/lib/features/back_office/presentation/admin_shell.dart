import 'package:cashiera/app/access.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/config/desk.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/back_office/presentation/account_security.dart';
import 'package:cashiera/features/back_office/presentation/admin_nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

const adminInk = Color(0xFF112336);
const adminGreen = Color(0xFF076853);
const adminPaper = Color(0xFFF3F5FA);
const adminMint = Color(0xFFACFFE2);

InputDecorationThemeData adminFields(ThemeData theme) =>
    theme.inputDecorationTheme.copyWith(
      fillColor: const Color(0xFFF8FAFC),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFFCBD6E1)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: adminGreen, width: 2),
      ),
    );

class AdminBrand extends StatelessWidget {
  const new({super.key});
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: adminMint,
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Icon(Icons.storefront_rounded, color: adminInk),
      ),
      const SizedBox(width: 12),
      const Flexible(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text.rich(
            TextSpan(
              text: 'Cashier',
              children: [
                TextSpan(
                  text: 'A',
                  style: TextStyle(color: adminMint),
                ),
              ],
            ),
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w800,
              letterSpacing: -.8,
              color: Colors.white,
            ),
          ),
        ),
      ),
    ],
  );
}

IconData _icon(AdminSection s) => switch (s) {
  AdminSection.overview => Icons.space_dashboard_outlined,
  AdminSection.catalog => Icons.inventory_2_outlined,
  AdminSection.sales => Icons.sell_outlined,
  AdminSection.members => Icons.people_outline_rounded,
  AdminSection.settings => Icons.tune_rounded,
};

class AdminShell extends ConsumerWidget {
  const new({required this.child, this.principal, super.key});
  final Widget child;
  final Principal? principal;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final here = adminLocate(GoRouterState.of(context).matchedLocation);
    final wide = MediaQuery.sizeOf(context).width >= 960;
    final user = principal;
    final theme = Theme.of(context);
    final title = adminTabs(here.section)[here.tab].label(l);
    List<AdminTab> visible(AdminSection s) =>
        adminTabs(s)
            .where((t) => user == null || canOpenAdmin(user, t.route))
            .toList();
    final tabs = visible(here.section);
    Widget menu() => Material(
      color: adminInk,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.only(left: 12, bottom: 32),
                child: AdminBrand(),
              ),
              const Padding(
                padding: EdgeInsets.only(left: 14, bottom: 14),
                child: Text(
                  'BACK OFFICE',
                  style: TextStyle(
                    color: Color(0xFFA4BCD1),
                    letterSpacing: 2,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Expanded(
                child: ListView(
                  padding: EdgeInsets.zero,
                  children: [
                    for (final s in AdminSection.values)
                      if (visible(s).isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 7),
                          child: ListTile(
                            key: Key('admin-nav-${s.name}'),
                            selected: s == here.section,
                            selectedColor: adminInk,
                            selectedTileColor: adminMint,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            textColor: Colors.white,
                            iconColor: const Color(0xFFB6C7DB),
                            leading: Icon(_icon(s), size: 22),
                            title: Text(
                              adminSectionLabel(l, s),
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                            ),
                            onTap: () {
                              if (!wide) Navigator.of(context).pop();
                              context.go(visible(s).first.route);
                            },
                          ),
                        ),
                    if (deskValue('url') != null)
                      const ListTile(
                        leading: Icon(
                          Icons.tablet_mac_rounded,
                          color: adminMint,
                        ),
                        title: Text(
                          'iPad & AltServer',
                          style: TextStyle(color: Colors.white),
                        ),
                        onTap: openDesk,
                      ),
                  ],
                ),
              ),
              if (user != null) ...[
                const Divider(color: Color(0xFF35475A)),
                const SizedBox(height: 10),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  leading: const CircleAvatar(
                    backgroundColor: Color(0xFF254155),
                    child: Icon(Icons.person_outline, color: adminMint),
                  ),
                  title: Text(
                    user.fullName ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  subtitle: Text(
                    user.roleName ?? '',
                    style: const TextStyle(color: Color(0xFFB6C7DB)),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    final content = Column(
      children: [
        Material(
          color: Colors.white,
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: wide ? 28 : 8,
                    vertical: 14,
                  ),
                  child: Row(
                    children: [
                      if (!wide)
                        Builder(
                          builder: (ctx) => IconButton(
                            key: const Key('admin-drawer-button'),
                            onPressed: () => Scaffold.of(ctx).openDrawer(),
                            icon: const Icon(Icons.menu_rounded),
                          ),
                        ),
                      Expanded(
                        child: Text(
                          title,
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: wide ? 24 : 19,
                            fontWeight: FontWeight.w800,
                            color: adminInk,
                            letterSpacing: -.6,
                          ),
                        ),
                      ),
                      if (user != null)
                        IconButton(
                          tooltip: 'Autentikator',
                          onPressed: () => enableMfa(context, ref),
                          icon: const Icon(Icons.shield_outlined),
                        ),
                      IconButton(
                        key: const Key('sign-out'),
                        tooltip: l.adminSignOut,
                        onPressed: () => ref
                            .read(sessionControllerProvider.notifier)
                            .signOut(),
                        icon: const Icon(Icons.logout_rounded),
                      ),
                    ],
                  ),
                ),
                if (tabs.length > 1)
                  SizedBox(
                    height: 46,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.symmetric(horizontal: wide ? 24 : 12),
                      children: [
                        for (final tab in tabs)
                          InkWell(
                            key: Key('admin-tab-${tab.route}'),
                            onTap: () => context.go(tab.route),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                border: Border(
                                  bottom: BorderSide(
                                    width: 3,
                                    color:
                                        tab == adminTabs(here.section)[here.tab]
                                        ? adminGreen
                                        : Colors.transparent,
                                  ),
                                ),
                              ),
                              child: Text(
                                tab.label(l),
                                style: TextStyle(
                                  color:
                                      tab == adminTabs(here.section)[here.tab]
                                      ? adminGreen
                                      : AppColors.textMuted,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: true,
            removeLeft: wide,
            child: AdminSurfaces(child: child),
          ),
        ),
      ],
    );
    return Theme(
      data: theme.copyWith(
        scaffoldBackgroundColor: adminPaper,
        colorScheme: theme.colorScheme.copyWith(
          primary: adminGreen,
          primaryContainer: adminMint,
          secondary: adminGreen,
          surfaceContainerHighest: adminPaper,
        ),
        inputDecorationTheme: adminFields(theme),
      ),
      child: Scaffold(
        backgroundColor: adminPaper,
        drawer: wide
            ? null
            : Drawer(
                backgroundColor: adminInk,
                child: Material(type: MaterialType.transparency, child: menu()),
              ),
        body: Row(
          children: [
            if (wide)
              SizedBox(
                width: 244,
                child: Material(color: adminInk, child: menu()),
              ),
            Expanded(child: content),
          ],
        ),
      ),
    );
  }
}
