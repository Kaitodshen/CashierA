import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/auth/terminal_backend.dart';
import 'package:cashiera/core/config/env.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/database/tables.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/core/sync/sync_transport.dart';
import 'package:cashiera/features/back_office/data/back_office_backend.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Pairs as `dev-1`, `dev-2`, ... with [storeId].
class _Backend implements TerminalBackend {
  String storeId = 'store-a';
  int paired = 0;
  int signOuts = 0;
  final retired = <String>[];

  @override
  Future<PairedDevice> pair(
    String code, {
    required String platform,
    required String appVersion,
    String? captchaToken,
  }) async {
    paired++;
    return PairedDevice(
      deviceId: 'dev-$paired',
      deviceCode: 'T$paired',
      storeId: storeId,
      name: 'Kasir',
    );
  }

  @override
  Future<void> retirePrevious(String deviceId) async => retired.add(deviceId);

  @override
  Future<List<StaffMember>> fetchRoster() async => const [];

  @override
  Future<void> signOut() async => signOuts++;

  @override
  Future<StoreSnapshot> fetchStore(String storeId) async => StoreSnapshot(
    store: LocalStoreRow(
      id: storeId,
      code: 'STA',
      name: storeId,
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
}

class _NoStaffSession implements BackOfficeBackend {
  @override
  bool get hasStaffSession => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Refuses everything until the till is paired again.
class _RevokedTransport implements SyncTransport {
  @override
  Future<SyncResponse> push(SyncQueueEntry item) async =>
      const SyncRejected(code: 'not_a_member', message: 'revoked');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late _Backend backend;
  late ProviderContainer container;
  late SessionController session;

  setUp(() async {
    PackageInfo.setMockInitialValues(
      appName: 'cashiera',
      packageName: 'cashiera',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    db = AppDatabase(NativeDatabase.memory());
    backend = _Backend();
    container = ProviderContainer(
      overrides: [
        appEnvProvider.overrideWithValue(
          const AppEnv(
            supabaseUrl: 'https://x.supabase.co',
            supabaseAnonKey: 'k',
          ),
        ),
        appDatabaseProvider.overrideWithValue(db),
        terminalBackendProvider.overrideWithValue(backend),
        syncTransportProvider.overrideWithValue(_RevokedTransport()),
        onlineProvider.overrideWith((ref) => Stream.value(false)),
        backOfficeBackendProvider.overrideWithValue(_NoStaffSession()),
      ],
    )..listen(sessionControllerProvider, (_, _) {});
    await container.read(sessionControllerProvider.future);
    session = container.read(sessionControllerProvider.notifier);

    // A till of store A at work: two unsent sales, one refused earlier, an
    // open shift and a document counter.
    await session.pair('ABCD2345');
    for (final id in ['s1', 's2', 's3']) {
      await db.syncQueueDao.enqueue(
        entity: 'order',
        action: 'upsert',
        clientUuid: id,
        payload: {'id': id, 'store_id': 'store-a'},
      );
    }
    final last = (await db.select(db.syncQueue).get()).last;
    await db.syncQueueDao.markFailed(last.id, 'shift_other_device: x');
    await db
        .into(db.localCounters)
        .insert(LocalCountersCompanion.insert(name: 'order:T1', value: 7));
    await db
        .into(db.localShifts)
        .insert(
          LocalShiftsCompanion.insert(
            id: 'shift-1',
            storeId: 'store-a',
            openedBy: 'eko',
            openedByName: 'Eko',
            openedAt: DateTime.utc(2026, 12, 22),
            openingCash: 0,
            status: 'open',
          ),
        );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  AppMode mode() => container.read(sessionControllerProvider).value!.mode;

  Future<void> revoke() async {
    await container.read(syncSchedulerProvider.notifier).syncNow();
    for (var i = 0; i < 100 && mode() != AppMode.signedOut; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(mode(), AppMode.signedOut);
  }

  Future<List<SyncStatus>> queue() async =>
      (await db.select(db.syncQueue).get()).map((q) => q.status).toList();

  test(
    'the same store: unsent sales and the shift are kept and sent',
    () async {
      await revoke();
      expect(await queue(), hasLength(3));

      await session.pair('WXYZ6789');
      expect(mode(), AppMode.terminalLocked);
      expect(await queue(), everyElement(SyncStatus.pending));
      expect(await queue(), hasLength(3));
      expect((await db.select(db.localShifts).getSingle()).id, 'shift-1');
      expect((await db.select(db.localCounters).getSingle()).value, 7);
      expect(backend.retired, ['dev-1'], reason: 'so the old shift goes on');
    },
  );

  test('another store: asks first, and a no deletes nothing', () async {
    await revoke();
    backend.storeId = 'store-b';
    int? asked;
    await expectLater(
      session.pair(
        'WXYZ6789',
        confirmDiscard: (unsent) async {
          asked = unsent;
          return false;
        },
      ),
      throwsA(isA<PairingDeclined>()),
    );
    expect(asked, 3);
    expect(await queue(), hasLength(3));
    expect(mode(), AppMode.signedOut);
    expect(backend.signOuts, greaterThan(0));

    // Back to the first store: nothing was lost.
    backend.storeId = 'store-a';
    await session.pair('MNPQ2345');
    expect(await queue(), hasLength(3));
  });

  test('another store: a yes starts clean', () async {
    await revoke();
    backend.storeId = 'store-b';
    await session.pair('WXYZ6789', confirmDiscard: (_) async => true);
    expect(await queue(), isEmpty);
    expect(await db.select(db.localShifts).get(), isEmpty);
    expect(await db.select(db.localCounters).get(), isEmpty);
    final archived = await db
        .customSelect(
          'SELECT client_uuid, store_id, device_id FROM sync_recovery',
        )
        .get();
    expect(
      archived.map((r) => r.read<String>('client_uuid')),
      unorderedEquals(['s1', 's2', 's3']),
    );
    for (final row in archived) {
      expect(row.read<String>('store_id'), 'store-a');
      expect(row.read<String>('device_id'), 'dev-1');
    }
    expect(backend.retired, isEmpty);
  });

  test('AppEnv requires HTTPS except for local loopback URLs', () {
    expect(
      const AppEnv(
        supabaseUrl: 'https://proj.supabase.co',
        supabaseAnonKey: 'k',
      ).isConfigured,
      isTrue,
    );
    expect(
      const AppEnv(
        supabaseUrl: 'http://127.0.0.1:54321',
        supabaseAnonKey: 'k',
      ).isConfigured,
      isTrue,
    );
    expect(
      const AppEnv(
        supabaseUrl: 'http://localhost:54321',
        supabaseAnonKey: 'k',
      ).isConfigured,
      isTrue,
    );
    expect(
      const AppEnv(
        supabaseUrl: 'http://evil.example.com',
        supabaseAnonKey: 'k',
      ).isConfigured,
      isFalse,
    );
    expect(
      const AppEnv(
        supabaseUrl: 'http://192.168.1.10:54321',
        supabaseAnonKey: 'k',
      ).isConfigured,
      isFalse,
    );
  });
}
