# Deploying CashierA

How to put CashierA into production: the Supabase project, the Midtrans gateway, the Android and Windows terminals, and the web back office. Work through [checklist.md](checklist.md) as you go.

For the private iPad build and the Windows admin, follow [CashierA Desk and iPad](desk-ipad.md).

## 1. Supabase project

These steps assume a **new project**. For an existing installation, follow the [upgrade checks](checklist.md#existing-installations) first. Stop if the remote migration history and repository disagree. A successful build alone does not establish that the database and Edge Functions are ready.

1. Create a project on the **Pro plan** (the Free plan pauses idle projects and has no backups; risk R7 in the architecture). Pick the Singapore region (`ap-southeast-1`), the closest to Indonesia.
2. Turn on **Authentication → Sign In / Providers → Allow anonymous sign-ins**, which terminals need to pair. Turn on CAPTCHA (Cloudflare Turnstile) as well.
3. Link the project and push the schema from the repository root. CLI 3.0 targets the local database unless you pass `--remote`:

   ```bash
   npx supabase@3.0.0 login
   npx supabase@3.0.0 link --project-ref <project-ref>
   npx supabase@3.0.0 db push --remote
   ```

   This applies `supabase/migrations/*` in order. Never add `--include-seed` in production: the seed holds demo stores, staff and PINs.
4. Create the first owner:
   - Make their login under **Authentication → Users → Add user** (email and a strong password, tick **Auto Confirm User**).
   - Run `supabase/production/first_owner.sql` once in the **SQL Editor**, with its four values changed.
   - After that, everything else is done from the back office: **Settings → Stores** to add stores, **Settings → Staff** to add staff, set PINs and invite managers.
5. Under **Authentication → URL configuration**, set the site URL to the back-office address (section 5).
6. Configure Cloudflare Turnstile (CAPTCHA) for production before exposing anonymous sign-ins: put the Turnstile secret key in Supabase Auth, and set `TURNSTILE_SITE_KEY` and `TURNSTILE_BASE_URL` in `app/config/prod.json` (section 3) and GitHub Actions variables (for iPad builds). Also configure Supabase's anonymous sign-in rate limit as defense in depth. Only leave CAPTCHA off temporarily during isolated initial setup, and test pairing and sign-in with Turnstile enabled before go-live.

## 1a. Staff invitations

Managers get their back-office login by email from **Settings → Staff → Invite to back office**. The `staff-invite` function creates the login, and the person sets a password on `/admin/set-password`. It needs the back office to be online at its HTTPS address (section 5).

1. Tell the function where the back office is, then deploy it:

   ```bash
   npx supabase@3.0.0 secrets set SITE_URL=https://<back-office address>
   ```

   ```bash
   npx supabase@3.0.0 functions deploy staff-invite
   ```

2. Change the invitation email so its link fits the app's routes. In **Authentication → Email Templates → Invite user**, make the link:

   ```text
   {{ .SiteURL }}/?token_hash={{ .TokenHash }}&type=invite#/admin/set-password
   ```

   The default link puts the sign-in tokens after a `#`, which collides with the back office's own `#/` routes.
3. Optional but recommended for a real business: under **Authentication → SMTP Settings**, connect an email provider (Resend, Brevo or similar). Supabase's built-in sender allows only a few emails an hour and often lands in spam.
4. Try it with a second email address of your own: add a manager, invite them, open the email, set a password and sign in.

## 2. Midtrans (dynamic QRIS)

1. Start with a separate sandbox project. Drain outstanding charges and sync queued sales, refunds and shift changes before an upgrade. Apply migrations through `20261229000600_payment_write_privileges.sql`. Use the matching register build for versioned holds, separate refund approval, open shifts and variance notes. For a verification-only store, enable dynamic QRIS and cash, then explicitly disable manual electronic methods. Refresh the terminal catalog before testing. Queued manual electronic sales will be rejected if their method has since been disabled.
2. Use the project's secret manager to configure `MIDTRANS_SERVER_KEY`, `MIDTRANS_SIGNATURE_SECRET_KEY` and `MIDTRANS_MERCHANT_ID` for one sandbox merchant. Obtain each value separately. See [Midtrans access keys](https://docs.midtrans.com/docs/access-keys). Keep secrets out of the app, shell history, chat and version control. Set `MIDTRANS_IS_PRODUCTION=false` and `QRIS_EXPIRY_MINUTES=15`.
3. With the CLI linked to the sandbox project, deploy the four payment functions and the staff invitation function.

   ```bash
   npx supabase@3.0.0 functions deploy qris-create
   npx supabase@3.0.0 functions deploy qris-status
   npx supabase@3.0.0 functions deploy qris-cancel
   npx supabase@3.0.0 functions deploy midtrans-webhook --no-verify-jwt
   npx supabase@3.0.0 functions deploy staff-invite
   ```

   Only `midtrans-webhook` has JWT verification disabled. A valid signature prompts a fresh authenticated lookup before settlement. Set `ALLOWED_ORIGINS` in Edge Function secrets to your web back-office origin (comma-separated, e.g., `https://admin.example.com`; include `http://127.0.0.1:49376` if using CashierA Desk).
4. In the Midtrans dashboard, under **Settings → Payment → Notification URL**, set `https://<project-ref>.supabase.co/functions/v1/midtrans-webhook`.
5. Configure the [parked-bill job and sandbox checks](../phase-2-provider-verification.md). Test approval, cancellation and a missed notification. Finish the verified bill on the register and check **Back office → Pembayaran QRIS** for a matching sale. Keep live payments off until acceptance and a separately approved pilot.

A paid QR whose bill was never finished shows as **Dibayar, tanpa penjualan** in Pembayaran QRIS. Finish the bill on the terminal, or refund the payment from the Midtrans dashboard.

Recording a QRIS void or refund creates a return obligation. The app does not send money. Check the original provider transaction and any previous returns before acting. **Periksa retur Rp …** shows the outstanding amount after service-verified evidence. The live importer is still pending, so this label can remain after a manual return. Never issue a second return based solely on this label. See [shift reconciliation](../phase-3-shift-reconciliation.md).

If the internet drops while a QR is on screen, the cashier can leave it with **Tetap keluar** after a failed cancel. The QR can still be paid until it expires, and then shows as **Dibayar, tanpa penjualan**.

## 3. Build configuration

Copy `app/config/prod.example.json` to `app/config/prod.json` (git-ignored) and fill it in:

- the project URL
- the **publishable (anon) key** (never the service role key)
- `TURNSTILE_SITE_KEY` and `TURNSTILE_BASE_URL` when CAPTCHA is enabled. Register the web origin and use an allowed HTTPS URL for the native widget. Keep the secret key in Supabase.
- `PAYMENT_GATEWAY`: `midtrans`, or leave it empty to hide dynamic QRIS

Every build below reads this file.

Bump `version:` in `app/pubspec.yaml` for each release. The part after `+` is the Android version code and must always go up.

## 4. Terminals

### Android (tablets)

1. Create the upload keystore once:

   ```bash
   keytool -genkey -v -keystore C:\keys\cashiera-upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
   ```

   Keep the file and its passwords in the company password manager. If you lose them, you can't update the Play Store app any more.
2. Copy `app/android/key.properties.example` to `app/android/key.properties` and fill it in. Use forward slashes for the keystore path. Relative paths start in `app/android/`. Release builds require the signing file by default. The Gradle property `-PallowDebugReleaseSigning=true` is reserved for local testing. Never distribute a build signed with the debug key.
3. Build:

   ```bash
   cd app
   flutter build appbundle --release --dart-define-from-file=config/prod.json
   flutter build apk --release --dart-define-from-file=config/prod.json
   ```

   - For Google Play (internal testing track first), upload `build/app/outputs/bundle/release/app-release.aab`.
   - For direct installs (sideloading), use `build/app/outputs/flutter-apk/app-release.apk`. Turn off "install unknown apps" again afterwards.

### Windows (PC cashiers)

1. Install [Inno Setup 6](https://jrsoftware.org/isinfo.php) on the build machine.
2. Build and package from the repository root:

   ```bash
   cd app && flutter build windows --release --dart-define-from-file=config/prod.json && cd ..
   iscc /DAppVersion=0.2.0 app\windows\installer\cashiera.iss
   ```

   The installer is `app/build/installer/CashierA-Setup-<version>.exe`. Upgrading keeps the local database, the pairing and the printers, because they live in the user's AppData folder.
3. Sign the installer with the company code-signing certificate if you have one. Otherwise SmartScreen warns on the first install.

## 5. Web back office

```bash
cd app
flutter build web --release --dart-define-from-file=config/prod.json
```

Upload `app/build/web/` to any static host, such as Cloudflare Pages, Netlify, Firebase Hosting or Vercel:

- The app uses hash URLs (`/#/admin/...`), so the host needs no rewrite rules.
- Serve over HTTPS only.
- Send HTTP security headers from the static host:
  - `Content-Security-Policy: frame-ancestors 'none'` (browsers ignore `frame-ancestors` in HTML `<meta>` tags)
  - `X-Frame-Options: DENY`
  - `X-Content-Type-Options: nosniff`
  - `Referrer-Policy: no-referrer`
- Cache `main.dart.js` and `flutter_bootstrap.js` for a short time, or not at all, so a release reaches browsers straight away.

Add the host's address to the Supabase site URL and redirect URLs (section 1, step 5).

## 6. After each release

- Check the version on one Android and one Windows terminal: `devices.app_version` in the database, which is recorded when a terminal pairs.
- Do a cash sale and a QRIS sale, and check they sync.
- Check that last night's backup exists ([backups.md](backups.md)).
