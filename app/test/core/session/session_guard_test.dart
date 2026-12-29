import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/core/session/session_guard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _Auth extends Fake implements GoTrueClient {
  @override
  Stream<AuthState> get onAuthStateChange => const Stream.empty();
}

class _Client extends Fake implements SupabaseClient {
  @override
  final auth = _Auth();
}

class _Session extends SessionController {
  new(this.mode);
  final AppMode mode;
  AppMode? get current => state.value?.mode;

  @override
  Future<SessionState> build() async => SessionState(mode);

  @override
  Future<void> checkAdmin() async {}

  @override
  Future<void> signOut() async {
    state = const AsyncData(SessionState(AppMode.signedOut));
  }
}

void main() {
  Future<_Session> mount(WidgetTester tester, AppMode mode) async {
    final client = _Client();
    final session = _Session(mode);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          supabaseClientProvider.overrideWithValue(client),
          sessionControllerProvider.overrideWith(() => session),
          onlineProvider.overrideWith((ref) => const Stream.empty()),
        ],
        child: const SessionGuard(child: MaterialApp(home: SizedBox.expand())),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    return session;
  }

  testWidgets('terminal locks after five idle minutes', (tester) async {
    final session = await mount(tester, AppMode.terminalUnlocked);
    await tester.pump(const Duration(minutes: 5));
    expect(session.current, AppMode.terminalLocked);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('backgrounding immediately locks an unlocked till', (
    tester,
  ) async {
    final session = await mount(tester, AppMode.terminalUnlocked);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(session.current, AppMode.terminalLocked);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('admin activity resets the 15 minute idle timer', (tester) async {
    final session = await mount(tester, AppMode.backOffice);
    await tester.pump(const Duration(minutes: 14));
    await tester.tapAt(const Offset(20, 20));
    await tester.pump(const Duration(minutes: 2));
    expect(session.current, AppMode.backOffice);
    await tester.pump(const Duration(minutes: 13));
    expect(session.current, AppMode.signedOut);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('inactive lifecycle state covers sensitive screen content', (
    tester,
  ) async {
    await mount(tester, AppMode.terminalUnlocked);
    final cover = find.byWidgetPredicate(
      (w) => w is ColoredBox && w.color == Colors.white,
    );
    expect(cover, findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(cover, findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(cover, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
