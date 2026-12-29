import 'dart:convert';
import 'dart:js_interop';

import 'package:cashiera/app/app.dart';
import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/app/router.dart';
import 'package:cashiera/app/shell/terminal_shell.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/auth/terminal_repository.dart';
import 'package:cashiera/core/catalog/catalog_pull_service.dart';
import 'package:cashiera/core/catalog/catalog_source.dart';
import 'package:cashiera/core/catalog/catalog_sync.dart';
import 'package:cashiera/core/config/env.dart';
import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/l10n/app_language.dart';
import 'package:cashiera/core/pos/cart.dart';
import 'package:cashiera/core/pos/shift_service.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/core/sync/sync_engine.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:drift/wasm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:sqlite3/wasm.dart';
import 'package:web/web.dart' as web;

import 'checkout.dart';
import 'register.dart';

class PreviewCatalog implements CatalogSource {
  new(this.data);
  final Map<String, dynamic> data;
  List<Map<String, dynamic>> rows(String key) =>
      ((data[key] as List?) ?? const []).cast<Map<String, dynamic>>();
  @override
  Future<List<Map<String, dynamic>>> fetchChanged(
    MirrorSpec spec, {
    required DateTime since,
    required String storeId,
    required int offset,
    required int limit,
  }) async => rows(spec.table).skip(offset).take(limit).toList();
  @override
  Future<List<Tombstone>> fetchTombstones({
    required int afterId,
    int limit = 1000,
  }) async => [];
}

class PreviewSession extends SessionController {
  new(this.terminal, this.roster);
  final TerminalContext terminal;
  final List<StaffMember> roster;
  @override
  Future<SessionState> build() async => SessionState(
    AppMode.terminalUnlocked,
    device: terminal.device,
    store: terminal.store,
    staff: roster.firstWhere((s) => s.roleCode == 'cashier'),
  );
  @override
  Future<void> refreshRoster() =>
      ref.read(terminalRepositoryProvider).replaceRoster(roster);
}

class OfflinePreview extends SyncScheduler {
  @override
  SyncRunSummary? build() => null;
  @override
  Future<SyncRunSummary> syncNow() async =>
      const SyncRunSummary(sent: 0, failed: 0, stoppedByTransientError: true);
}

class StaticCatalog extends CatalogSync {
  @override
  CatalogSyncState build() => CatalogSyncState(lastPulledAt: DateTime.now());
}

class _PreviewCart extends CartController {
  new(this.register);
  final PracticeRegister register;
  @override
  Cart build() => register.current?.cart ?? super.build();
}

class _TestPrinter implements PrinterTransport {
  @override
  bool get canDiscover => false;
  @override
  Future<List<DiscoveredPrinter>> discover({
    Duration timeout = const Duration(seconds: 6),
  }) async => [];
  @override
  Future<void> send(PrinterSetting printer, Uint8List bytes) async {
    if (printer.connection != PrinterConnection.network) {
      throw const PrinterException('unsupported');
    }
    if (PrinterSetting.parseNetworkAddress(printer.address) == null) {
      throw const PrinterException('invalid_address');
    }
    // Discard the encoded test page. No sockets or physical devices.
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  var stage = 'Starting the browser database';
  try {
    if (Uri.base.host != '127.0.0.1') {
      throw StateError('Use the local demo server.');
    }
    await initializeDateFormatting();
    const name = 'cashiera-practice-v1';
    final sqlite = await WasmSqlite3.loadFromUrl(
      Uri.base.resolve('/sqlite3.wasm'),
    );
    final storage = await IndexedDbFileSystem.open(dbName: name);
    sqlite.registerVirtualFileSystem(storage, makeDefault: true);
    final db = AppDatabase(
      WasmDatabase(
        sqlite3: sqlite,
        path: '/practice.sqlite',
        fileSystem: storage,
      ),
    );
    stage = 'Loading the demo catalog';
    final source = PreviewCatalog(
      jsonDecode(await rootBundle.loadString('demo.json')) as Details,
    );
    final storeId = source.rows('stores').single['id'] as String;
    final staff = source.rows('staff').map(StaffMember.fromJson).toList();
    final repo = TerminalRepository(db);
    if (await db.select(db.localDevice).getSingleOrNull() == null) {
      await db.transaction(() async {
        await CatalogPullService(
          db: db,
          source: source,
          storeId: storeId,
        ).pull();
        stage = 'Opening the demo shift';
        await db
            .into(db.localDevice)
            .insert(
              LocalDeviceCompanion.insert(
                deviceId: 'd0000000-0000-4000-8000-000000000001',
                deviceCode: 'T1',
                storeId: storeId,
                name: 'Demo',
                pairedAt: DateTime.now(),
              ),
            );
        await repo.replaceRoster(staff);
        await PrinterRepository(db).save(
          const PrinterSetting(
            name: 'Ethernet · Simulation',
            connection: PrinterConnection.network,
            address: '192.0.2.10:9100',
            opensCashDrawer: true,
            autoPrint: true,
          ),
        );
        await ShiftService(db).open(
          storeId: storeId,
          staff: staff.firstWhere((s) => s.roleCode == 'cashier'),
          openingCash: const Money(200000),
        );
      });
    }
    final terminal = (await repo.load())!;
    // Upgrade just the original virtual fixture once. Leave user-configured
    // destinations and subsequent drawer preferences alone.
    final printers = PrinterRepository(db);
    final original = await printers.current();
    if (original?.name == 'Ethernet · Simulation' &&
        original?.address == '192.0.2.10:9100') {
      await printers.save(
        original!.copyWith(name: 'Ethernet · Practice', opensCashDrawer: true),
      );
    }
    final register = PracticeRegister(db);
    await register.restore();
    Future<void> reset() async {
      if (!web.window.confirm(
        'Clear all test sales, pending payments and demo settings?',
      )) {
        return;
      }
      await db.close();
      await storage.close();
      web.window.indexedDB.deleteDatabase(name).onsuccess = ((
        web.Event _,
      ) => web.window.location.replace('/')).toJS;
    }

    runApp(
      ProviderScope(
        overrides: [
          appEnvProvider.overrideWithValue(
            const AppEnv(supabaseUrl: '', supabaseAnonKey: ''),
          ),
          appLanguageProvider.overrideWith(
            (ref) => ref.watch(appLanguageRepositoryProvider).watch(),
          ),
          printerTransportProvider.overrideWithValue(_TestPrinter()),
          cartControllerProvider.overrideWith(() => _PreviewCart(register)),
          routerProvider.overrideWith(
            (ref) => createAppRouter(
              ref,
              webBackOffice: false,
              checkoutInProgress: () => register.current != null,
              checkout: (_, state) => PracticeCheckout(
                key: ValueKey(state.uri.toString()),
                register: register,
                initialMethod: state.uri.queryParameters['method'],
                initialCash: int.tryParse(
                  state.uri.queryParameters['amount'] ?? '',
                ),
              ),
              terminalBuilder: (_, state, child) => DemoFrame(
                register: register,
                onReset: reset,
                child: state.matchedLocation == AppRoutes.pay
                    ? child
                    : TerminalShell(child: child),
              ),
            ),
          ),
          sessionControllerProvider.overrideWith(
            () => PreviewSession(terminal, staff),
          ),
          appDatabaseProvider.overrideWithValue(db),
          catalogSyncProvider.overrideWith(StaticCatalog.new),
          syncSchedulerProvider.overrideWith(OfflinePreview.new),
          onlineProvider.overrideWith((ref) => Stream.value(false)),
        ],
        child: const CashierApp(),
      ),
    );
  } on Object catch (e, st) {
    debugPrint('$stage: $e\n$st');
    runApp(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: SelectableText('$stage\n$e'),
            ),
          ),
        ),
      ),
    );
  }
}
