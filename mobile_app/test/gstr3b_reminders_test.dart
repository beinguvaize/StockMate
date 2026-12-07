// Board pgst-13: GSTR-3B section 4 names the purchases with no GST recorded
// and the GST that is not claimable, each with a link to act on it.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/reports/data/gstr3b_inward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_outward.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/gstr3b_screen.dart';

Map<String, dynamic> _inward({int notRecorded = 14, int noGstin = 1, double noGstinTax = 180}) => {
      'registration': 'REGULAR',
      'itc': {'igst': 0, 'cgst': 5442.40, 'sgst': 5442.40, 'cess': 0},
      'ineligible': {'igst': 0, 'cgst': 90, 'sgst': 90},
      'not_recorded': {'bills': notRecorded, 'lines': notRecorded, 'value': 186420},
      'no_gstin': {'bills': noGstin, 'lines': noGstin, 'tax': noGstinTax},
      'no_bill_no': {'bills': 0, 'lines': 0, 'tax': 0},
      'returns': {'count': 0, 'value': 0, 'netted': 0, 'igst': 0, 'cgst': 0, 'sgst': 0, 'not_netted': 0, 'not_netted_value': 0},
    };

final Map<String, dynamic> _outward = {
  'section3_1': {'a': {'taxable': 100000, 'igst': 0, 'cgst': 9710, 'sgst': 9710}},
};

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

Future<void> _pump(WidgetTester t, Map<String, dynamic> inward) async {
  t.view.physicalSize = const Size(1080, 4000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => _owner),
      reportGstr3bOutwardProvider.overrideWith((ref, p) async => Gstr3bOutward.fromJson(_outward)),
      reportGstr3bInwardProvider.overrideWith((ref, p) async => Gstr3bInward.fromJson(inward)),
      purchasesProvider.overrideWith((ref, tenantId) async => <Purchase>[]),
    ],
    child: const MaterialApp(home: Gstr3bScreen()),
  ));
  await t.pumpAndSettle();
}

void main() {
  test('no_gstin bills and tax are read', () {
    final i = Gstr3bInward.fromJson(_inward());
    expect(i.noGstinBills, 1);
    expect(i.noGstinTax, 180);
  });

  testWidgets('section 4 lines and both reminders', (t) async {
    await _pump(t, _inward());
    expect(find.text('Purchases with no GST recorded'), findsOneWidget);
    expect(find.text('14 bills'), findsOneWidget);
    expect(find.textContaining('have no GST recorded, so no credit is counted for them.'),
        findsOneWidget);
    expect(find.textContaining('${Money.inr(180)} is not claimable: 1 bill from a supplier with no GSTIN saved.'),
        findsOneWidget);
  });

  testWidgets('"See them" opens the purchases with no GST recorded for that month',
      (t) async {
    await _pump(t, _inward());
    await t.tap(find.textContaining('See them'));
    await t.pumpAndSettle();
    expect(find.textContaining('No GST recorded · '), findsOneWidget);
    expect(find.text('Every bill this month has GST recorded'), findsOneWidget);
  });

  testWidgets('nothing to remind: no reminder lines', (t) async {
    await _pump(t, _inward(notRecorded: 0, noGstin: 0, noGstinTax: 0));
    expect(find.text('Purchases with no GST recorded'), findsNothing);
    expect(find.textContaining('See them'), findsNothing);
    expect(find.textContaining('Add GSTIN'), findsNothing);
  });
}
