import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:cashiera/features/back_office/presentation/admin_nav.dart';

bool validAdmin(Principal p) =>
    p.isEmployee &&
    p.employeeId != null &&
    (p.roleCode == 'owner' || p.storeIds.isNotEmpty);

bool canOpenAdmin(Principal p, String location) {
  if (!validAdmin(p)) return false;
  final which = adminLocate(location);
  final route = adminTabs(which.section)[which.tab].route;
  if (route == AppRoutes.admin) return location == route;
  if (p.roleCode == 'owner') return true;
  final can = p.can;
  final inventory = can('inventory.view') || can('catalog.manage');
  return switch (route) {
    AppRoutes.adminReports => can('reports.view'),
    AppRoutes.adminShifts => can('reports.view') || can('shift.manage'),
    AppRoutes.adminAudit => can('audit.view'),
    AppRoutes.adminProducts || AppRoutes.adminCategories => inventory,
    AppRoutes.adminSuppliers => can('purchase.manage') || can('catalog.manage'),
    AppRoutes.adminImport => can('catalog.manage'),
    AppRoutes.adminStock =>
      inventory || can('reports.view') || can('inventory.adjust'),
    AppRoutes.adminPromotions || AppRoutes.adminVouchers => can('promo.manage'),
    AppRoutes.adminSettings || AppRoutes.adminTables => can('settings.manage'),
    AppRoutes.adminStores => can('settings.manage') || can('employee.manage'),
    AppRoutes.adminStaff => can('employee.manage'),
    AppRoutes.adminCustomers =>
      can('customer.manage') || can('kasbon.manage') || can('loyalty.adjust'),
    AppRoutes.adminKasbon => can('kasbon.manage'),
    AppRoutes.adminLoyalty =>
      can('loyalty.adjust') || can('settings.manage') || can('customer.manage'),
    AppRoutes.adminPurchaseOrders =>
      can('purchase.manage') || can('inventory.receive'),
    AppRoutes.adminTransfers =>
      can('transfer.request') ||
          can('transfer.approve') ||
          can('inventory.receive') ||
          can('inventory.view'),
    AppRoutes.adminGatewayPayments => can('reports.view') || can('pos.sell'),
    _ => false,
  };
}

bool canOpenTerminal(StaffMember staff, String path) {
  if (!staff.isActive) return false;
  final can = staff.can;
  final sell = can('pos.sell');
  return switch (path) {
    AppRoutes.catalog =>
      sell ||
          can('inventory.view') ||
          can('inventory.adjust') ||
          can('inventory.opname'),
    AppRoutes.opname => can('inventory.opname'),
    AppRoutes.kitchen => can('kitchen.view'),
    AppRoutes.shift => can('shift.manage') || can('shift.cash_movement'),
    AppRoutes.shiftClose => can('shift.manage'),
    AppRoutes.printer ||
    AppRoutes.sync => sell || can('settings.manage') || can('device.manage'),
    AppRoutes.customers => can('customer.manage') || can('kasbon.manage'),
    AppRoutes.pos ||
    AppRoutes.sell ||
    AppRoutes.pay ||
    AppRoutes.orders ||
    AppRoutes.ordersHeld ||
    AppRoutes.tables => sell,
    _ when path.startsWith('/pos/shift/report/') => can('shift.manage'),
    _ when path.startsWith('/pos/customers/') =>
      can('customer.manage') || can('kasbon.manage'),
    _
        when path.startsWith('/pos/receipt/') ||
            path.startsWith('/pos/refund/') =>
      sell,
    _ => false,
  };
}

String terminalLanding(StaffMember staff) =>
    const [
      AppRoutes.sell,
      AppRoutes.kitchen,
      AppRoutes.catalog,
      AppRoutes.shift,
      AppRoutes.customers,
      AppRoutes.printer,
    ].firstWhere(
      (path) => canOpenTerminal(staff, path),
      orElse: () => AppRoutes.lock,
    );
