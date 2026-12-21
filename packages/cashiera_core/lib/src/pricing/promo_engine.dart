import 'dart:math';

import 'package:cashiera_core/src/money.dart';
import 'package:cashiera_core/src/pricing/allocation.dart';
import 'package:cashiera_core/src/pricing/discount.dart';
import 'package:cashiera_core/src/pricing/pricing_line.dart';
import 'package:cashiera_core/src/pricing/promotion.dart';
import 'package:cashiera_core/src/rounding.dart';

/// Working state of one line while item-level promotions are applied.
class PromoLineState {
  new(this.line) : remaining = line.gross.rupiah;

  final PricingLine line;

  /// Gross minus the item discounts given so far.
  int remaining;

  /// A promotion gave this line a discount.
  bool touched = false;

  /// A non-stackable promotion gave this line a discount.
  bool locked = false;
}

/// One promotion's discount on one line.
class PromoLineDiscount {
  const new({
    required this.promotion,
    required this.lineId,
    required this.amount,
  });

  final Promotion promotion;
  final String lineId;
  final int amount;
}

/// Applies item-level promotions in priority order (then id, so the result
/// never depends on list order) and returns the discounts in that order.
/// Bill-level promotions are left to the bill calculator.
List<PromoLineDiscount> applyItemPromotions(
  List<PromoLineState> states,
  List<Promotion> promotions,
) {
  final ordered = promotions.where((p) => !p.type.isBillLevel).toList()
    ..sort((a, b) {
      final byPriority = a.priority.compareTo(b.priority);
      return byPriority != 0 ? byPriority : a.id.compareTo(b.id);
    });
  final result = <PromoLineDiscount>[];

  for (final promo in ordered) {
    final eligible = states
        .where((s) => !s.locked && (promo.isStackable || !s.touched))
        .where((s) => s.remaining > 0)
        .toList();
    if (eligible.isEmpty) continue;

    final applied = switch (promo.rules) {
      HappyHourRules(:final scope, :final discount) => _perLine(
        eligible.where((s) => scope.matches(s.line)),
        discount,
      ),
      final TieredQtyRules r => _tiered(eligible, r),
      final BuyXGetYRules r => _buyXGetY(eligible, r),
      final BundleRules r => _bundle(eligible, r),
      MinPurchaseRules() => _emptyPromoResult,
    };

    var totalDiscount = 0;
    for (final state in eligible) {
      final amount = (applied.amounts[state] ?? 0).clamp(0, state.remaining);
      if (amount == 0) continue;
      totalDiscount += amount;
      state
        ..remaining -= amount
        ..touched = true
        ..locked = state.locked || !promo.isStackable;
      result.add(
        PromoLineDiscount(
          promotion: promo,
          lineId: state.line.id,
          amount: amount,
        ),
      );
    }
    if (totalDiscount > 0) {
      for (final state in applied.participants) {
        state
          ..touched = true
          ..locked = state.locked || !promo.isStackable;
      }
    }
  }
  return result;
}

typedef _PromoResult = ({
  Map<PromoLineState, int> amounts,
  Set<PromoLineState> participants,
});

const _PromoResult _emptyPromoResult = (
  amounts: <PromoLineState, int>{},
  participants: <PromoLineState>{},
);

/// Percent of what is left of each line, or a fixed amount per unit.
_PromoResult _perLine(Iterable<PromoLineState> lines, DiscountSpec discount) {
  final amounts = <PromoLineState, int>{};
  final participants = <PromoLineState>{};
  for (final s in lines) {
    final amount = switch (discount) {
      PercentDiscount() => discount.percentOf(s.remaining),
      FixedDiscount(:final amount) =>
        s.line.quantity.times(Money(amount)).rupiah,
    };
    if (amount > 0) {
      amounts[s] = amount;
      participants.add(s);
    }
  }
  return (amounts: amounts, participants: participants);
}

_PromoResult _tiered(List<PromoLineState> eligible, TieredQtyRules rules) {
  final inScope = eligible.where((s) => rules.scope.matches(s.line)).toList();
  final milli = inScope.fold(0, (a, s) => a + s.line.quantity.milli);
  final sortedTiers = [...rules.tiers]
    ..sort((a, b) => a.minQuantity.compareTo(b.minQuantity));
  QtyTier? reached;
  for (final tier in sortedTiers) {
    if (milli >= 0 &&
        (tier.minQuantity <= 0 || milli ~/ 1000 >= tier.minQuantity)) {
      reached = tier;
    }
  }
  if (reached == null) return _emptyPromoResult;
  return _perLine(inScope, reached.discount);
}

/// One sellable unit of a line, for promotions that count items.
class _Unit {
  const new(this.state, this.index, this.price);

  final PromoLineState state;
  final int index;

  /// Effective remaining value of this unit after earlier stackable promos.
  final int price;
}

List<_Unit> _units(Iterable<PromoLineState> lines) {
  final result = <_Unit>[];
  for (final s in lines) {
    final count = s.line.wholeUnits;
    if (count <= 0 || s.remaining <= 0) continue;
    final milli = s.line.quantity.milli;
    final wholeRemaining = count * 1000 == milli
        ? s.remaining
        : mulDivRoundHalfUp(
            s.remaining,
            count * 1000,
            milli,
          ).clamp(0, s.remaining);
    final prices = allocateLargestRemainder(
      wholeRemaining,
      List.filled(count, 1),
    );
    for (var i = 0; i < count; i++) {
      result.add(_Unit(s, i, prices[i]));
    }
  }
  return result;
}

int _byPriceThenOrder(_Unit a, _Unit b, List<PromoLineState> order) {
  final byPrice = a.price.compareTo(b.price);
  if (byPrice != 0) return byPrice;
  final byLine = order.indexOf(a.state).compareTo(order.indexOf(b.state));
  return byLine != 0 ? byLine : a.index.compareTo(b.index);
}

/// Maximizes valid applications while choosing the cheapest "get" units and
/// dearest remaining "buy" units without letting overlapping scopes starve
/// each other; a unit is used once.
_PromoResult _buyXGetY(List<PromoLineState> eligible, BuyXGetYRules rules) {
  if (rules.buyQuantity <= 0 || rules.getQuantity <= 0) {
    return _emptyPromoResult;
  }
  if (rules.maxApplications != null && rules.maxApplications! <= 0) {
    return _emptyPromoResult;
  }

  final buyLines = {
    for (final s in eligible)
      if (rules.buyScope.matches(s.line)) s,
  };
  final getLines = {
    for (final s in eligible)
      if (rules.getScope.matches(s.line)) s,
  };
  if (buyLines.isEmpty || getLines.isEmpty) return _emptyPromoResult;

  final matchedLines = [
    for (final s in eligible)
      if (buyLines.contains(s) || getLines.contains(s)) s,
  ];
  final allUnits = _units(matchedLines);
  final buyPool = [
    for (final u in allUnits)
      if (buyLines.contains(u.state)) u,
  ]..sort((a, b) => _byPriceThenOrder(b, a, eligible));
  final getPool = [
    for (final u in allUnits)
      if (getLines.contains(u.state)) u,
  ]..sort((a, b) => _byPriceThenOrder(a, b, eligible));

  var buyOnlyCount = 0;
  var getOnlyCount = 0;
  var bothCount = 0;
  for (final u in allUnits) {
    final inBuy = buyLines.contains(u.state);
    final inGet = getLines.contains(u.state);
    if (inBuy && inGet) {
      bothCount++;
    } else if (inBuy) {
      buyOnlyCount++;
    } else if (inGet) {
      getOnlyCount++;
    }
  }

  var maxApps = min(
    (buyOnlyCount + bothCount) ~/ rules.buyQuantity,
    min(
      (getOnlyCount + bothCount) ~/ rules.getQuantity,
      allUnits.length ~/ (rules.buyQuantity + rules.getQuantity),
    ),
  );
  if (rules.maxApplications != null && maxApps > rules.maxApplications!) {
    maxApps = rules.maxApplications!;
  }
  if (maxApps <= 0) return _emptyPromoResult;

  final totalBuys = maxApps * rules.buyQuantity;
  final totalGets = maxApps * rules.getQuantity;
  final maxBothForGet = min(bothCount, buyOnlyCount + bothCount - totalBuys);

  final gets = <_Unit>[];
  var bothUsedForGet = 0;
  for (final u in getPool) {
    if (gets.length == totalGets) break;
    if (buyLines.contains(u.state)) {
      if (bothUsedForGet >= maxBothForGet) continue;
      bothUsedForGet++;
    }
    gets.add(u);
  }
  if (gets.length < totalGets) return _emptyPromoResult;

  final getKeys = {for (final u in gets) (u.state, u.index)};
  final buys = buyPool
      .where((u) => !getKeys.contains((u.state, u.index)))
      .take(totalBuys)
      .toList();
  if (buys.length < totalBuys) return _emptyPromoResult;

  final amounts = <PromoLineState, int>{};
  var totalDiscount = 0;
  for (final u in gets) {
    final discount = rules.getDiscount.percentOf(u.price);
    if (discount > 0) {
      amounts[u.state] = (amounts[u.state] ?? 0) + discount;
      totalDiscount += discount;
    }
  }
  if (totalDiscount == 0) return _emptyPromoResult;
  final participants = {
    for (final u in gets) u.state,
    for (final u in buys) u.state,
  };
  return (amounts: amounts, participants: participants);
}

/// Each application finds the highest-value valid assignment of unused units
/// across all components (handling overlapping scopes via bipartite matching)
/// and spreads the saving to the bundle price by unit remaining value.
_PromoResult _bundle(List<PromoLineState> eligible, BundleRules rules) {
  if (rules.components.isEmpty ||
      rules.components.any((c) => c.quantity <= 0)) {
    return _emptyPromoResult;
  }
  if (rules.maxApplications != null && rules.maxApplications! <= 0) {
    return _emptyPromoResult;
  }

  final componentCount = rules.components.length;
  final stateMatches = <PromoLineState, List<bool>>{};
  final matchedLines = <PromoLineState>[];
  for (final s in eligible) {
    final flags = [for (final c in rules.components) c.scope.matches(s.line)];
    if (flags.any((m) => m)) {
      stateMatches[s] = flags;
      matchedLines.add(s);
    }
  }
  if (matchedLines.isEmpty) return _emptyPromoResult;

  final allUnits = _units(matchedLines)
    ..sort((a, b) => _byPriceThenOrder(b, a, eligible));
  final totalSlots = rules.components.fold(0, (a, c) => a + c.quantity);
  if (allUnits.length < totalSlots) return _emptyPromoResult;

  final slotComponent = [
    for (var c = 0; c < componentCount; c++)
      for (var q = 0; q < rules.components[c].quantity; q++) c,
  ];
  final used = <(PromoLineState, int)>{};
  final amounts = <PromoLineState, int>{};
  final participants = <PromoLineState>{};
  var applications = 0;

  while (rules.maxApplications == null ||
      applications < rules.maxApplications!) {
    final avail = [
      for (final u in allUnits)
        if (!used.contains((u.state, u.index))) u,
    ];
    if (avail.length < totalSlots) break;

    var feasible = true;
    for (var c = 0; c < componentCount; c++) {
      var count = 0;
      for (final u in avail) {
        if (stateMatches[u.state]![c]) count++;
      }
      if (count < rules.components[c].quantity) {
        feasible = false;
        break;
      }
    }
    if (!feasible) break;

    final matchOfSlot = List<_Unit?>.filled(totalSlots, null);
    bool tryMatch(_Unit unit, List<bool> visitedSlot) {
      final flags = stateMatches[unit.state]!;
      for (var s = 0; s < totalSlots; s++) {
        if (!flags[slotComponent[s]] || visitedSlot[s]) continue;
        visitedSlot[s] = true;
        final prev = matchOfSlot[s];
        if (prev == null || tryMatch(prev, visitedSlot)) {
          matchOfSlot[s] = unit;
          return true;
        }
      }
      return false;
    }

    var matched = 0;
    for (final u in avail) {
      if (matched == totalSlots) break;
      if (tryMatch(u, List<bool>.filled(totalSlots, false))) matched++;
    }
    if (matched < totalSlots) break;

    final picked = [for (var s = 0; s < totalSlots; s++) matchOfSlot[s]!];
    final value = picked.fold(0, (a, u) => a + u.price);
    final rawSaving = value - rules.bundlePrice;
    if (rawSaving <= 0 || value <= 0) break;
    final saving = rawSaving > value ? value : rawSaving;

    for (final u in picked) {
      used.add((u.state, u.index));
      participants.add(u.state);
    }
    final shares = allocateLargestRemainder(saving, [
      for (final u in picked) u.price,
    ]);
    for (var i = 0; i < picked.length; i++) {
      amounts[picked[i].state] = (amounts[picked[i].state] ?? 0) + shares[i];
    }
    applications++;
  }
  if (amounts.isEmpty) return _emptyPromoResult;
  return (amounts: amounts, participants: participants);
}
