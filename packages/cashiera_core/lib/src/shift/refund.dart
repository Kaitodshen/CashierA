import 'package:cashiera_core/src/money.dart';
import 'package:cashiera_core/src/pricing/allocation.dart';
import 'package:cashiera_core/src/qty.dart';
import 'package:cashiera_core/src/rounding.dart';
import 'package:meta/meta.dart';

/// Spreads an order's [grandTotal] across [lineNets] using largest remainder
/// so exclusive tax, service charge, and order rounding are reflected in
/// every line's refundable total.
List<Money> allocateRefundableLineTotals(
  Money grandTotal,
  List<Money> lineNets,
) {
  if (lineNets.isEmpty) return const [];
  if (grandTotal.rupiah <= 0) {
    return List.filled(lineNets.length, Money.zero);
  }
  final weights = [
    for (final n in lineNets)
      if (n.rupiah < 0) 0 else n.rupiah,
  ];
  if (weights.every((w) => w == 0)) {
    return List.filled(lineNets.length, Money.zero);
  }
  final shares = allocateLargestRemainder(grandTotal.rupiah, weights);
  return [for (final s in shares) Money(s)];
}

/// A sold line and what has been refunded from it so far.
@immutable
class RefundableLine {
  const new({
    required this.id,
    required this.net,
    required this.quantity,
    this.refundableTotal,
    this.refundedQuantity = Qty.zero,
    this.refundedAmount = Money.zero,
  });

  /// The order item id.
  final String id;

  /// What the customer paid for the whole line (after all discounts).
  final Money net;

  /// Total refundable amount for this line including its allocated share of
  /// exclusive tax, service charge, and order rounding. Defaults to [net].
  final Money? refundableTotal;
  final Qty quantity;
  final Qty refundedQuantity;
  final Money refundedAmount;

  /// Effective total refundable across the whole line.
  Money get lineTotal => refundableTotal ?? net;

  Qty get remainingQuantity => Qty(quantity.milli - refundedQuantity.milli);
  Money get remainingAmount {
    final left = lineTotal - refundedAmount;
    return left.rupiah < 0 ? Money.zero : left;
  }

  /// This line after refunding [qty] for [amount].
  RefundableLine afterRefund(Qty qty, Money amount) => RefundableLine(
    id: id,
    net: net,
    refundableTotal: refundableTotal,
    quantity: quantity,
    refundedQuantity: Qty(refundedQuantity.milli + qty.milli),
    refundedAmount: refundedAmount + amount,
  );

  /// The part of [lineTotal] that [qty] units are worth, rounded half up. The
  /// refund that empties the line takes whatever is left, so partial
  /// refunds always add up to [lineTotal] exactly.
  Money amountFor(Qty qty) {
    if (qty.milli <= 0) return Money.zero;
    if (qty.milli > remainingQuantity.milli) {
      throw ArgumentError.value(qty, 'qty', 'more than is left to refund');
    }
    if (qty.milli == remainingQuantity.milli) return remainingAmount;
    final share = Money(
      mulDivRoundHalfUp(lineTotal.rupiah, qty.milli, quantity.milli),
    );
    return share.rupiah > remainingAmount.rupiah ? remainingAmount : share;
  }
}

enum RefundProblem {
  /// Nothing picked.
  empty,

  /// More than was sold (or is left) on a line.
  quantity,

  /// More than the customer actually paid (kasbon is not paid yet).
  exceedsPaid,

  /// The picked items were free.
  zero,
}

@immutable
class RefundPlanItem {
  const new({
    required this.lineId,
    required this.quantity,
    required this.amount,
  });

  final String lineId;
  final Qty quantity;
  final Money amount;
}

@immutable
class RefundPlan {
  const new({required this.items, required this.total, this.problem});

  final List<RefundPlanItem> items;
  final Money total;
  final RefundProblem? problem;
}

/// What a refund of [quantities] (order item id → quantity) gives back.
/// [refundable] is the money received for the order and not refunded yet:
/// the non-kasbon payments minus earlier refunds.
///
/// When [orderGrandTotal] is provided and [lines] do not already carry
/// explicit [RefundableLine.refundableTotal] values, [orderGrandTotal] is
/// allocated across the lines via [allocateRefundableLineTotals] so exclusive
/// tax, service charge, and order rounding are accounted for.
RefundPlan planRefund({
  required List<RefundableLine> lines,
  required Map<String, Qty> quantities,
  required Money refundable,
  Money? orderGrandTotal,
}) {
  if (orderGrandTotal != null && orderGrandTotal.rupiah < 0) {
    throw ArgumentError.value(
      orderGrandTotal,
      'orderGrandTotal',
      'must be zero or more',
    );
  }
  final effectiveLines =
      orderGrandTotal != null && lines.every((l) => l.refundableTotal == null)
      ? () {
          final totals = allocateRefundableLineTotals(orderGrandTotal, [
            for (final l in lines) l.net,
          ]);
          return [
            for (var i = 0; i < lines.length; i++)
              RefundableLine(
                id: lines[i].id,
                net: lines[i].net,
                refundableTotal: totals[i],
                quantity: lines[i].quantity,
                refundedQuantity: lines[i].refundedQuantity,
                refundedAmount: lines[i].refundedAmount,
              ),
          ];
        }()
      : lines;

  final byId = {for (final l in effectiveLines) l.id: l};
  for (final id in quantities.keys) {
    if (!byId.containsKey(id)) throw ArgumentError.value(id, 'quantities');
  }
  final items = <RefundPlanItem>[];
  RefundProblem? problem;
  for (final line in effectiveLines) {
    final qty = quantities[line.id];
    if (qty == null || qty.milli <= 0) continue;
    if (qty.milli > line.remainingQuantity.milli) {
      problem ??= RefundProblem.quantity;
      continue;
    }
    items.add(
      RefundPlanItem(
        lineId: line.id,
        quantity: qty,
        amount: line.amountFor(qty),
      ),
    );
  }
  final total = items.fold(Money.zero, (a, i) => a + i.amount);
  if (problem == null) {
    if (items.isEmpty) {
      problem = RefundProblem.empty;
    } else if (total.rupiah == 0) {
      problem = RefundProblem.zero;
    } else if (total.rupiah > refundable.rupiah ||
        (orderGrandTotal != null && total.rupiah > orderGrandTotal.rupiah)) {
      problem = RefundProblem.exceedsPaid;
    }
  }
  return RefundPlan(items: items, total: total, problem: problem);
}
