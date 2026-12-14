/// Splits [amount] over [weights] in proportion, in whole rupiah, so the
/// shares add up to [amount] exactly (largest remainder method).
///
/// Each share is the floor of its exact proportion; the rupiah left over go
/// one each to the largest fractional parts, ties to the earlier entry. When
/// [amount] is at most the sum of the weights, no share exceeds its weight,
/// so a discount spread this way never pushes a line below zero.
List<int> allocateLargestRemainder(int amount, List<int> weights) {
  if (amount < 0) {
    throw ArgumentError.value(amount, 'amount', 'must be zero or more');
  }
  if (weights.any((w) => w < 0)) {
    throw ArgumentError.value(weights, 'weights', 'must be zero or more');
  }
  final bigTotal = weights.fold(BigInt.zero, (a, b) => a + BigInt.from(b));
  if (amount == 0) return List.filled(weights.length, 0);
  if (bigTotal == BigInt.zero) {
    throw ArgumentError.value(weights, 'weights', 'nothing to spread over');
  }

  final bigAmount = BigInt.from(amount);
  final shares = <int>[];
  final remainders = <(BigInt, int)>[];
  var given = 0;
  for (var i = 0; i < weights.length; i++) {
    final exact = bigAmount * BigInt.from(weights[i]);
    final share = (exact ~/ bigTotal).toInt();
    shares.add(share);
    given += share;
    remainders.add((exact % bigTotal, i));
  }
  remainders.sort((a, b) {
    final byRemainder = b.$1.compareTo(a.$1);
    return byRemainder != 0 ? byRemainder : a.$2.compareTo(b.$2);
  });
  for (var k = 0; k < amount - given; k++) {
    shares[remainders[k].$2] += 1;
  }
  return shares;
}
