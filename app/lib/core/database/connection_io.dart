import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/common.dart' as sqlite;

const _vault = FlutterSecureStorage(
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.unlocked_this_device,
  ),
);
const _name = 'cashiera.db.key.v1';

/// Keep the existing Drift path and migrate in place. Never replace an
/// encrypted store if its device key is unavailable.
QueryExecutor openAppDatabase() => LazyDatabase(() async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}/cashiera.sqlite');
  final existing = file.existsSync() && file.lengthSync() > 0;
  final plain = existing && hasPlainHeader(file);
  var key = await _vault.read(key: _name);
  if (key == null) {
    if (existing && !plain) throw StateError('Missing terminal key');
    final rng = Random.secure();
    key = List.generate(
      32,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await _vault.write(key: _name, value: key);
    if (await _vault.read(key: _name) != key) {
      throw StateError('Device key storage failed');
    }
  }
  return driftDatabase(
    name: 'cashiera',
    native: DriftNativeOptions(setup: cipherSetup(key, migrate: plain)),
  );
});

bool hasPlainHeader(File file) {
  final handle = file.openSync();
  try {
    return String.fromCharCodes(handle.readSync(16)) == 'SQLite format 3\x00';
  } finally {
    handle.closeSync();
  }
}

void Function(sqlite.CommonDatabase) cipherSetup(
  String key, {
  required bool migrate,
}) {
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
    throw StateError('Invalid terminal key');
  }
  return (db) {
    if (db.select('PRAGMA cipher').isEmpty) {
      throw StateError('SQLite encryption unavailable');
    }
    if (migrate) {
      db
        ..execute('PRAGMA wal_checkpoint(TRUNCATE)')
        ..execute('PRAGMA journal_mode=DELETE');
    }
    try {
      db
        ..execute("PRAGMA ${migrate ? 'rekey' : 'key'} = '$key'")
        ..select('SELECT count(*) FROM sqlite_master');
    } on sqlite.SqliteException {
      // Do not surface a statement containing key material.
      throw StateError('Unable to unlock terminal data');
    }
    db
      ..execute('PRAGMA temp_store=MEMORY')
      ..execute('PRAGMA secure_delete=ON');
  };
}
