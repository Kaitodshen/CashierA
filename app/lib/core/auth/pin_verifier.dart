import 'dart:async';

import 'package:bcrypt/bcrypt.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:clock/clock.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

sealed class PinResult {
  const new();
}

final class PinOk extends PinResult {
  const new(this.staff);
  final StaffMember staff;
}

final class PinMismatch extends PinResult {
  const new(this.attemptsLeft);
  final int attemptsLeft;
}

final class PinLocked extends PinResult {
  const new(this.until);
  final DateTime until;
}

final class PinExpired extends PinResult {
  const new();
}

final class PinNoPin extends PinResult {
  const new();
}

typedef PinHashCheck = Future<bool> Function(String pin, String hash);

/// Checks a PIN offline against the bcrypt hash the server sent in the
/// roster. Same lockout rule as `verify_employee_pin`: 5 wrong tries lock that
/// person for 5 minutes.
class PinVerifier {
  new(
    this._db, {
    PinHashCheck? check,
    this.maxRosterAge,
    Duration Function()? monotonicNow,
    this.enforceMonotonicLock = true,
  }) : _check = check ?? bcryptCheck,
       _monotonicNow = monotonicNow ?? _defaultMonotonicNow;

  final Duration? maxRosterAge;
  final bool enforceMonotonicLock;
  final Duration Function() _monotonicNow;

  static final Stopwatch _processClock = Stopwatch()..start();
  static Duration _defaultMonotonicNow() => _processClock.elapsed;

  static const maxAttempts = 5;
  static const lockDuration = Duration(minutes: 5);

  /// Per-(database, employeeId) async lock so concurrent PIN attempts cannot
  /// race past [maxAttempts].
  static final Expando<Map<String, Future<void>>> _dbLocks = Expando();

  /// Per-(database, employeeId) monotonic lockout deadlines so moving the OS
  /// wall clock forward cannot clear an active lockout in-process.
  static final Expando<Map<String, ({Duration until, DateTime wallUntil})>>
  _dbMonotonicLocks = Expando();

  final AppDatabase _db;
  final PinHashCheck _check;

  Map<String, Future<void>> get _locks =>
      _dbLocks[_db] ??= <String, Future<void>>{};

  Map<String, ({Duration until, DateTime wallUntil})> get _monoLocks =>
      _dbMonotonicLocks[_db] ??=
          <String, ({Duration until, DateTime wallUntil})>{};

  /// bcrypt is deliberately slow; run it off the UI thread.
  static Future<bool> bcryptCheck(String pin, String hash) =>
      compute(_checkpw, (pin, hash));

  Future<T> _serialized<T>(String employeeId, Future<T> Function() body) async {
    final locks = _locks;
    final previous = locks[employeeId] ?? Future<void>.value();
    final done = Completer<void>();
    final next = previous.whenComplete(() => done.future);
    locks[employeeId] = next;
    try {
      await previous;
      return await body();
    } finally {
      done.complete();
      if (identical(locks[employeeId], next)) {
        unawaited(locks.remove(employeeId));
      }
    }
  }

  Future<PinResult> verify(String employeeId, String pin) =>
      _serialized(employeeId, () => _verifyLocked(employeeId, pin));

  Future<PinResult> _verifyLocked(String employeeId, String pin) async {
    final staff = await (_db.select(
      _db.localStaff,
    )..where((s) => s.employeeId.equals(employeeId))).getSingleOrNull();
    final hash = staff?.pinHash;
    if (staff == null || hash == null || !staff.isActive) {
      return const PinNoPin();
    }

    final now = clock.now();
    final monoNow = _monotonicNow();
    if (maxRosterAge case final max?) {
      final age = now.difference(staff.syncedAt);
      if (age.isNegative || age >= max) return const PinExpired();
    }
    final monoLocks = _monoLocks;
    if (enforceMonotonicLock) {
      final monoLock = monoLocks[employeeId];
      if (monoLock != null) {
        if (monoNow < monoLock.until) {
          final remaining = monoLock.until - monoNow;
          final until = now.add(remaining);
          return PinLocked(
            until.isAfter(monoLock.wallUntil) ? until : monoLock.wallUntil,
          );
        }
        monoLocks.remove(employeeId);
      }
    }
    final attempts = await (_db.select(
      _db.pinAttempts,
    )..where((a) => a.employeeId.equals(employeeId))).getSingleOrNull();
    final lockedUntil = attempts?.lockedUntil;
    if (lockedUntil != null && lockedUntil.isAfter(now)) {
      if (enforceMonotonicLock) {
        final rem = lockedUntil.difference(now);
        final bounded = rem > lockDuration ? lockDuration : rem;
        monoLocks.putIfAbsent(
          employeeId,
          () => (until: monoNow + bounded, wallUntil: lockedUntil),
        );
      }
      return PinLocked(lockedUntil);
    }

    final matched = await _check(pin, hash);
    return await _db.transaction(() async {
      final current = await (_db.select(
        _db.pinAttempts,
      )..where((a) => a.employeeId.equals(employeeId))).getSingleOrNull();
      final currentLock = current?.lockedUntil;
      if (currentLock != null && currentLock.isAfter(now)) {
        return PinLocked(currentLock);
      }

      if (matched) {
        final latest = await (_db.select(
          _db.localStaff,
        )..where((s) => s.employeeId.equals(employeeId))).getSingleOrNull();
        if (latest == null || !latest.isActive || latest.pinHash != hash) {
          return const PinExpired();
        }
        await (_db.delete(
          _db.pinAttempts,
        )..where((a) => a.employeeId.equals(employeeId))).go();
        monoLocks.remove(employeeId);
        return PinOk(StaffMember.fromRow(latest));
      }

      // An expired lock starts a fresh round of attempts.
      final previous = currentLock != null ? 0 : current?.failedAttempts ?? 0;
      final failed = previous + 1;
      final lock = failed >= maxAttempts ? now.add(lockDuration) : null;
      await _db
          .into(_db.pinAttempts)
          .insertOnConflictUpdate(
            PinAttemptsCompanion.insert(
              employeeId: employeeId,
              failedAttempts: Value(failed),
              lockedUntil: Value(lock),
            ),
          );
      if (lock != null && enforceMonotonicLock) {
        monoLocks[employeeId] = (
          until: _monotonicNow() + lockDuration,
          wallUntil: lock,
        );
      }
      return lock != null ? PinLocked(lock) : PinMismatch(maxAttempts - failed);
    });
  }
}

bool _checkpw((String, String) args) {
  try {
    return BCrypt.checkpw(args.$1, args.$2);
  } on Object {
    return false;
  }
}
