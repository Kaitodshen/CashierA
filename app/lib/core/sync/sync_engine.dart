import 'dart:async';
import 'dart:math';

import 'package:cashiera/core/sync/sync_queue_dao.dart';
import 'package:cashiera/core/sync/sync_transport.dart';
import 'package:clock/clock.dart';

/// Server rejection codes indicating this terminal is no longer paired/active
/// and must be locked out locally.
const revocationErrorCodes = {
  'not_a_member',
  'device_required',
  'device_revoked',
};

/// Retry delay after [retryCount] earlier failures: 2 s, 4 s, 8 s ... capped
/// at 300 s, plus up to 20% jitter so terminals don't retry in lockstep.
Duration retryDelay(int retryCount, {Random? random}) {
  final exponent = retryCount.clamp(0, 30);
  final seconds = min(300, 2 << exponent);
  final jitter = random == null ? 0.0 : random.nextDouble() * 0.2;
  return Duration(milliseconds: (seconds * 1000 * (1 + jitter)).round());
}

class SyncRunSummary {
  const new({
    required this.sent,
    required this.failed,
    required this.stoppedByTransientError,
    this.skippedBecauseBusy = false,
    this.deviceRevoked = false,
  });

  const new busy()
    : sent = 0,
      failed = 0,
      stoppedByTransientError = false,
      skippedBecauseBusy = true,
      deviceRevoked = false;

  final int sent;
  final int failed;
  final bool stoppedByTransientError;
  final bool skippedBecauseBusy;
  final bool deviceRevoked;
}

/// Drains the outbox oldest-first. One run at a time.
class SyncEngine {
  /// [jitter] spreads retries of many terminals apart; tests turn it off to
  /// assert exact retry times.
  new({
    required this.dao,
    required this.transport,
    bool jitter = true,
    Random? random,
  }) : _random = jitter ? (random ?? Random()) : null;

  final SyncQueueDao dao;
  final SyncTransport transport;
  final Random? _random;
  bool _running = false;
  Completer<void>? _runDone;
  Future<void>? _recovering;

  /// Call once at startup, before the first [runOnce]. Serialized against
  /// [runOnce] so an active sync run can neither overtake an interrupted item
  /// nor have its own in-flight item reset back to PENDING.
  Future<void> recoverInterrupted() {
    final existing = _recovering;
    if (existing != null) return existing;
    late final Future<void> future;
    future = () async {
      try {
        while (_runDone != null) {
          await _runDone!.future;
        }
        await dao.resetInterrupted();
      } finally {
        if (identical(_recovering, future)) _recovering = null;
      }
    }();
    _recovering = future;
    return future;
  }

  Future<SyncRunSummary> runOnce() async {
    while (_recovering != null) {
      await _recovering;
    }
    if (_running) return const SyncRunSummary.busy();
    _running = true;
    final runDone = Completer<void>();
    _runDone = runDone;
    var sent = 0;
    var failed = 0;
    try {
      while (true) {
        final now = clock.now();
        final item = await dao.nextDue(now);
        if (item == null) break;
        await dao.markSyncing(item.id);
        try {
          final response = await transport.push(item);
          switch (response) {
            case SyncApplied() || SyncDuplicate():
              await dao.markDone(item.id);
              sent++;
            case SyncRejected(:final code, :final message):
              if (revocationErrorCodes.contains(code)) {
                await dao.release(item.id, '$code: $message');
                return SyncRunSummary(
                  sent: sent,
                  failed: failed,
                  stoppedByTransientError: false,
                  deviceRevoked: true,
                );
              }
              await dao.markFailed(item.id, '$code: $message');
              failed++;
          }
        } on FormatException catch (error) {
          await dao.markFailed(item.id, 'format_error: ${error.message}');
          failed++;
        } on SyncPermanentException catch (error) {
          if (revocationErrorCodes.contains(error.code)) {
            await dao.release(item.id, '${error.code}: ${error.message}');
            return SyncRunSummary(
              sent: sent,
              failed: failed,
              stoppedByTransientError: false,
              deviceRevoked: true,
            );
          }
          await dao.markFailed(item.id, '${error.code}: ${error.message}');
          failed++;
        } on Object catch (error) {
          if (error is TypeError) {
            await dao.markFailed(item.id, 'type_error: $error');
            failed++;
            continue;
          }
          // Transient (network, server): never drop the item; compute retry
          // backoff from post-failure time so timeouts don't retry at once.
          final message = error is SyncTransientException
              ? error.message
              : error.toString();
          final failedAt = clock.now();
          await dao.scheduleRetry(
            item.id,
            failedAt.add(retryDelay(item.retryCount, random: _random)),
            message,
          );
          return SyncRunSummary(
            sent: sent,
            failed: failed,
            stoppedByTransientError: true,
          );
        }
      }
      return SyncRunSummary(
        sent: sent,
        failed: failed,
        stoppedByTransientError: false,
      );
    } finally {
      _running = false;
      if (identical(_runDone, runDone)) _runDone = null;
      if (!runDone.isCompleted) runDone.complete();
    }
  }
}
