import 'package:cashiera/core/config/desk.dart';

/// Build-time configuration, passed with `--dart-define` (never committed):
///
///     flutter run --dart-define=SUPABASE_URL=https://xyz.supabase.co \
///                 --dart-define=SUPABASE_ANON_KEY=<publishable key> \
///                 --dart-define=PAYMENT_GATEWAY=midtrans
class AppEnv {
  const new({
    required this.supabaseUrl,
    required this.supabaseAnonKey,
    this.siteKey = '',
    this.paymentGateway = '',
  });

  factory fromEnvironment() => AppEnv(
    siteKey:
        deskValue('site') ?? const String.fromEnvironment('TURNSTILE_SITE_KEY'),
    supabaseUrl:
        deskValue('url') ?? const String.fromEnvironment('SUPABASE_URL'),
    supabaseAnonKey:
        deskValue('key') ?? const String.fromEnvironment('SUPABASE_ANON_KEY'),
    // ignore: avoid_redundant_argument_values, set by --dart-define
    paymentGateway: const String.fromEnvironment('PAYMENT_GATEWAY'),
  );

  final String supabaseUrl;
  final String supabaseAnonKey;

  /// Dynamic QRIS: `midtrans` (Edge Functions), `mock` (demo, pays itself
  /// after a few seconds) or empty (gateway methods hidden).
  final String paymentGateway;
  final String siteKey;

  bool get isConfigured {
    final uri = Uri.tryParse(supabaseUrl);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return false;
    if (supabaseAnonKey.isEmpty) return false;
    if (uri.scheme == 'https') return true;
    return uri.scheme == 'http' && _isLoopbackHost(uri.host);
  }

  static bool _isLoopbackHost(String host) {
    final lower = host.toLowerCase();
    return lower == 'localhost' || lower == '127.0.0.1' || lower == '::1';
  }
}
