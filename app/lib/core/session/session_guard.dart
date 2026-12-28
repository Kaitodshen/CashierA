import 'dart:async';

import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class SessionGuard extends ConsumerStatefulWidget {
  const new({required this.child, super.key});
  final Widget child;

  @override
  ConsumerState<SessionGuard> createState() => _SessionGuardState();
}

class _SessionGuardState extends ConsumerState<SessionGuard>
    with WidgetsBindingObserver {
  Timer? _idle;
  Timer? _check;
  Timer? _offline;
  StreamSubscription<AuthState>? _events;
  bool _checking = false;
  bool _hidden = false;
  AppMode? get _mode => ref.read(sessionControllerProvider).value?.mode;
  SessionController get _controller =>
      ref.read(sessionControllerProvider.notifier);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_key);
    _events = ref
        .read(supabaseClientProvider)
        .auth
        .onAuthStateChange
        .listen(
          (event) {
            if (mounted &&
                event.event == AuthChangeEvent.signedOut &&
                _mode == AppMode.backOffice) {
              ref.invalidate(sessionControllerProvider);
            }
          },
          onError: (Object _) {
            if (mounted && _mode == AppMode.backOffice) {
              unawaited(_controller.signOut());
            }
          },
        );
    _check = Timer.periodic(
      const Duration(minutes: 5),
      (_) => unawaited(_refresh()),
    );
    ref.listenManual(onlineProvider, (_, next) {
      if (next.value ?? false) unawaited(_refresh());
    });
    ref.listenManual(sessionControllerProvider, (previous, next) {
      if (!next.hasValue) return;
      _activity();
      if (next.value?.device?.deviceId != previous?.value?.device?.deviceId ||
          next.value?.mode == AppMode.terminalUnlocked) {
        unawaited(Future.microtask(_refresh));
      }
    }, fireImmediately: true);
  }

  Future<void> _refresh() async {
    if (!mounted || _checking) return;
    _checking = true;
    try {
      final mode = _mode;
      if (mode == AppMode.backOffice) await _controller.checkAdmin();
      if (mode != null && isTerminalMode(mode)) {
        await _controller.refreshRoster();
        if (!mounted) return;
        _offline?.cancel();
        _offline = Timer(const Duration(hours: 24), _lockTerminal);
      }
    } on Object {
      // Offline PIN checks enforce their own roster age limit.
      if (mounted && _mode == AppMode.terminalUnlocked) {
        final row = ref.read(sessionControllerProvider).value?.staff;
        final db = ref.read(appDatabaseProvider);
        final local =
            await (db.select(db.localStaff)
                  ..where((s) => s.employeeId.equals(row?.employeeId ?? '')))
                .getSingleOrNull();
        if (!mounted) return;
        final age = local == null
            ? const Duration(days: 2)
            : DateTime.now().difference(local.syncedAt);
        _offline?.cancel();
        _offline = Timer(
          age.isNegative ? Duration.zero : const Duration(hours: 24) - age,
          _lockTerminal,
        );
      }
    } finally {
      _checking = false;
    }
  }

  void _lockTerminal() {
    if (mounted && _mode == AppMode.terminalUnlocked) _controller.lock();
  }

  bool _key(KeyEvent event) {
    _activity();
    return false;
  }

  void _activity() {
    _idle?.cancel();
    if (_mode == AppMode.terminalUnlocked) {
      _idle = Timer(const Duration(minutes: 5), _lockTerminal);
    }
    if (_mode == AppMode.backOffice) {
      _idle = Timer(const Duration(minutes: 15), () {
        if (mounted && _mode == AppMode.backOffice) {
          unawaited(_controller.signOut());
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(
      () => _hidden =
          state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused,
    );
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _lockTerminal();
    }
    if (!_hidden) unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_key);
    unawaited(_events?.cancel());
    _idle?.cancel();
    _offline?.cancel();
    _check?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _activity(),
    onPointerSignal: (_) => _activity(),
    child: Stack(
      // This guard is mounted above MaterialApp and its Directionality.
      alignment: Alignment.topLeft,
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_hidden) const ColoredBox(color: Colors.white),
      ],
    ),
  );
}
