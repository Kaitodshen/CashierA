import 'dart:async';
import 'dart:math' show max;

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/app/shell/terminal_search.dart';
import 'package:cashiera/app/shell/terminal_search_field.dart';
import 'package:cashiera/core/catalog/catalog_item.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/buttons.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/empty_state.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/inputs.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/money_input.dart';
import 'package:cashiera/core/pos/pos_services.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/printing/print_actions.dart';
import 'package:cashiera/features/sell/presentation/cart_panel.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

/// Below this content width the bill moves into a sheet behind a bottom bar.
/// Measured inside the terminal shell, next to the sidebar.
const _twoPaneWidth = 760.0;

/// Category filter value for the store's favorites.
const favoritesFilter = '__favorites__';

final sellQueryProvider =
    NotifierProvider<SellQuery, ({String search, String? categoryId})>(
      SellQuery.new,
    );

class SellQuery extends Notifier<({String search, String? categoryId})> {
  @override
  ({String search, String? categoryId}) build() =>
      (search: '', categoryId: null);

  void setSearch(String value) =>
      state = (search: value, categoryId: state.categoryId);

  void setCategory(String? id) =>
      state = (search: state.search, categoryId: id);
}

final StreamProvider<List<CatalogItem>>
sellItemsProvider = StreamProvider.autoDispose<List<CatalogItem>>((ref) {
  final q = ref.watch(sellQueryProvider);
  final favorites = q.categoryId == favoritesFilter;
  return ref
      .watch(terminalCatalogProvider)
      .watchItems(search: q.search, categoryId: favorites ? null : q.categoryId)
      .map(
        (items) => favorites
            ? (items.where((i) => i.favoriteOrder != null).toList()
                ..sort((a, b) => a.favoriteOrder!.compareTo(b.favoriteOrder!)))
            : items,
      );
});

enum SellSort { name, stock, priceDesc, priceAsc }

enum SellView { large, small, list }

/// How the products are sorted and drawn; kept while the app runs.
class SellLayout extends Notifier<({SellSort sort, SellView view})> {
  @override
  ({SellSort sort, SellView view}) build() =>
      (sort: SellSort.name, view: SellView.large);

  void setSort(SellSort sort) => state = (sort: sort, view: state.view);

  void setView(SellView view) => state = (sort: state.sort, view: view);
}

final sellLayoutProvider =
    NotifierProvider<SellLayout, ({SellSort sort, SellView view})>(
      SellLayout.new,
    );

/// Adds [item] to the bill: asks for modifiers or a weight first when the
/// product needs them.
Future<void> addToCart(
  BuildContext context,
  WidgetRef ref,
  CatalogItem item,
) async {
  final cart = ref.read(cartControllerProvider.notifier);
  var modifiers = const <CartModifier>[];
  if (item.hasModifiers) {
    final groups = await ref
        .read(terminalCatalogProvider)
        .modifierGroups(item.productId);
    if (!context.mounted) return;
    if (groups.isNotEmpty) {
      final chosen = await showModifierSheet(
        context,
        item: item,
        groups: groups,
      );
      if (chosen == null) return;
      modifiers = chosen;
    }
  }
  Qty? quantity;
  if (item.allowDecimal) {
    if (!context.mounted) return;
    quantity = await showQuantityDialog(
      context,
      itemName: item.displayName,
      unitCode: item.unitCode,
      allowDecimal: true,
    );
    if (quantity == null) return;
  }
  cart.add(item, quantity: quantity, modifiers: modifiers);
}

class SellScreen extends ConsumerWidget {
  const new({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final shift = ref.watch(openShiftProvider);

    final body = switch (shift) {
      AsyncData(value: null) => const _OpenShiftPanel(),
      AsyncData() => LayoutBuilder(
        builder: (context, c) => c.maxWidth >= _twoPaneWidth
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Expanded(child: _ProductPane()),
                  // Five of the twelve columns.
                  Container(
                    width: max(360, (c.maxWidth - 3 * AppSpacing.lg) * 5 / 12),
                    margin: const EdgeInsets.fromLTRB(
                      0,
                      AppSpacing.lg,
                      AppSpacing.lg,
                      AppSpacing.lg,
                    ),
                    child: const CartPanel(),
                  ),
                ],
              )
            : const Column(
                children: [
                  Expanded(child: _ProductPane()),
                  _CartBar(),
                ],
              ),
      ),
      AsyncError(:final error) => Center(
        child: Text(l10n.commonError('$error')),
      ),
      _ => const Center(child: CircularProgressIndicator()),
    };

    // The shell's top bar holds the title, search and held orders.
    return Scaffold(body: body);
  }
}

class _ProductPane extends ConsumerStatefulWidget {
  const new();

  @override
  ConsumerState<_ProductPane> createState() => _ProductPaneState();
}

class _ProductPaneState extends ConsumerState<_ProductPane> {
  @override
  void initState() {
    super.initState();
    // The grid follows the top-bar field, which starts empty here.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(sellQueryProvider.notifier).setSearch('');
    });
  }

  /// A scanner types the code and Enter: add that item straight away.
  Future<void> _submit(String text) async {
    final code = text.trim();
    if (code.isEmpty || ModalRoute.of(context)?.isCurrent != true) return;
    final id = ref.read(cartControllerProvider).orderId;
    final item = await ref.read(terminalCatalogProvider).findByCode(code);
    if (!mounted ||
        ModalRoute.of(context)?.isCurrent != true ||
        ref.read(cartControllerProvider).orderId != id) {
      return;
    }
    if (item == null) {
      AppToast.error(context, context.l10n.sellNotFound(code));
    } else {
      await addToCart(context, ref, item);
      if (!mounted) return;
      ref.read(terminalSearchProvider.notifier).clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    // The top-bar field: typing filters, Enter (a scanner) adds the item.
    ref.listen(terminalSearchProvider, (previous, next) {
      if (next.query != previous?.query) {
        ref.read(sellQueryProvider.notifier).setSearch(next.query);
      }
      if (next.submissions != previous?.submissions) {
        unawaited(_submit(next.lastSubmitted));
      }
    });
    final query = ref.watch(sellQueryProvider);
    final categories = ref.watch(sellCategoriesProvider).value ?? const [];
    final items = ref.watch(sellItemsProvider);
    final layout = ref.watch(sellLayoutProvider);
    final layoutNotifier = ref.read(sellLayoutProvider.notifier);
    final inCart = <String, int>{};
    for (final l in ref.watch(cartControllerProvider).lines) {
      inCart[l.variantId] = (inCart[l.variantId] ?? 0) + l.quantity.milli;
    }

    List<CatalogItem> sorted(List<CatalogItem> list) => switch (layout.sort) {
      SellSort.name => list,
      SellSort.stock => [
        ...list,
      ]..sort((a, b) => b.stock.milli.compareTo(a.stock.milli)),
      SellSort.priceDesc => [
        ...list,
      ]..sort((a, b) => b.price.rupiah.compareTo(a.price.rupiah)),
      SellSort.priceAsc => [
        ...list,
      ]..sort((a, b) => a.price.rupiah.compareTo(b.price.rupiah)),
    };

    const search = TerminalSearchField(
      key: ValueKey('top-sell-search'),
      fieldKey: Key('sell-search'),
      autofocus: true,
    );
    final sort = _SortPill(
      sort: layout.sort,
      onSelected: layoutNotifier.setSort,
    );
    final view = _ViewToggle(
      view: layout.view,
      onSelected: layoutNotifier.setView,
    );

    Widget tile(CatalogItem item) => _ProductTile(
      item: item,
      inCart: Qty(inCart[item.variantId] ?? 0),
      view: layout.view,
    );

    const side = EdgeInsets.symmetric(horizontal: AppSpacing.lg);
    return LayoutBuilder(
      builder: (context, c) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.lg,
              AppSpacing.lg,
              AppSpacing.sm,
            ),
            child: c.maxWidth >= 560
                ? Row(
                    children: [
                      const Expanded(child: search),
                      const SizedBox(width: AppSpacing.sm),
                      sort,
                      const SizedBox(width: AppSpacing.sm),
                      view,
                    ],
                  )
                : search,
          ),
          Padding(
            padding: side,
            child: Row(
              children: [
                Expanded(
                  child: ChipTabs<String?>(
                    items: [
                      (null, l10n.catalogAll),
                      for (final c in categories) (c.id, c.name),
                      (favoritesFilter, l10n.sellFavorites),
                    ],
                    selected: query.categoryId,
                    onSelected: ref
                        .read(sellQueryProvider.notifier)
                        .setCategory,
                  ),
                ),
                if (c.maxWidth < 560) ...[
                  const SizedBox(width: AppSpacing.sm),
                  _SortPill(
                    sort: layout.sort,
                    onSelected: layoutNotifier.setSort,
                    compact: true,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Expanded(
            child: switch (items) {
              AsyncData(value: final list) when list.isEmpty => EmptyState(
                icon: Icons.inventory_2_outlined,
                message: l10n.catalogNoMatch,
              ),
              AsyncData(:final value) => () {
                final list = sorted(value);
                const padding = EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  0,
                  AppSpacing.lg,
                  AppSpacing.lg,
                );
                if (layout.view == SellView.list) {
                  return ListView.separated(
                    padding: padding,
                    itemCount: list.length,
                    separatorBuilder: (_, _) =>
                        const SizedBox(height: AppSpacing.xs),
                    itemBuilder: (_, i) => tile(list[i]),
                  );
                }
                final small = layout.view == SellView.small;
                final gap = small ? AppSpacing.sm : AppSpacing.lg;
                final width = c.maxWidth - 2 * AppSpacing.lg;
                return GridView.builder(
                  padding: padding,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: max(
                      2,
                      (width + gap) ~/ ((small ? 132 : 150) + gap),
                    ),
                    crossAxisSpacing: gap,
                    mainAxisSpacing: gap,
                    // Picture, paddings and the add button, then the texts.
                    mainAxisExtent:
                        (small ? 96 : 128) +
                        64 +
                        MediaQuery.textScalerOf(context).scale(62),
                  ),
                  itemCount: list.length,
                  itemBuilder: (_, i) => tile(list[i]),
                );
              }(),
              AsyncError(:final error) => Center(
                child: Text(l10n.commonError('$error')),
              ),
              _ => const Center(child: CircularProgressIndicator()),
            },
          ),
        ],
      ),
    );
  }
}

String _sortLabel(AppLocalizations l10n, SellSort s) => switch (s) {
  SellSort.name => l10n.sellSortName,
  SellSort.stock => l10n.sellSortStock,
  SellSort.priceDesc => l10n.sellSortPriceDesc,
  SellSort.priceAsc => l10n.sellSortPriceAsc,
};

class _SortPill extends StatelessWidget {
  const new({
    required this.sort,
    required this.onSelected,
    this.compact = false,
  });

  final SellSort sort;
  final ValueChanged<SellSort> onSelected;

  /// Only the icon, where room is short.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return PopupMenuButton<SellSort>(
      key: const Key('sell-sort'),
      tooltip: l10n.sellSort,
      initialValue: sort,
      onSelected: onSelected,
      itemBuilder: (_) => [
        for (final s in SellSort.values)
          PopupMenuItem(value: s, child: Text(_sortLabel(l10n, s))),
      ],
      child: Container(
        height: compact ? 40 : 48,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        decoration: BoxDecoration(
          color: AppColors.white,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(color: AppColors.hairline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.sort, size: 18, color: AppColors.textSecondary),
            if (!compact) ...[
              const SizedBox(width: AppSpacing.xs),
              Text(
                _sortLabel(l10n, sort),
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ViewToggle extends StatelessWidget {
  const new({required this.view, required this.onSelected});

  final SellView view;
  final ValueChanged<SellView> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Container(
      height: 48,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: AppColors.hairline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (v, icon, label) in [
            (SellView.large, Icons.grid_view, l10n.sellViewLarge),
            (SellView.small, Icons.apps, l10n.sellViewSmall),
            (SellView.list, Icons.view_list, l10n.sellViewList),
          ])
            Tooltip(
              message: label,
              child: Semantics(
                button: true,
                selected: v == view,
                child: Material(
                  key: Key('sell-view-${v.name}'),
                  color: v == view ? AppColors.primary : Colors.transparent,
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => onSelected(v),
                    child: SizedBox.square(
                      dimension: 40,
                      child: Icon(
                        icon,
                        size: 18,
                        color: v == view
                            ? AppColors.white
                            : AppColors.textSecondary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A product card: picture, name, stock, price. Tap anywhere to add.
class _ProductTile extends ConsumerWidget {
  const new({required this.item, required this.inCart, required this.view});

  final CatalogItem item;

  /// How much of it is on the bill.
  final Qty inCart;
  final SellView view;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final muted = AppTypography.monoSmall.copyWith(color: AppColors.textMuted);
    final added = inCart.milli > 0;
    final low = item.isAvailable && item.trackStock && item.isLow;
    final spec = item.variantName == 'Default'
        ? 'SKU ${item.sku}'
        : item.variantName;
    final stock = item.trackStock
        ? '${item.stock.toPlain()} ${item.unitCode}'
        : null;
    final price = FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Text(
        item.allowDecimal
            ? '${item.price.format()}/${item.unitCode}'
            : item.price.format(),
        style: text.titleMedium?.copyWith(
          fontFamily: AppFonts.headline,
          color: AppColors.primary,
          fontFeatures: AppTypography.tabular,
        ),
      ),
    );
    final countPill = _Pill(
      key: Key('sell-in-cart-${item.sku}'),
      label: '${inCart.toPlain()}x',
      color: AppColors.primary,
      style: AppTypography.monoSmall.copyWith(color: AppColors.white),
    );
    final notePill = !item.isAvailable
        ? _Pill(
            label: l10n.sellUnavailable,
            color: AppColors.panelHigh,
            style: text.labelSmall?.copyWith(color: AppColors.textSecondary),
          )
        : low
        ? _Pill(
            label: l10n.sellStockLow(item.stock.toPlain()),
            color: AppColors.errorSoft,
            style: text.labelSmall?.copyWith(color: AppColors.onErrorSoft),
          )
        : item.favoriteOrder != null
        ? _Pill(
            label: l10n.sellFavorites,
            color: AppColors.primarySoft,
            style: text.labelSmall?.copyWith(color: AppColors.onPrimarySoft),
          )
        : null;

    final content = view == SellView.list
        ? Padding(
            padding: const EdgeInsets.all(AppSpacing.sm),
            child: Row(
              children: [
                ProductThumb(name: item.productName, size: 48),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.productName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium,
                      ),
                      Text(
                        [spec, ?stock].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ],
                  ),
                ),
                if (added) ...[const SizedBox(width: AppSpacing.sm), countPill],
                if (notePill != null) ...[
                  const SizedBox(width: AppSpacing.sm),
                  notePill,
                ],
                const SizedBox(width: AppSpacing.md),
                price,
              ],
            ),
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: view == SellView.small ? 96 : 128,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ProductThumb(name: item.productName, fill: true),
                    Positioned(
                      left: AppSpacing.sm,
                      right: AppSpacing.sm,
                      top: AppSpacing.sm,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (added) countPill,
                          const SizedBox(width: AppSpacing.xs),
                          Expanded(
                            child: Align(
                              alignment: Alignment.topRight,
                              child: notePill,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        item.productName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium?.copyWith(height: 1.3),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              spec,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: muted,
                            ),
                          ),
                          if (stock != null) ...[
                            const SizedBox(width: AppSpacing.xs),
                            Text(stock, style: muted),
                          ],
                        ],
                      ),
                      const Spacer(),
                      Row(
                        children: [
                          Expanded(child: price),
                          const SizedBox(width: AppSpacing.xs),
                          Container(
                            key: Key('sell-add-${item.sku}'),
                            width: 32,
                            height: 32,
                            decoration: const BoxDecoration(
                              color: AppColors.primarySoft,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.add,
                              size: 18,
                              color: AppColors.onPrimarySoft,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );

    final radius = view == SellView.list ? AppRadius.control : AppRadius.tile;
    return Semantics(
      button: true,
      enabled: item.isAvailable,
      hint: l10n.sellAddTooltip,
      child: Opacity(
        opacity: item.isAvailable ? 1 : 0.55,
        child: Material(
          key: Key('sell-item-${item.sku}'),
          color: AppColors.white,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: BorderSide(
              color: added ? AppColors.primary : AppColors.hairline,
            ),
          ),
          child: InkWell(
            onTap: item.isAvailable
                ? () => addToCart(context, ref, item)
                : null,
            child: content,
          ),
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const new({
    required this.label,
    required this.color,
    required this.style,
    super.key,
  });

  final String label;
  final Color color;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.sm,
      vertical: AppSpacing.xs,
    ),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(AppRadius.pill),
    ),
    child: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    ),
  );
}

/// Phone layout: totals and the pay button, the bill opens in a sheet.
class _CartBar extends ConsumerWidget {
  const new();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final cart = ref.watch(cartControllerProvider);
    final bill = ref.watch(currentBillProvider(discountLabels(l10n)));
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: AppColors.white,
        border: Border(top: BorderSide(color: AppColors.hairline)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Row(
            children: [
              Expanded(
                child: TextButton.icon(
                  key: const Key('sell-open-cart'),
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.text,
                    alignment: Alignment.centerLeft,
                    textStyle: const TextStyle(
                      fontFamily: AppFonts.headline,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      fontFeatures: AppTypography.tabular,
                    ),
                  ),
                  onPressed: () => showGlassSheet<void>(
                    context,
                    // Over the shell's bottom bar, not inside it.
                    useRootNavigator: true,
                    builder: (_) => SizedBox(
                      height: MediaQuery.sizeOf(context).height * 0.9,
                      child: const CartPanel(inSheet: true),
                    ),
                  ),
                  icon: const Icon(Icons.shopping_bag_outlined),
                  label: Text(
                    l10n.sellCartSummary(
                      cart.itemCount,
                      (bill?.grandTotal ?? Money.zero).format(),
                    ),
                  ),
                ),
              ),
              PrimaryButton(
                key: const Key('sell-pay-bar'),
                label: l10n.sellPay,
                onPressed: cart.isEmpty
                    ? null
                    : () => context.go(AppRoutes.pay),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// No shift yet: open one with the opening cash in the drawer.
class _OpenShiftPanel extends ConsumerStatefulWidget {
  const new();

  @override
  ConsumerState<_OpenShiftPanel> createState() => _OpenShiftPanelState();
}

class _OpenShiftPanelState extends ConsumerState<_OpenShiftPanel> {
  final _cash = TextEditingController();
  final _form = GlobalKey<FormState>();
  bool _busy = false;

  @override
  void dispose() {
    _cash.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_busy || !_form.currentState!.validate()) return;
    final l10n = context.l10n;
    final session = ref.read(sessionControllerProvider).value;
    final staff = session?.staff;
    final device = session?.device;
    if (staff == null || device == null) return;
    final sync = ref.read(syncSchedulerProvider.notifier);
    setState(() => _busy = true);
    try {
      await ref
          .read(shiftServiceProvider)
          .open(
            storeId: device.storeId,
            staff: staff,
            openingCash: Money(parseRupiah(_cash.text) ?? 0),
          );
      sync.syncNow().ignore();
    } on PosPermissionException {
      if (mounted) AppToast.error(context, l10n.shiftNoPermission);
    } on PosStateException catch (e) {
      if (mounted) AppToast.error(context, posErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final staff = ref.watch(sessionControllerProvider).value?.staff;
    final canOpen = staff?.can('shift.manage') ?? false;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: GlassCard(
            level: GlassLevel.solid,
            child: Form(
              key: _form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Icon(
                    Icons.point_of_sale,
                    size: 48,
                    color: AppColors.primary,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    l10n.shiftOpenTitle,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    canOpen ? l10n.shiftOpenHint : l10n.shiftNoPermission,
                    textAlign: TextAlign.center,
                  ),
                  if (canOpen) ...[
                    const SizedBox(height: AppSpacing.lg),
                    TextFormField(
                      key: const Key('shift-opening-cash'),
                      controller: _cash,
                      autofocus: true,
                      keyboardType: TextInputType.number,
                      inputFormatters: rupiahInputFormatters,
                      decoration: InputDecoration(
                        labelText: l10n.shiftOpeningCash,
                        prefixText: 'Rp ',
                      ),
                      validator: (v) => parseRupiah(v ?? '') == null
                          ? l10n.commonRequired
                          : null,
                      onFieldSubmitted: (_) => _open(),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    PrimaryButton(
                      key: const Key('shift-open'),
                      label: l10n.shiftOpen,
                      expand: true,
                      onPressed: _busy ? null : _open,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
