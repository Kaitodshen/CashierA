import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The language picked on this terminal. Stored as a named counter (its
/// place in [languages] plus one; missing means the device's language), so
/// no schema change is needed.
class AppLanguageRepository {
  const new(this._db);

  final AppDatabase _db;

  static const counterName = 'ui.language';
  static const languages = ['id', 'en'];

  Stream<String?> watch() =>
      (_db.select(_db.localCounters)..where((c) => c.name.equals(counterName)))
          .watchSingleOrNull()
          .map((row) => languages.elementAtOrNull((row?.value ?? 9) - 1));

  Future<void> set(String language) => _db
      .into(_db.localCounters)
      .insertOnConflictUpdate(
        LocalCountersCompanion.insert(
          name: counterName,
          value: languages.indexOf(language) + 1,
        ),
      );
}

final appLanguageRepositoryProvider = Provider<AppLanguageRepository>(
  (ref) => AppLanguageRepository(ref.watch(appDatabaseProvider)),
);

/// Null follows the device; the back office (web) always does.
final appLanguageProvider = StreamProvider<String?>(
  (ref) => kIsWeb || !ref.watch(appEnvProvider).isConfigured
      ? Stream.value(null)
      : ref.watch(appLanguageRepositoryProvider).watch(),
);
