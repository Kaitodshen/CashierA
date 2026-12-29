import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/auth/pin_verifier.dart';
import 'package:cashiera/core/auth/terminal_repository.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:clock/clock.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Made by pgcrypto: `select crypt('482913', gen_salt('bf', 10))`, the same
/// call `set_employee_pin` uses on the server.
const pgcryptoHash =
    r'$2a$10$0w7r1OiprK2s9g/F/C15fu/QWtSvugG1vVqWzXF3sdp50WdqEUqbq';

const eko = StaffMember(
  employeeId: 'eko',
  fullName: 'Eko Saputra',
  roleCode: 'cashier',
  permissions: {'pos.sell'},
  pinHash: pgcryptoHash,
);

void main() {
  late AppDatabase db;
  late TerminalRepository repo;
  final t0 = DateTime.utc(2026, 11, 5, 3);

  /// Fast stand-in for bcrypt: the right PIN is 482913.
  Future<bool> fakeCheck(String pin, String hash) async => pin == '482913';

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    repo = TerminalRepository(db);
    await repo.replaceRoster([eko]);
  });

  tearDown(() => db.close());

  Future<PinResult> verify(String pin, {DateTime? at}) => withClock(
    Clock.fixed(at ?? t0),
    () => PinVerifier(
      db,
      check: fakeCheck,
      enforceMonotonicLock: false,
    ).verify('eko', pin),
  );

  test('expired offline staff must refresh before entering PIN', () async {
    final now = DateTime.utc(2026, 11, 8);
    await withClock(Clock.fixed(now), () => repo.replaceRoster([eko]));
    final result = await withClock(
      Clock.fixed(now.add(const Duration(hours: 24))),
      () => PinVerifier(
        db,
        check: fakeCheck,
        maxRosterAge: const Duration(hours: 24),
      ).verify('eko', '482913'),
    );
    expect(result, isA<PinExpired>());
  });

  test('a pgcrypto bcrypt hash verifies offline', () async {
    expect(await PinVerifier.bcryptCheck('482913', pgcryptoHash), isTrue);
    expect(await PinVerifier.bcryptCheck('482914', pgcryptoHash), isFalse);
  });

  test('a garbage hash never verifies (and does not throw)', () async {
    expect(await PinVerifier.bcryptCheck('482913', 'not-a-hash'), isFalse);
  });

  test('correct PIN returns the staff member', () async {
    final result = await verify('482913');
    expect(result, isA<PinOk>());
    expect((result as PinOk).staff.fullName, 'Eko Saputra');
    expect(result.staff.can('pos.sell'), isTrue);
    expect(result.staff.can('pos.refund'), isFalse);
  });

  test('mismatch_counts_down', () async {
    final left = <int>[];
    for (var i = 0; i < 4; i++) {
      left.add(((await verify('000000')) as PinMismatch).attemptsLeft);
    }
    expect(left, [4, 3, 2, 1]);
  });

  test('fifth_wrong_locks_for_5_minutes', () async {
    for (var i = 0; i < 4; i++) {
      await verify('000000');
    }
    final fifth = await verify('000000');
    expect(fifth, isA<PinLocked>());
    expect((fifth as PinLocked).until, t0.add(const Duration(minutes: 5)));
    // Even the right PIN is refused while locked.
    expect(
      await verify('482913', at: t0.add(const Duration(minutes: 4))),
      isA<PinLocked>(),
    );
  });

  test('unlocks_after_5_minutes', () async {
    for (var i = 0; i < 5; i++) {
      await verify('000000');
    }
    final later = t0.add(const Duration(minutes: 5, seconds: 1));
    expect(await verify('482913', at: later), isA<PinOk>());
  });

  test('monotonic lockout resists OS wall-clock jump forward', () async {
    var mono = Duration.zero;
    Future<PinResult> run(String pin, DateTime wall) => withClock(
      Clock.fixed(wall),
      () => PinVerifier(
        db,
        check: fakeCheck,
        monotonicNow: () => mono,
      ).verify('eko', pin),
    );
    for (var i = 0; i < 5; i++) {
      await run('000000', t0);
    }
    // Jumping the wall clock ahead by 10 minutes while only 1 monotonic minute
    // elapsed must keep the employee locked.
    mono = const Duration(minutes: 1);
    expect(
      await run('482913', t0.add(const Duration(minutes: 10))),
      isA<PinLocked>(),
    );
    // Once 5 monotonic minutes pass, the right PIN unlocks.
    mono = const Duration(minutes: 5, seconds: 1);
    expect(
      await run('482913', t0.add(const Duration(minutes: 10))),
      isA<PinOk>(),
    );
  });

  test('success_resets_attempts', () async {
    await verify('000000');
    await verify('000000');
    await verify('482913');
    expect(((await verify('000000')) as PinMismatch).attemptsLeft, 4);
  });

  test('roster_refresh_keeps_lockout', () async {
    for (var i = 0; i < 5; i++) {
      await verify('000000');
    }
    await repo.replaceRoster([eko]);
    expect(
      await verify('482913', at: t0.add(const Duration(minutes: 1))),
      isA<PinLocked>(),
    );
  });

  test('staff without a PIN or not on the roster', () async {
    await repo.replaceRoster([
      const StaffMember(
        employeeId: 'fitri',
        fullName: 'Fitri Handayani',
        roleCode: 'cashier',
        permissions: {},
        pinHash: null,
      ),
    ]);
    final verifier = PinVerifier(db, check: fakeCheck);
    expect(await verifier.verify('fitri', '482913'), isA<PinNoPin>());
    expect(await verifier.verify('eko', '482913'), isA<PinNoPin>());
  });

  test('owners hold every permission', () {
    const owner = StaffMember(
      employeeId: 'o',
      fullName: 'Andi Pratama',
      roleCode: 'owner',
      permissions: {},
      pinHash: null,
    );
    expect(owner.can('pos.void_after_print'), isTrue);
    expect(owner.initials, 'AP');
  });

  test('concurrent wrong PIN attempts serialize and lock on the 5th', () async {
    Future<bool> slowWrong(String pin, String hash) async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return pin == '482913';
    }

    final results = await withClock(
      Clock.fixed(t0),
      () => Future.wait([
        for (var i = 0; i < 6; i++)
          PinVerifier(db, check: slowWrong).verify('eko', '000000'),
      ]),
    );
    expect(results.whereType<PinMismatch>(), hasLength(4));
    expect(results.whereType<PinLocked>(), hasLength(2));
  });

  test('savePairing clears sync_queue and local_counters when switching '
      'stores', () async {
    StoreSnapshot snapshot(String storeId, String code) => StoreSnapshot(
      store: LocalStoreRow(
        id: storeId,
        code: code,
        name: 'Store $code',
        timezone: 'Asia/Jakarta',
        fnbMode: false,
      ),
      settings: LocalStoreSettingsRow(
        storeId: storeId,
        taxEnabled: false,
        taxName: 'PPN',
        taxRateBps: 0,
        taxInclusive: true,
        serviceChargeEnabled: false,
        serviceChargeBps: 0,
        serviceChargeTaxable: false,
        roundingMode: 'none',
        roundingUnit: 100,
        discountApprovalBps: 2000,
        kasbonEnabled: false,
        receiptFooter: 'Thanks',
        receiptPaperMm: 58,
      ),
    );

    await repo.savePairing(
      const PairedDevice(
        deviceId: 'dev-a',
        deviceCode: 'T1',
        storeId: 'store-a',
        name: 'Kasir A',
      ),
      snapshot('store-a', 'STA'),
      [eko],
    );
    await db.syncQueueDao.enqueue(
      entity: 'order',
      action: 'upsert',
      clientUuid: 'q-store-a',
      payload: const {'store_id': 'store-a'},
    );
    await db
        .into(db.localCounters)
        .insert(
          LocalCountersCompanion.insert(name: 'order:T1:261105', value: 7),
        );

    // Re-pairing to a different store clears prior store's queue and counters.
    await repo.savePairing(
      const PairedDevice(
        deviceId: 'dev-b',
        deviceCode: 'T1',
        storeId: 'store-b',
        name: 'Kasir B',
      ),
      snapshot('store-b', 'STB'),
      [eko],
    );
    expect(await db.select(db.syncQueue).get(), isEmpty);
    expect(await db.select(db.localCounters).get(), isEmpty);
    final saved = await db
        .customSelect('SELECT * FROM sync_recovery')
        .getSingle();
    expect(saved.read<String>('store_id'), 'store-a');
    expect(saved.read<String>('device_id'), 'dev-a');
    expect(saved.read<String>('client_uuid'), 'q-store-a');
  });
}
