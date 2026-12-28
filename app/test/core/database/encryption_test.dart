import 'dart:io';

import 'package:cashiera/core/database/connection_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  for (final legacy in [true, false]) {
    test('encrypted terminal preserves data, legacy=$legacy', () {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/store.sqlite');
      final key = 'a' * 64;
      var db = sqlite3.open(file.path);
      if (!legacy) cipherSetup(key, migrate: false)(db);
      db.execute(
        'CREATE TABLE sales (total INTEGER); INSERT INTO sales VALUES (13500)',
      );
      if (legacy) {
        expect(hasPlainHeader(file), isTrue);
        cipherSetup(key, migrate: true)(db);
      }
      db.close();
      expect(hasPlainHeader(file), isFalse);
      db = sqlite3.open(file.path);
      expect(() => cipherSetup('b' * 64, migrate: false)(db), throwsStateError);
      db.close();
      db = sqlite3.open(file.path);
      cipherSetup(key, migrate: false)(db);
      expect(db.select('SELECT total FROM sales').single['total'], 13500);
      db.close();
    });
  }
}
