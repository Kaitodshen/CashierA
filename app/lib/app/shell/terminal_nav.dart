import 'package:cashiera/app/app_mode.dart';

/// The items of the terminal rail.
enum TerminalSection {
  register(AppRoutes.sell),
  held(AppRoutes.ordersHeld),
  history(AppRoutes.orders),
  overview(AppRoutes.shift),
  catalog(AppRoutes.catalog),
  members(AppRoutes.customers),
  settings(AppRoutes.printer);

  new(this.route);

  /// The screen the item opens.
  final String route;
}

/// The items of the bottom bar on phones; held orders and the history are
/// behind the top bar's button there.
const List<TerminalSection> phoneSections = [
  TerminalSection.register,
  TerminalSection.overview,
  TerminalSection.catalog,
  TerminalSection.members,
  TerminalSection.settings,
];

bool _under(String location, String route) =>
    location == route || location.startsWith('$route/');

/// The sidebar item to highlight for [location]; null when none fits
/// (the kitchen display). [held]: the orders screen shows the held ones.
TerminalSection? terminalSectionFor(String location, {bool held = false}) {
  if (_under(location, AppRoutes.orders)) {
    return held ? TerminalSection.held : TerminalSection.history;
  }
  if (_under(location, AppRoutes.shift)) return TerminalSection.overview;
  if (_under(location, AppRoutes.catalog) ||
      _under(location, AppRoutes.opname)) {
    return TerminalSection.catalog;
  }
  if (_under(location, AppRoutes.customers)) return TerminalSection.members;
  if (_under(location, AppRoutes.printer) || _under(location, AppRoutes.sync)) {
    return TerminalSection.settings;
  }
  const register = [
    AppRoutes.sell,
    AppRoutes.pay,
    AppRoutes.tables,
    '/pos/receipt',
    '/pos/refund',
  ];
  if (register.any((r) => _under(location, r))) {
    return TerminalSection.register;
  }
  return null;
}

/// The count on the Held Orders pill: nothing at zero, `99+` above 99.
String heldBadge(int count) {
  if (count <= 0) return '';
  if (count > 99) return '99+';
  return '$count';
}
