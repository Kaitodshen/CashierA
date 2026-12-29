import 'package:web/web.dart' as web;

/// Removes `token_hash` from the browser address bar without reloading so the
/// invite token does not remain in browser history or screenshots.
void scrubInviteUrl() {
  final uri = Uri.tryParse(web.window.location.href);
  if (uri == null || !uri.queryParameters.containsKey('token_hash')) return;
  final cleaned = Map<String, String>.of(uri.queryParameters)
    ..remove('token_hash');
  final next = Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
    queryParameters: cleaned.isEmpty ? null : cleaned,
    fragment: uri.hasFragment ? uri.fragment : null,
  );
  web.window.history.replaceState(null, '', next.toString());
}
