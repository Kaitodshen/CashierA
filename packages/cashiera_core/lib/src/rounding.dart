/// Integer division rounded half up, for non-negative numerators.
///
/// Gives exactly the same result as Postgres `round(n::numeric / d)`, which
/// the database uses to re-check every bill (docs/phase-0-architecture.md §4.5).
int divRoundHalfUp(int numerator, int denominator) {
  if (numerator < 0) {
    throw ArgumentError.value(numerator, 'numerator', 'must be zero or more');
  }
  if (denominator <= 0) {
    throw ArgumentError.value(denominator, 'denominator', 'must be positive');
  }
  final quotient = numerator ~/ denominator;
  final remainder = numerator % denominator;
  final roundUp = remainder >= denominator - remainder;
  return quotient + (roundUp ? 1 : 0);
}

/// Computes `round((a * b) / denominator)` half up without intermediate
/// integer overflow.
int mulDivRoundHalfUp(int a, int b, int denominator) {
  if (a < 0) {
    throw ArgumentError.value(a, 'a', 'must be zero or more');
  }
  if (b < 0) {
    throw ArgumentError.value(b, 'b', 'must be zero or more');
  }
  if (denominator <= 0) {
    throw ArgumentError.value(denominator, 'denominator', 'must be positive');
  }
  final numerator = BigInt.from(a) * BigInt.from(b);
  final den = BigInt.from(denominator);
  final quotient = numerator ~/ den;
  final remainder = numerator % den;
  final roundUp = remainder >= den - remainder;
  return (roundUp ? quotient + BigInt.one : quotient).toInt();
}
