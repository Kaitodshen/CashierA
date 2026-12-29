import 'package:cashiera/app/access.dart';
import 'package:cashiera/app/app_mode.dart';
import 'package:cashiera/core/auth/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('roles land on authorized routes', () {
    const chef = StaffMember(
      employeeId: 'c',
      fullName: 'Dapur',
      roleCode: 'kitchen',
      permissions: {'kitchen.view'},
      pinHash: null,
    );
    const stock = StaffMember(
      employeeId: 's',
      fullName: 'Stok',
      roleCode: 'inventory',
      permissions: {'inventory.view'},
      pinHash: null,
    );
    expect(terminalLanding(chef), AppRoutes.kitchen);
    expect(terminalLanding(stock), AppRoutes.catalog);
    for (final staff in [chef, stock]) {
      for (final path in [
        AppRoutes.sell,
        AppRoutes.pay,
        AppRoutes.customers,
        AppRoutes.sync,
        AppRoutes.refund('1'),
      ]) {
        expect(canOpenTerminal(staff, path), isFalse, reason: path);
      }
    }
  });
  test('admin routes require employee, branch and explicit permissions', () {
    const staff = Principal(
      kind: 'employee',
      employeeId: '1',
      roleCode: 'inventory',
      permissions: {'inventory.view'},
      storeIds: ['1'],
    );
    expect(canOpenAdmin(staff, AppRoutes.adminStock), isTrue);
    expect(canOpenAdmin(staff, AppRoutes.adminAudit), isFalse);
    expect(canOpenAdmin(staff, AppRoutes.adminSettings), isFalse);
    expect(canOpenAdmin(staff, AppRoutes.adminStaff), isFalse);
    expect(canOpenAdmin(staff, AppRoutes.adminStores), isFalse);
    expect(canOpenAdmin(staff, AppRoutes.adminCustomer('2')), isFalse);
    expect(
      validAdmin(const Principal(kind: 'employee', employeeId: '1')),
      isFalse,
    );
    expect(validAdmin(const Principal(kind: 'none')), isFalse);
  });
  test('staff management survives the admin permission guard', () {
    const manager = Principal(
      kind: 'employee',
      employeeId: '2',
      roleCode: 'manager',
      permissions: {'employee.manage'},
      storeIds: ['1'],
    );
    expect(canOpenAdmin(manager, AppRoutes.adminStaff), isTrue);
    expect(canOpenAdmin(manager, AppRoutes.adminStores), isTrue);
    expect(canOpenAdmin(manager, AppRoutes.adminSettings), isFalse);
    expect(canOpenAdmin(manager, AppRoutes.adminLoyalty), isFalse);

    const loyaltyManager = Principal(
      kind: 'employee',
      employeeId: '3',
      roleCode: 'manager',
      permissions: {'loyalty.adjust'},
      storeIds: ['1'],
    );
    expect(canOpenAdmin(loyaltyManager, AppRoutes.adminLoyalty), isTrue);

    const noTerminalRole = StaffMember(
      employeeId: 'u',
      fullName: 'No Access',
      roleCode: 'auditor',
      permissions: {'audit.view'},
      pinHash: null,
    );
    expect(terminalLanding(noTerminalRole), AppRoutes.lock);
  });
}
