import 'dart:convert';

import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:clock/clock.dart';
import 'package:drift/drift.dart';

/// What a paired terminal keeps locally: its pairing, its store, its staff.
class TerminalContext {
  const new({required this.device, required this.store});

  final LocalDeviceRow device;
  final StoreSnapshot? store;
}

class TerminalRepository {
  new(this._db);

  final AppDatabase _db;

  /// Saves the pairing, store and roster together: a half-paired terminal
  /// (device row but no staff) can't happen. When pairing to a different
  /// store/device (or after unpairing), clears stale outbox rows and counters
  /// so prior store payloads never leak or push under the new session.
  Future<void> savePairing(
    PairedDevice device,
    StoreSnapshot store,
    List<StaffMember> roster,
  ) => _db.transaction(() async {
    final previous = await _db.select(_db.localDevice).getSingleOrNull();
    final sameDevice =
        previous != null &&
        previous.deviceId == device.deviceId &&
        previous.storeId == device.storeId;
    if (!sameDevice) await _archiveOutstanding();
    await _db.clearTerminalData(
      clearOutbox: !sameDevice,
      clearCounters: !sameDevice,
    );
    await _db
        .into(_db.localDevice)
        .insert(
          LocalDeviceCompanion.insert(
            deviceId: device.deviceId,
            deviceCode: device.deviceCode,
            storeId: device.storeId,
            name: device.name,
            pairedAt: clock.now(),
          ),
        );
    await saveStore(store);
    await replaceRoster(roster);
  });

  Future<TerminalContext?> load() async {
    final device = await _db.select(_db.localDevice).getSingleOrNull();
    if (device == null) return null;
    final store = await (_db.select(
      _db.localStores,
    )..where((s) => s.id.equals(device.storeId))).getSingleOrNull();
    final settings = await (_db.select(
      _db.localStoreSettings,
    )..where((s) => s.storeId.equals(device.storeId))).getSingleOrNull();
    return TerminalContext(
      device: device,
      store: store == null || settings == null
          ? null
          : StoreSnapshot(store: store, settings: settings),
    );
  }

  Future<void> saveStore(StoreSnapshot snapshot) => _db.batch((b) {
    b
      ..insert(
        _db.localStores,
        snapshot.store,
        mode: InsertMode.insertOrReplace,
      )
      ..insert(
        _db.localStoreSettings,
        snapshot.settings,
        mode: InsertMode.insertOrReplace,
      );
  });

  /// Replaces the roster. Wrong-PIN counters live in another table, so a
  /// refresh never lifts a lockout.
  Future<void> replaceRoster(List<StaffMember> roster) =>
      _db.transaction(() async {
        final now = clock.now();
        await _db.delete(_db.localStaff).go();
        await _db.batch((b) {
          b.insertAll(_db.localStaff, [
            for (final s in roster)
              LocalStaffCompanion.insert(
                employeeId: s.employeeId,
                fullName: s.fullName,
                roleCode: s.roleCode,
                permissions: jsonEncode(s.permissions.toList()..sort()),
                pinHash: Value(s.pinHash),
                isActive: s.isActive,
                syncedAt: now,
              ),
          ]);
        });
      });

  Stream<List<StaffMember>> watchStaff() =>
      (_db.select(_db.localStaff)
            ..where((s) => s.isActive.equals(true))
            ..orderBy([(s) => OrderingTerm.asc(s.fullName)]))
          .watch()
          .map((rows) => rows.map(StaffMember.fromRow).toList());

  // Kept outside the live queue: a replacement terminal never replays
  // another device's sales. A manager can reconcile by original client UUID.
  Future<void> _archiveOutstanding() async {
    await _db.customStatement('''
      CREATE TABLE IF NOT EXISTS sync_recovery (
      client_uuid TEXT PRIMARY KEY, device_id TEXT, store_id TEXT,
      entity TEXT NOT NULL, action TEXT NOT NULL, payload TEXT NOT NULL,
      created_at INTEGER NOT NULL, status TEXT NOT NULL,last_error TEXT)''');
    await _db.customStatement('''
      INSERT OR IGNORE INTO sync_recovery
      SELECT q.client_uuid,d.device_id,d.store_id,q.entity,q.action,
             q.payload,q.created_at,q.status,q.last_error
      FROM sync_queue q LEFT JOIN local_device d ON 1=1
      WHERE q.status <> 'DONE' ''');
  }

  Future<void> unpair() => _db.transaction(() async {
    await _archiveOutstanding();
    await _db.clearTerminalData(clearOutbox: true, clearCounters: true);
  });
}
