import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

@JS('cashieraDesk')
external JSObject? get _desk;

String? deskValue(String field) => Uri.base.origin == 'http://127.0.0.1:49376'
    ? _desk?.getProperty<JSString?>(field.toJS)?.toDart
    : null;
void openDesk() {
  if (deskValue('url') != null) web.window.open('/ipad', '_blank', 'noopener');
}
