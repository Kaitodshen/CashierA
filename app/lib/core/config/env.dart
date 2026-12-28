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

  bool get isConfigured =>
      Uri.tryParse(supabaseUrl)?.hasScheme == true &&
      supabaseUrl.startsWith('http') &&
      supabaseAnonKey.isNotEmpty;
}
