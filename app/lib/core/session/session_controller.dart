import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/auth/pairing_code.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/sync/sync_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'session_controller.g.dart';

@immutable
class SessionState {
  const new(this.mode, {this.device, this.store, this.staff});

  final AppMode mode;
  final LocalDeviceRow? device;
  final StoreSnapshot? store;

  /// The PIN-verified person on duty (terminal modes only).
  final StaffMember? staff;
}

/// The code was for another store, and the cashier kept the unsent sales.
class PairingDeclined implements Exception {
  const new();
}

/// Decides the app mode at startup and owns the transitions: pair, unlock,
/// lock, sign in, sign out.
@Riverpod(keepAlive: true)
class SessionController extends _$SessionController {
  @override
  Future<SessionState> build() async {
    if (!ref.watch(appEnvProvider).isConfigured) {
      return const SessionState(AppMode.setupRequired);
    }
    if (!kIsWeb) {
      final terminal = await ref.read(terminalRepositoryProvider).load();
      if (terminal != null) {
        return SessionState(
          AppMode.terminalLocked,
          device: terminal.device,
          store: terminal.store,
        );
      }
    }
    if (ref.read(backOfficeBackendProvider).hasStaffSession) {
      return const SessionState(AppMode.backOffice);
    }
    return const SessionState(AppMode.signedOut);
  }

  SessionState? get _current => state.value;

  /// Pairs this device as a terminal. Network calls happen first; local data
  /// is written only when all of them succeeded.
  ///
  /// Pairing with another store deletes what the earlier store never got.
  /// [confirmDiscard] is asked first with the number of unsent items; without
  /// a yes this throws [PairingDeclined] and deletes nothing.
  Future<PairedDevice> pair(
    String rawCode, {
    Future<bool> Function(int unsent)? confirmDiscard,
  }) async {
    final code = normalizePairingCode(rawCode);
    final backend = ref.read(terminalBackendProvider);
    final info = await PackageInfo.fromPlatform();
    final device = await backend.pair(
      code,
      platform: defaultTargetPlatform.name,
      appVersion: info.version,
    );
    try {
      final repo = ref.read(terminalRepositoryProvider);
      final unsent = await repo.unsentForOtherStore(device.storeId);
      if (unsent > 0 && !(await confirmDiscard?.call(unsent) ?? false)) {
        throw const PairingDeclined();
      }
      final store = await backend.fetchStore(device.storeId);
      final roster = await backend.fetchRoster();
      final last = await repo.lastPairing();
      if (last.deviceId case final previous?
          when last.storeId == device.storeId && previous != device.deviceId) {
        // The old shift still belongs to the earlier device until then. No
        // network stops the pairing; a refusal does not.
        try {
          await backend.retirePrevious(previous);
        } on BackendException catch (e) {
          debugPrint('retirePrevious: ${e.code}');
        }
      }
      await repo.savePairing(device, store, roster);
      final terminal = await repo.load();
      state = AsyncData(
        SessionState(
          AppMode.terminalLocked,
          device: terminal?.device,
          store: terminal?.store,
        ),
      );
      return device;
    } on Object {
      // `backend.pair()` already bound the anonymous session on the server;
      // drop it if fetching store/roster or saving locally failed so retrying
      // with a new pairing code never hits `already_paired`.
      try {
        await backend.signOut();
      } on Object catch (_) {
        // Best-effort cleanup; rethrow the original pairing error.
      }
      rethrow;
    }
  }

  /// Downloads the latest staff list and PIN hashes.
  Future<void> refreshRoster() async {
    try {
      final roster = await ref.read(terminalBackendProvider).fetchRoster();
      await ref.read(terminalRepositoryProvider).replaceRoster(roster);
    } on BackendException catch (e) {
      if (revocationErrorCodes.contains(e.code)) {
        await handleRevoked();
      }
      rethrow;
    }
  }

  /// Locks out and unpairs this terminal after the server reports that its
  /// device session was revoked (`not_a_member`, `device_required`,
  /// `device_revoked`).
  Future<void> handleRevoked() async {
    final current = _current;
    if (current == null || !isTerminalMode(current.mode)) return;
    await ref.read(terminalRepositoryProvider).unpair();
    try {
      await ref.read(terminalBackendProvider).signOut();
    } on Object catch (_) {
      // Local lockout must succeed even if sign-out fails offline.
    }
    state = const AsyncData(SessionState(AppMode.signedOut));
  }

  void unlock(StaffMember staff) {
    final current = _current;
    if (current == null || !isTerminalMode(current.mode)) return;
    state = AsyncData(
      SessionState(
        AppMode.terminalUnlocked,
        device: current.device,
        store: current.store,
        staff: staff,
      ),
    );
  }

  void lock() {
    final current = _current;
    if (current == null || !isTerminalMode(current.mode)) return;
    state = AsyncData(
      SessionState(
        AppMode.terminalLocked,
        device: current.device,
        store: current.store,
      ),
    );
  }

  Future<void> signIn({required String email, required String password}) async {
    await ref
        .read(backOfficeBackendProvider)
        .signIn(email: email.trim(), password: password);
    state = const AsyncData(SessionState(AppMode.backOffice));
  }

  Future<void> signOut() async {
    await ref.read(backOfficeBackendProvider).signOut();
    state = const AsyncData(SessionState(AppMode.signedOut));
  }
}
