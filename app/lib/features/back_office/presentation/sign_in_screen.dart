import 'package:cashiera/core/auth/captcha.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/core/config/desk.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/back_office/presentation/account_security.dart';
import 'package:cashiera/features/back_office/presentation/admin_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class SignInScreen extends ConsumerStatefulWidget {
  const new({super.key});
  @override
  ConsumerState<SignInScreen> createState() => _SignInScreenState();
}

enum _Step { login, request, reset }

class _SignInScreenState extends ConsumerState<SignInScreen> {
  final _formKey = GlobalKey<FormState>();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _otp = TextEditingController();
  bool _busy = false;
  bool _hidden = true;
  _Step _step = _Step.login;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _otp.dispose();
    super.dispose();
  }

  void _switch(_Step next) {
    _password.clear();
    _otp.clear();
    setState(() {
      _step = next;
      _hidden = true;
    });
  }

  Future<bool> _verify() async {
    final auth = ref.read(supabaseClientProvider).auth;
    final mfa = auth.mfa;
    final level = mfa.getAuthenticatorAssuranceLevel();
    if (level.nextLevel != AuthenticatorAssuranceLevels.aal2 ||
        level.currentLevel == AuthenticatorAssuranceLevels.aal2) {
      return true;
    }
    final factors = (await mfa.listFactors()).totp;
    if (!mounted || factors.isEmpty) return false;
    final code = await askCode(context);
    if (code == null) return false;
    await mfa.challengeAndVerify(factorId: factors.first.id, code: code);
    return true;
  }

  Future<void> _submit() async {
    if (_busy || !_formKey.currentState!.validate()) return;
    final english = Localizations.localeOf(context).languageCode == 'en';
    final email = _email.text.trim();
    setState(() => _busy = true);
    final controller = ref.read(sessionControllerProvider.notifier);
    var partial = false;
    try {
      final token = await captchaToken(context, ref);
      if (token == '' || !mounted) return;
      final auth = ref.read(supabaseClientProvider).auth;
      if (_step == _Step.request) {
        await auth.resetPasswordForEmail(email, captchaToken: token);
        if (mounted) _switch(_Step.reset);
        return;
      }
      partial = true;
      if (_step == _Step.reset) {
        await auth.verifyOTP(
          email: email,
          token: _otp.text.trim(),
          type: OtpType.recovery,
          captchaToken: token,
        );
        if (!mounted || !await _verify()) return;
        await auth.updateUser(UserAttributes(password: _password.text));
        if (mounted) {
          _switch(_Step.login);
          AppToast.success(
            context,
            english
                ? 'Sign in with your new password.'
                : 'Masuk dengan kata sandi baru.',
          );
        }
        return;
      }
      try {
        await controller.signIn(
          email: email,
          password: _password.text,
          captchaToken: token,
        );
      } on BackendException catch (e) {
        if (e.code != 'mfa') rethrow;
        if (!mounted || !await _verify()) return;
        await controller.finishLogin();
      }
      partial = false;
    } on Object catch (e) {
      if (mounted) {
        AppToast.error(
          context,
          e is BackendException && e.code == 'not_staff'
              ? context.l10n.adminNotStaff
              : english
              ? 'Check your details, verification code and connection.'
              : 'Periksa data, kode verifikasi, dan koneksi Anda.',
        );
      }
    } finally {
      if (partial && mounted) await controller.signOut();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final en = Localizations.localeOf(context).languageCode == 'en';
    final size = MediaQuery.sizeOf(context);
    final wide = size.width >= 900 && size.height >= 510;
    final title = switch (_step) {
      _Step.login => l.adminSignInTitle,
      _Step.request => en ? 'Recover account' : 'Pulihkan akun',
      _Step.reset => en ? 'New password' : 'Kata sandi baru',
    };
    final form = AutofillGroup(
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'BACK OFFICE',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                letterSpacing: 2,
                color: adminGreen,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              title,
              style: const TextStyle(
                color: adminInk,
                fontWeight: FontWeight.w800,
                fontSize: 30,
                letterSpacing: -1,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              _step == _Step.reset
                  ? (en
                        ? 'Enter the code from your email.'
                        : 'Masukkan kode yang dikirim ke email Anda.')
                  : (en
                        ? 'Use your store account to continue.'
                        : 'Gunakan akun toko untuk melanjutkan.'),
            ),
            const SizedBox(height: 32),
            TextFormField(
              key: const Key('sign-in-email'),
              controller: _email,
              enabled: !_busy && _step != _Step.reset,
              keyboardType: TextInputType.emailAddress,
              autofillHints: const [AutofillHints.email],
              decoration: InputDecoration(
                labelText: l.adminEmail,
                prefixIcon: const Icon(Icons.mail_outline),
              ),
              validator: (v) =>
                  RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$')
                      .hasMatch(v?.trim() ?? '')
                  ? null
                  : l.adminEmailInvalid,
            ),
            if (_step == _Step.reset) ...[
              const SizedBox(height: 20),
              TextFormField(
                controller: _otp,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: en ? 'Email code' : 'Kode email',
                ),
                validator: (v) =>
                    RegExp(r'^\d{6,10}$').hasMatch(v?.trim() ?? '')
                    ? null
                    : (en ? 'Check code' : 'Periksa kode'),
              ),
            ],
            if (_step != _Step.request) ...[
              const SizedBox(height: 20),
              TextFormField(
                key: const Key('sign-in-password'),
                controller: _password,
                enabled: !_busy,
                obscureText: _hidden,
                autofillHints: [
                  if (_step == _Step.reset)
                    AutofillHints.newPassword
                  else
                    AutofillHints.password,
                ],
                decoration: InputDecoration(
                  labelText: l.adminPassword,
                  prefixIcon: const Icon(Icons.lock_outline),
                  suffixIcon: IconButton(
                    tooltip: en ? 'Show or hide' : 'Tampilkan atau sembunyikan',
                    icon: Icon(
                      _hidden
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    onPressed: () => setState(() => _hidden = !_hidden),
                  ),
                ),
                validator: (v) =>
                    (v?.length ?? 0) >= 8 ? null : l.adminPasswordShort,
                onFieldSubmitted: (_) => _submit(),
              ),
            ],
            const SizedBox(height: 24),
            FilledButton.icon(
              key: const Key('sign-in-submit'),
              style: FilledButton.styleFrom(
                backgroundColor: adminGreen,
                minimumSize: const Size(48, 54),
              ),
              onPressed: _busy ? null : _submit,
              icon: const Icon(Icons.arrow_forward_rounded),
              iconAlignment: IconAlignment.end,
              label: Text(switch (_step) {
                _Step.login => l.adminSignIn,
                _Step.request => en ? 'Send code' : 'Kirim kode',
                _Step.reset => en ? 'Save password' : 'Simpan kata sandi',
              }),
            ),
            if (_busy) const LinearProgressIndicator(),
            const SizedBox(height: 8),
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _switch(
                      _step == _Step.login ? _Step.request : _Step.login,
                    ),
              child: Text(
                _step == _Step.login
                    ? (en ? 'Forgot password?' : 'Lupa kata sandi?')
                    : l.adminSignIn,
              ),
            ),
            if (deskValue('url') != null)
              OutlinedButton.icon(
                onPressed: openDesk,
                icon: const Icon(Icons.tablet_mac_outlined),
                label: const Text('iPad & AltServer'),
              ),
          ],
        ),
      ),
    );
    return Theme(
      data: Theme.of(context).copyWith(
        inputDecorationTheme: adminFields(Theme.of(context)),
        colorScheme: Theme.of(context).colorScheme
            .copyWith(primary: adminGreen),
      ),
      child: Scaffold(
        backgroundColor: adminPaper,
        body: SafeArea(
          child: Row(
            children: [
              if (wide)
                Expanded(
                  child: ColoredBox(
                    color: adminInk,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        const CustomPaint(painter: _StoreArt()),
                        Padding(
                          padding: const EdgeInsets.all(48),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const AdminBrand(),
                              const Spacer(),
                              Text(
                                en
                                    ? 'Your store, at a glance.'
                                    : 'Toko Anda dalam satu tampilan.',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 34,
                                  fontWeight: FontWeight.w800,
                                  height: 1.16,
                                  letterSpacing: -1,
                                ),
                              ),
                              const SizedBox(height: 14),
                              Text(
                                en
                                    ? 'Sales, inventory and shifts'
                                    : 'Penjualan, stok, dan shift',
                                style: const TextStyle(
                                  color: adminMint,
                                  fontSize: 17,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: Column(
                  children: [
                    if (!wide)
                      const ColoredBox(
                        color: adminInk,
                        child: SizedBox(
                          width: double.infinity,
                          child: Padding(
                            padding: EdgeInsets.all(22),
                            child: AdminBrand(),
                          ),
                        ),
                      ),
                    Expanded(
                      child: Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(28),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 462),
                            child: AdminSurfaces(
                              child: GlassCard(
                                padding: EdgeInsets.all(wide ? 32 : 20),
                                child: form,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// Storefront illustration for offline sign-in.
class _StoreArt extends CustomPainter {
  const new();
  @override
  void paint(Canvas c, Size s) {
    if (s.height < 520) return;
    final unit = (s.shortestSide / 540).clamp(0.5, 1.25);
    c
      ..translate(s.width / 2, s.height * .44)
      ..scale(unit);
    final pen = Paint();
    void box(
      double x,
      double y,
      double w,
      double h,
      Color color, [
      double r = 8,
    ]) {
      c.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(x, y, w, h), Radius.circular(r)),
        pen..color = color,
      );
    }

    for (var i = 0; i < 3; i++) {
      c.drawCircle(
        Offset.zero,
        172 + i * 42,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0xff244055),
      );
    }
    box(-135, -82, 270, 186, const Color(0xffddf5e9), 14);
    box(-110, -22, 119, 93, const Color(0xff23615f));
    box(29, -22, 78, 126, adminGreen, 5);
    box(40, -12, 56, 49, adminMint, 4);
    box(39, 53, 9, 9, Colors.white);
    for (var i = 0; i < 8; i++) {
      final x = -152.0 + i * 38;
      final color = i.isEven ? adminMint : const Color(0xff2eab90);
      c.drawPath(
        Path()
          ..moveTo(x + 16 - i * 4, -104)
          ..relativeLineTo(34, 0)
          ..lineTo(x + 38, -63)
          ..lineTo(x, -63)
          ..close(),
        pen..color = color,
      );
      box(x, -72, 38, 33, color, 16);
    }
    for (var i = 0; i < 4; i++) {
      final h = 16.0 + i * 12;
      box(-94 + i * 23, 55 - h, 14, h, adminMint, 3);
    }
    box(-164, 104, 328, 6, const Color(0xff66c4aa));
  }

  @override
  bool shouldRepaint(_StoreArt oldDelegate) => false;
}
