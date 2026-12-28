import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cloudflare_turnstile/cloudflare_turnstile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Null means disabled by deployment. An empty string means cancelled.
Future<String?> captchaToken(BuildContext context, WidgetRef ref) async {
  final key = ref.read(appEnvProvider).siteKey;
  if (key.isEmpty) return null;
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) {
      void finish(String value) {
        if (ctx.mounted && (ModalRoute.of(ctx)?.isCurrent ?? false)) {
          Navigator.pop(ctx, value);
        }
      }

      return GlassDialog(
        title: const Text('Verifikasi'),
        content: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: CloudflareTurnstile(
            siteKey: key,
            baseUrl: const String.fromEnvironment(
              'TURNSTILE_BASE_URL',
              defaultValue: 'https://localhost/',
            ),
            onTokenReceived: finish,
            onTokenExpired: () => finish(''),
            onError: (_) => finish(''),
            onTimeout: () => finish(''),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => finish(''),
            child: Text(MaterialLocalizations.of(ctx).cancelButtonLabel),
          ),
        ],
      );
    },
  );
  return result ?? '';
}
