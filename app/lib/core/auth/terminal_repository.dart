import 'dart:convert';

import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/database/tables.dart';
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

  static const _lastDeviceCursor = 'last_device';
  static const _lastStoreCursor = 'last_store';

  /// Bounded retention for archived cross-store recovery items (MED-14).
  static const maxRecoveryAge = Duration(days: 30);
  static const maxRecoveryRows = 500;

  /// The device and store this till was last paired as, also after [unpair].
  Future<({String? deviceId, String? storeId})> lastPairing() async {
    final device = await _db.select(_db.localDevice).getSingleOrNull();
    if (device != null) {
      return (deviceId: device.deviceId, storeId: device.storeId);
    }
    final deviceId = await _cursor(_lastDeviceCursor);
    final storeId = await _cursor(_lastStoreCursor);
    if (storeId != null) return (deviceId: deviceId, storeId: storeId);
    // Unpaired by an older version: the unsent items still name the store.
    for (final item in await _unsent()) {
      final payload = jsonDecode(item.payload);
      if (payload case {'store_id': final String id}) {
        return (deviceId: null, storeId: id);
      }
    }
    return (deviceId: null, storeId: null);
  }

  /// Unsent items that pairing with [storeId] would archive, because they
  /// belong to another store.
  Future<int> unsentForOtherStore(String storeId) async {
    if ((await lastPairing()).storeId == storeId) return 0;
    return (await _unsent()).length;
  }

  Future<List<SyncQueueEntry>> _unsent() => (_db.select(
    _db.syncQueue,
  )..where((q) => q.status.equalsValue(SyncStatus.done).not())).get();

  Future<String?> _cursor(String name) async => (await (_db.select(
    _db.syncCursors,
  )..where((c) => c.name.equals(name))).getSingleOrNull())?.value;

  /// Saves the pairing, store and roster together: a half-paired terminal
  /// (device row but no staff) can't happen. Pairing with the same store
  /// again keeps this till's work and sends refused items once more; another
  /// store starts clean, so nothing of the earlier store leaks into it.
  Future<void> savePairing(
    PairedDevice device,
    StoreSnapshot store,
    List<StaffMember> roster,
  ) => _db.transaction(() async {
    final previous = await lastPairing();
    final sameStore = previous.storeId == device.storeId;
    if (!sameStore) {
      await _archiveOutstanding(previous.deviceId, previous.storeId);
    }
    await _db.clearTerminalData(keepWork: sameStore);
    if (sameStore) await _db.syncQueueDao.retryAllFailed();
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

  // Keep a bounded recovery copy when a different store takes over this till.
  Future<void> _archiveOutstanding(String? deviceId, String? storeId) async {
    await _db.customStatement('''
      CREATE TABLE IF NOT EXISTS sync_recovery (
      client_uuid TEXT PRIMARY KEY, device_id TEXT, store_id TEXT,
      entity TEXT NOT NULL, action TEXT NOT NULL, payload TEXT NOT NULL,
      created_at INTEGER NOT NULL, status TEXT NOT NULL,last_error TEXT)''');
    await _db.customStatement(
      '''
      INSERT OR IGNORE INTO sync_recovery
      SELECT q.client_uuid,?,?,q.entity,q.action,
             q.payload,q.created_at,q.status,q.last_error
      FROM sync_queue q
      WHERE q.status <> 'DONE' ''',
      [deviceId, storeId],
    );
    final cutoff = clock.now().subtract(maxRecoveryAge).millisecondsSinceEpoch;
    await _db.customStatement(
      'DELETE FROM sync_recovery WHERE created_at < ?',
      [cutoff],
    );
    await _db.customStatement(
      '''
      DELETE FROM sync_recovery
      WHERE client_uuid NOT IN (
        SELECT client_uuid FROM sync_recovery
        ORDER BY created_at DESC
        LIMIT ?
      )''',
      [maxRecoveryRows],
    );
  }

  /// Purges all archived cross-store recovery rows (e.g. on hardware transfer).
  Future<void> clearSyncRecovery() async {
    await _db.customStatement('DROP TABLE IF EXISTS sync_recovery');
  }

  /// Forgets the store but keeps the till's own work, so nothing unsent is
  /// lost when it is paired again.
  Future<void> unpair() => _db.transaction(() async {
    final last = await lastPairing();
    await _db.clearTerminalData(keepWork: true);
    for (final (name, value) in [
      (_lastDeviceCursor, last.deviceId),
      (_lastStoreCursor, last.storeId),
    ]) {
      if (value == null) continue;
      await _db
          .into(_db.syncCursors)
          .insertOnConflictUpdate(
            SyncCursorsCompanion.insert(name: name, value: value),
          );
    }
  });
}
