// GSTR-3B net tax to pay is the server's set-off (get_gstr3b_setoff), never
// tax minus ITC worked out on the phone.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/reports/data/gstr3b_inward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_outward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_setoff.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/gstr3b_screen.dart';

// Made-up figures. Tax: CGST 100, SGST 100. ITC: CGST 160, SGST 40.
// CGST credit may not pay SGST, so SGST 60 is cash and CGST 60 is carried.
// tax - ITC would wrongly say 0.
const _outward = {
  'section3_1': {'a': {'taxable': 1000, 'igst': 0, 'cgst': 100, 'sgst': 100}},
};
const _inward = {
  'registration': 'REGULAR',
  'itc': {'igst': 0, 'cgst': 160, 'sgst': 40, 'cess': 0},
};
const _setoff = {
  'cash': {'igst': 0, 'cgst': 0, 'sgst': 60, 'cess': 0},
  'cash_total': 60,
  'itc_used': {'igst': 0, 'cgst': 100, 'sgst': 40, 'cess': 0},
  'leftover': {'igst': 0, 'cgst': 60, 'sgst': 0, 'cess': 0},
  'leftover_total': 60,
};

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

Future<void> _pump(WidgetTester t, Future<Gstr3bSetoff> Function() setoff) async {
  t.view.physicalSize = const Size(1080, 4000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => _owner),
      reportGstr3bOutwardProvider.overrideWith((ref, p) async => Gstr3bOutward.fromJson(_outward)),
      reportGstr3bInwardProvider.overrideWith((ref, p) async => Gstr3bInward.fromJson(_inward)),
      reportGstr3bSetoffProvider.overrideWith((ref, p) => setoff()),
      purchasesProvider.overrideWith((ref, tenantId) async => <Purchase>[]),
    ],
    child: const MaterialApp(home: Gstr3bScreen()),
  ));
  await t.pumpAndSettle();
}

void main() {
  test('reads every head; text figures and missing heads included', () {
    final s = Gstr3bSetoff.fromJson({..._setoff, 'cash_total': '60'});
    expect(s.cashTotal, 60);
    expect(s.cash['sgst'], 60);
    expect(s.leftover['cgst'], 60);
    expect(s.itcUsedTotal, 140);
    expect(Gstr3bSetoff.fromJson({'cash': {}, 'cash_total': 0}).cash,
        {'igst': 0, 'cgst': 0, 'sgst': 0, 'cess': 0});
  });

  test('an answer without cash is a failed read, not zero', () {
    for (final bad in [null, const {}, const {'cash': {}}, const {'cash_total': 0}, 'x']) {
      expect(() => Gstr3bSetoff.fromJson(bad), throwsFormatException);
    }
  });

  testWidgets('net is the server cash; spare credit shows as carried', (t) async {
    await _pump(t, () async => Gstr3bSetoff.fromJson(_setoff));
    expect(find.text(Money.inr(60)), findsWidgets);
    expect(find.text('− ${Money.inr(140)}'), findsOneWidget);
    expect(find.text('ITC carried to next month'), findsOneWidget);
  });

  testWidgets('no carried line when nothing is left over', (t) async {
    await _pump(t, () async => Gstr3bSetoff.fromJson(
        {..._setoff, 'leftover': {}, 'leftover_total': 0}));
    expect(find.text('ITC carried to next month'), findsNothing);
  });

  testWidgets('a failed set-off read says why, no local net', (t) async {
    await _pump(t, () async => throw Exception('GSTR3B_SETOFF_NO_FIGURES'));
    expect(find.textContaining('GSTR3B_SETOFF_NO_FIGURES'), findsOneWidget);
    expect(find.text('Net tax to pay'), findsNothing);
  });
}
