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

/// A group of equal-price sellable units belonging to one line. Splitting a
/// line's whole units into at most two constant-price buckets keeps buy-X-get-Y
/// and bundle evaluation O(lines) regardless of quantity.
class _UnitBucket {
  const new(this.state, this.lineOrder, this.price, this.count);

  final PromoLineState state;
  final int lineOrder;

  /// Effective remaining value of each unit in this bucket.
  final int price;
  final int count;
}

List<_UnitBucket> _unitBuckets(
  Iterable<PromoLineState> lines,
  Map<PromoLineState, int> lineOrder,
) {
  final result = <_UnitBucket>[];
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
    final base = wholeRemaining ~/ count;
    final rem = wholeRemaining % count;
    final order = lineOrder[s] ?? 0;
    if (rem > 0) {
      result.add(_UnitBucket(s, order, base + 1, rem));
    }
    if (count - rem > 0) {
      result.add(_UnitBucket(s, order, base, count - rem));
    }
  }
  return result;
}

int _byBucketPriceThenOrder(_UnitBucket a, _UnitBucket b) {
  final byPrice = a.price.compareTo(b.price);
  return byPrice != 0 ? byPrice : a.lineOrder.compareTo(b.lineOrder);
}

const _maxBundleSlots = 1000;
const _maxBundleSteps = 2048;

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
  final lineOrder = {for (var i = 0; i < eligible.length; i++) eligible[i]: i};
  final allBuckets = _unitBuckets(matchedLines, lineOrder);
  final buyPool = [
    for (final b in allBuckets)
      if (buyLines.contains(b.state)) b,
  ]..sort((a, b) => _byBucketPriceThenOrder(b, a));
  final getPool = [
    for (final b in allBuckets)
      if (getLines.contains(b.state)) b,
  ]..sort(_byBucketPriceThenOrder);

  var buyOnlyCount = 0;
  var getOnlyCount = 0;
  var bothCount = 0;
  var totalUnits = 0;
  for (final b in allBuckets) {
    totalUnits += b.count;
    final inBuy = buyLines.contains(b.state);
    final inGet = getLines.contains(b.state);
    if (inBuy && inGet) {
      bothCount += b.count;
    } else if (inBuy) {
      buyOnlyCount += b.count;
    } else if (inGet) {
      getOnlyCount += b.count;
    }
  }

  final setSize = rules.buyQuantity + rules.getQuantity;
  if (setSize <= 0) return _emptyPromoResult;
  var maxApps = min(
    (buyOnlyCount + bothCount) ~/ rules.buyQuantity,
    min((getOnlyCount + bothCount) ~/ rules.getQuantity, totalUnits ~/ setSize),
  );
  if (rules.maxApplications != null && maxApps > rules.maxApplications!) {
    maxApps = rules.maxApplications!;
  }
  if (maxApps <= 0) return _emptyPromoResult;

  final totalBuys = maxApps * rules.buyQuantity;
  final totalGets = maxApps * rules.getQuantity;
  final maxBothForGet = min(bothCount, buyOnlyCount + bothCount - totalBuys);

  final takenForGet = <_UnitBucket, int>{};
  var getsTaken = 0;
  var bothUsedForGet = 0;
  for (final b in getPool) {
    if (getsTaken == totalGets) break;
    var take = min(b.count, totalGets - getsTaken);
    if (buyLines.contains(b.state)) {
      final allowed = maxBothForGet - bothUsedForGet;
      if (allowed <= 0) continue;
      if (take > allowed) take = allowed;
      bothUsedForGet += take;
    }
    if (take <= 0) continue;
    takenForGet[b] = take;
    getsTaken += take;
  }
  if (getsTaken < totalGets) return _emptyPromoResult;

  final participants = <PromoLineState>{};
  var buysTaken = 0;
  for (final b in buyPool) {
    if (buysTaken == totalBuys) break;
    final free = b.count - (takenForGet[b] ?? 0);
    if (free <= 0) continue;
    final take = min(free, totalBuys - buysTaken);
    buysTaken += take;
    participants.add(b.state);
  }
  if (buysTaken < totalBuys) return _emptyPromoResult;

  final amounts = <PromoLineState, int>{};
  var totalDiscount = 0;
  for (final entry in takenForGet.entries) {
    final bucket = entry.key;
    final count = entry.value;
    participants.add(bucket.state);
    final perUnit = rules.getDiscount.percentOf(bucket.price);
    if (perUnit > 0) {
      final discount = perUnit * count;
      amounts[bucket.state] = (amounts[bucket.state] ?? 0) + discount;
      totalDiscount += discount;
    }
  }
  if (totalDiscount == 0) return _emptyPromoResult;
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

  var totalSlots = 0;
  for (final c in rules.components) {
    if (c.quantity > _maxBundleSlots - totalSlots) return _emptyPromoResult;
    totalSlots += c.quantity;
  }
  if (totalSlots <= 0) return _emptyPromoResult;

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

  final lineOrder = {for (var i = 0; i < eligible.length; i++) eligible[i]: i};
  final buckets = _unitBuckets(matchedLines, lineOrder)
    ..sort((a, b) => _byBucketPriceThenOrder(b, a));
  final totalUnits = buckets.fold(0, (a, b) => a + b.count);
  if (totalUnits < totalSlots) return _emptyPromoResult;

  final slotComponent = [
    for (var c = 0; c < componentCount; c++)
      for (var q = 0; q < rules.components[c].quantity; q++) c,
  ];
  final remaining = [for (final b in buckets) b.count];
  final amounts = <PromoLineState, int>{};
  final participants = <PromoLineState>{};
  var applications = 0;
  var steps = 0;

  while (steps < _maxBundleSteps &&
      (rules.maxApplications == null ||
          applications < rules.maxApplications!)) {
    steps++;
    var availTotal = 0;
    for (final count in remaining) {
      availTotal += count;
    }
    if (availTotal < totalSlots) break;

    var feasible = true;
    for (var c = 0; c < componentCount; c++) {
      var count = 0;
      for (var i = 0; i < buckets.length; i++) {
        if (remaining[i] > 0 && stateMatches[buckets[i].state]![c]) {
          count += remaining[i];
        }
      }
      if (count < rules.components[c].quantity) {
        feasible = false;
        break;
      }
    }
    if (!feasible) break;

    final candidates = <int>[
      for (var i = 0; i < buckets.length; i++)
        for (var k = 0; k < min(remaining[i], totalSlots); k++) i,
    ];
    final matchOfSlot = List<int?>.filled(totalSlots, null);
    bool tryMatch(int bucketIndex, List<bool> visitedSlot) {
      final flags = stateMatches[buckets[bucketIndex].state]!;
      for (var s = 0; s < totalSlots; s++) {
        if (!flags[slotComponent[s]] || visitedSlot[s]) continue;
        visitedSlot[s] = true;
        final prev = matchOfSlot[s];
        if (prev == null || tryMatch(prev, visitedSlot)) {
          matchOfSlot[s] = bucketIndex;
          return true;
        }
      }
      return false;
    }

    var matched = 0;
    for (final bucketIndex in candidates) {
      if (matched == totalSlots) break;
      if (tryMatch(bucketIndex, List<bool>.filled(totalSlots, false))) {
        matched++;
      }
    }
    if (matched < totalSlots) break;

    final picked = [for (var s = 0; s < totalSlots; s++) matchOfSlot[s]!];
    final value = picked.fold(0, (a, i) => a + buckets[i].price);
    final rawSaving = value - rules.bundlePrice;
    if (rawSaving <= 0 || value <= 0) break;
    final saving = rawSaving > value ? value : rawSaving;

    final uses = <int, int>{};
    for (final bucketIndex in picked) {
      uses[bucketIndex] = (uses[bucketIndex] ?? 0) + 1;
    }
    var repeat = rules.maxApplications == null
        ? availTotal ~/ totalSlots
        : rules.maxApplications! - applications;
    for (final entry in uses.entries) {
      final maxByBucket = remaining[entry.key] ~/ entry.value;
      if (maxByBucket < repeat) repeat = maxByBucket;
    }
    if (repeat <= 0) break;

    for (final entry in uses.entries) {
      remaining[entry.key] -= entry.value * repeat;
      participants.add(buckets[entry.key].state);
    }
    final shares = allocateLargestRemainder(saving, [
      for (final i in picked) buckets[i].price,
    ]);
    for (var i = 0; i < picked.length; i++) {
      final state = buckets[picked[i]].state;
      amounts[state] = (amounts[state] ?? 0) + shares[i] * repeat;
    }
    applications += repeat;
  }
  if (amounts.isEmpty) return _emptyPromoResult;
  return (amounts: amounts, participants: participants);
}
