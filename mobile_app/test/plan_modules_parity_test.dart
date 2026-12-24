// The phone's module gating is a copy of PLANS in src/lib/tenancy.js
// (modules, features, the self-service pair, STARTER = GROWTH). If the web's
// plans change and this copy does not, this test fails. Then every phone
// entry point to a plan module answers from that copy, including Payroll,
// which moved to Pro (Growth keeps it only under the grandfather rule).

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/feature_gate.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/hr/presentation/hr_screen.dart';
import 'package:mobile_app/features/hr/presentation/providers/hr_provider.dart';
import 'package:mobile_app/features/menu/presentation/menu_screen.dart' show menuTileVisible;

String? web(String path) {
  final f = File('../$path');
  return f.existsSync() ? f.readAsStringSync() : null;
}

/// PLANS.KEY.field as a list of quoted strings, comments dropped.
Map<String, List<String>> plansField(String src, String field) {
  final out = <String, List<String>>{};
  for (final m in RegExp(r'^  ([A-Z]+): \{(.*?)^  \},', multiLine: true, dotAll: true).allMatches(src)) {
    final body = m.group(2)!.split('\n').map((l) => l.replaceFirst(RegExp(r'//.*$'), '')).join('\n');
    final list = RegExp('$field: \\[([^\\]]*)\\]', dotAll: true).firstMatch(body)?.group(1) ?? '';
    out[m.group(1)!] = [for (final q in RegExp(r"'([^']+)'").allMatches(list)) q.group(1)!];
  }
  return out;
}

void main() {
  final src = web('src/lib/tenancy.js');

  group('pinned to tenancy.js PLANS', () {
    test('tenancy.js is found', () => expect(src, isNotNull));

    test('modules: the same lists, in the same order, for every plan', () {
      final mods = plansField(src!, 'modules');
      expect(mods.keys.toSet(), planModules.keys.toSet());
      for (final k in planModules.keys) {
        expect(planModules[k], mods[k], reason: 'PLANS.$k.modules');
      }
    });

    test('features: the same lists for every plan', () {
      final f = plansField(src!, 'features');
      for (final k in planFeatures.keys) {
        expect(planFeatures[k], f[k], reason: 'PLANS.$k.features');
      }
    });

    test('self-service modules and the STARTER alias match', () {
      expect(src, contains("const SELF_SERVICE_MODULES = ['settings', 'users'];"));
      expect(selfServiceModules, {'settings', 'users'});
      expect(src, contains('PLANS.STARTER = PLANS.GROWTH'));
      expect(planAllows('purchases', 'STARTER'), isTrue);
    });

    test('payroll grandfather sunset matches', () {
      expect(src, contains("PAYROLL_GRANDFATHER_UNTIL = '2027-12-15T00:00:00Z'"));
      expect(kPayrollGrandfatherUntil, DateTime.utc(2027, 12, 15));
    });
  });

  group('every phone module key answers as PLANS', () {
    // phone feature key -> web module key (or the gstr_export feature)
    const phoneKeys = <String, String>{
      'dashboard': 'dashboard', 'inventory': 'inventory', 'sales': 'sales', 'pos': 'sales',
      'clients': 'clients', 'expenses': 'expenses', 'daybook': 'daybook', 'invoices': 'invoices',
      'purchases': 'purchases', 'suppliers': 'suppliers', 'reports': 'reports', 'estimates': 'estimates',
      'payroll': 'payroll', 'hr': 'payroll', 'orders': 'orders', 'accounts': 'accounts',
      'manufacturing': 'manufacturing', 'logistics': 'vehicles', 'audit_log': 'audit-log',
    };
    for (final e in phoneKeys.entries) {
      test('${e.key} -> ${e.value}', () {
        for (final plan in planModules.keys) {
          expect(planAllows(e.key, plan), planModules[plan]!.contains(e.value), reason: '$plan / ${e.key}');
        }
      });
    }
    test('gstr follows the gstr_export feature', () {
      for (final plan in planFeatures.keys) {
        expect(planAllows('gstr', plan), planFeatures[plan]!.contains('gstr_export'));
      }
    });
    test('users and settings are self-service on every plan', () {
      for (final plan in planModules.keys) {
        expect(planAllows('users', plan), isTrue);
        expect(planAllows('settings', plan), isTrue);
      }
    });
    test('a phone-only tab key is not plan-gated', () {
      expect(planAllows('__menu__', 'FREE'), isTrue);
    });
  });

  group('payroll', () {
    test('is Pro: Growth without the grandfather rule cannot open it', () {
      expect(planAllows('payroll', 'GROWTH'), isFalse);
      expect(canAccess('payroll', roles: ['OWNER'], plan: 'GROWTH'), isFalse);
      expect(canAccess('payroll', roles: ['OWNER'], plan: 'PRO'), isTrue);
      expect(requiredPlanFor('payroll'), 'PRO');
      expect(requiredPlanFor('hr'), 'PRO');
    });
    test('a Growth shop that keeps it can open it', () {
      expect(canAccess('payroll', roles: ['OWNER'], plan: 'GROWTH', payrollKept: true), isTrue);
      expect(planAllows('payroll', 'FREE', payrollKept: true), isTrue,
          reason: 'payrollKept is only ever true for a Growth shop (payrollKeptFor)');
    });
    Tenant t(String plan, {DateTime? paid, String status = 'ACTIVE'}) =>
        Tenant(id: 'T', name: 'S', slug: 's', plan: plan, status: status, planPaidUntil: paid);
    final now = DateTime.utc(2027, 3, 1);
    test('mayKeepPayroll as tenancy.js: Growth, paid period running, before the sunset', () {
      expect(t('GROWTH', paid: DateTime.utc(2027, 6, 1)).mayKeepPayroll(now), isTrue);
      expect(t('GROWTH', paid: DateTime.utc(2027, 2, 1)).mayKeepPayroll(now), isFalse);
      expect(t('GROWTH').mayKeepPayroll(now), isFalse);
      expect(t('PRO', paid: DateTime.utc(2027, 6, 1)).mayKeepPayroll(now), isFalse);
      expect(t('GROWTH', paid: DateTime.utc(2028, 6, 1)).mayKeepPayroll(DateTime.utc(2027, 12, 16)), isFalse);
    });
    test('Tenant reads plan_paid_until', () {
      final x = Tenant.fromMap({'id': 'T', 'plan': 'GROWTH', 'plan_paid_until': '2027-06-01T00:00:00Z'});
      expect(x.planPaidUntil, DateTime.utc(2027, 6, 1));
    });
  });

  testWidgets('Growth, not kept: the Payroll screen is past pay only, read-only', (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => TenantContext(
              userProfile: UserProfile(id: 'U', email: '', name: 'A', roles: ['OWNER'], tenantId: 'T'),
              tenant: const Tenant(id: 'T', name: 'S', slug: 's', plan: 'GROWTH', status: 'ACTIVE'),
            )),
        payrollKeptProvider.overrideWith((ref) async => false),
        payrollRecordsProvider.overrideWith((ref) async => [
              {'employee_name': 'Asha', 'net_pay': 1000, 'pay_period_start': '2026-11-01', 'pay_period_end': '2026-11-30', 'paid_at': '2026-12-01T10:00:00Z'},
            ]),
      ],
      child: const MaterialApp(home: HRScreen()),
    ));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('payroll-plan-locked')), findsOneWidget);
    expect(find.byKey(const Key('payroll-history-only')), findsOneWidget);
    expect(find.text('Payroll is on the Pro plan'), findsOneWidget);
    expect(find.text('Asha'), findsOneWidget);
    // no way to change anything: no tabs to Employees or Attendance
    expect(find.text('Employees'), findsNothing);
    expect(find.text('Attendance'), findsNothing);
  });

  group('canOpen: drawer and desktop shell (17 Dec)', () {
    test('Payroll opens on Growth for who may view payroll (history only there)', () {
      expect(canOpen('payroll', roles: ['OWNER'], plan: 'GROWTH'), isTrue);
      expect(canOpen('payroll', roles: ['OWNER'], plan: 'FREE'), isTrue);
      expect(canOpen('payroll', roles: ['SALES'], plan: 'PRO'), isFalse);
      expect(canAccess('payroll', roles: ['OWNER'], plan: 'GROWTH'), isFalse,
          reason: 'the full payroll stays Pro; canOpen only lets the screen open');
    });
    test('everything else is canAccess', () {
      expect(canOpen('logistics', roles: ['OWNER'], plan: 'GROWTH'), isFalse);
      expect(canOpen('logistics', roles: ['OWNER'], plan: 'PRO'), isTrue);
      expect(canOpen('purchases', roles: ['OWNER'], plan: 'FREE'), isFalse);
    });
    test('the drawer and the desktop shell use canOpen', () {
      final drawer = File('lib/features/dashboard/presentation/dashboard_screen.dart').readAsStringSync();
      final shell = File('lib/features/shell/desktop_shell.dart').readAsStringSync();
      expect(drawer, contains('.where((i) => canOpen(i.feature,'));
      expect(RegExp(r'canOpen\(item\.feature').allMatches(shell).length, 2);
    });
  });

  group('More menu tiles (17 Dec)', () {
    bool tile(String f, String plan, List<String> roles, {bool always = false, bool kept = false}) =>
        menuTileVisible(feature: f, alwaysShow: always, roles: roles, plan: plan, payrollKept: kept);
    test('My Route follows the plan: hidden on Free and Growth, shown on Pro', () {
      expect(tile('logistics', 'FREE', ['OWNER'], always: true), isFalse);
      expect(tile('logistics', 'GROWTH', ['DRIVER'], always: true), isFalse);
      expect(tile('logistics', 'PRO', ['OWNER'], always: true), isTrue);
    });
    test('a DRIVER on a Pro shop still sees My Route', () {
      expect(tile('logistics', 'PRO', ['DRIVER'], always: true), isTrue);
      expect(tile('logistics', 'ENTERPRISE', ['DRIVER'], always: true), isTrue);
    });
    test('Payroll tile: shown to who may view payroll on any plan (history-only off Pro)', () {
      expect(tile('payroll', 'GROWTH', ['OWNER']), isTrue);
      expect(tile('payroll', 'PRO', ['OWNER']), isTrue);
      expect(tile('payroll', 'GROWTH', ['SALES']), isFalse);
    });
    test('Vehicles stays plan + role gated', () {
      expect(tile('logistics', 'GROWTH', ['OWNER']), isFalse);
      expect(tile('logistics', 'PRO', ['OWNER']), isTrue);
    });
  });
}
