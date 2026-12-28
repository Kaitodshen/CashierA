import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<String?> askCode(BuildContext context, {String? secret}) {
  var code = '';
  return showDialog<String>(
    context: context,
    builder: (ctx) => GlassDialog(
      title: const Text('Verifikasi dua langkah'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (secret != null) ...[
              const Text(
                'Tambahkan akun CashierA di aplikasi '
                'autentikator. Simpan kunci ini secara pribadi.',
              ),
              const SizedBox(height: 12),
              SelectableText(secret),
              const SizedBox(height: 16),
            ],
            TextField(
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              maxLength: 6,
              decoration: const InputDecoration(labelText: 'Kode autentikator'),
              onChanged: (v) => code = v,
              onSubmitted: (v) {
                if (v.length == 6) Navigator.pop(ctx, v);
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(MaterialLocalizations.of(ctx).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: () {
            if (code.length == 6) Navigator.pop(ctx, code);
          },
          child: const Text('Verifikasi'),
        ),
      ],
    ),
  );
}

Future<void> enableMfa(BuildContext context, WidgetRef ref) async {
  final mfa = ref.read(supabaseClientProvider).auth.mfa;
  String? pending;
  try {
    final existing = await mfa.listFactors();
    if (!context.mounted) return;
    if (existing.totp.isNotEmpty) {
      AppToast.success(context, 'Autentikator sudah aktif.');
      return;
    }
    final enrollment = await mfa.enroll(issuer: 'CashierA');
    pending = enrollment.id;
    if (!context.mounted) return;
    final code = await askCode(context, secret: enrollment.totp!.secret);
    if (code == null) return;
    await mfa.challengeAndVerify(factorId: enrollment.id, code: code);
    pending = null;
    if (context.mounted) AppToast.success(context, 'Autentikator aktif.');
  } on Object {
    if (context.mounted) {
      AppToast.error(context, 'Periksa kode dan pengaturan MFA Supabase.');
    }
  } finally {
    if (pending != null) {
      try {
        await mfa.unenroll(pending);
      } on Object catch (_) {}
    }
  }
}
