// GSTR-3B on the phone reads get_gstr3b_outward (the web reads the same
// function). Tax on sales is never worked out here, and a failed read shows
// its reason instead of a zero return.

import 'dart:io' show SocketException;

import 'package:flutter/material.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/reports/data/gstr3b_inward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_outward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_setoff.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/gstr3b_screen.dart';

// The function's answer for a made-up month, as JSON decodes it.
final Map<String, dynamic> answer = {
  'tax_mode': 'EXCLUSIVE',
  'section3_1': {
    'a': {'taxable': 3210.1, 'igst': 420, 'cgst': 47.26, 'sgst': 47.25, 'cess': 0},
    'c': {'taxable': 100, 'igst': 0, 'cgst': 0, 'sgst': 0, 'cess': 0},
  },
  'section3_2': [
    {'place_of_supply': 'Karnataka', 'taxable': 1000, 'igst': 180, 'bills': 1},
    {'place_of_supply': 'Tamil Nadu', 'taxable': 1000, 'igst': 180, 'bills': 2},
  ],
  'counts': {'bills': 13, 'bills_read': 2, 'bills_derived': 8, 'cess_not_counted': 1},
  'unknown': {
    'rate_not_recorded': {'bills': 1, 'returns': 0, 'value': 100},
    'no_lines_no_tax': {'bills': 1, 'returns': 0, 'value': 50},
    'gst_above_bill': {'bills': 1, 'returns': 0, 'value': 50},
  },
  'no_gst_shop': {'bills': 0, 'returns': 0, 'value': 0},
};

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

Widget screen(Future<Gstr3bOutward> Function() outward) => ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => _owner),
        reportGstr3bOutwardProvider.overrideWith((ref, p) => outward()),
        reportGstr3bInwardProvider.overrideWith((ref, p) async => Gstr3bInward.fromJson(const {
              'itc': {'igst': 0, 'cgst': 0, 'sgst': 0, 'cess': 0},
            })),
        // No credit, so the server's cash is the 3.1(a) tax per head.
        reportGstr3bSetoffProvider.overrideWith((ref, p) async => Gstr3bSetoff.fromJson(const {
              'liability': {'igst': 420, 'cgst': 47.26, 'sgst': 47.25, 'cess': 0},
              'paid_via_itc': {'igst': 0, 'cgst': 0, 'sgst': 0, 'cess': 0},
              'cash': {'igst': 420, 'cgst': 47.26, 'sgst': 47.25, 'cess': 0},
              'cash_total': 514.51,
            })),
      ],
      child: const MaterialApp(home: Gstr3bScreen()),
    );

void main() {
  group('Gstr3bOutward.fromJson', () {
    test('3.1(a) and 3.2 are the server figures, as returned', () {
      final o = Gstr3bOutward.fromJson(answer);
      expect(o.taxable, 3210.1);
      expect(o.cgst, 47.26);
      expect(o.sgst, 47.25);
      expect(o.igst, 420);
      expect(o.totalTax, closeTo(514.51, 1e-9));
      expect(o.interStateTaxable, 2000);
      expect(o.interStateIgst, 360);
      expect(o.interStateBills, 3);
    });

    test('one plain note: derived bills and everything left out', () {
      final o = Gstr3bOutward.fromJson(answer);
      expect(o.note, contains("GST on 8 bills is worked out from each line's saved rate"));
      expect(o.note, contains('GST rate not recorded on 2 bills'));
      expect(o.note, contains('1 bill'));
      expect(o.note, contains('Cess is not counted on 1 bill'));
      expect(o.note, isNot(contains('charge no GST')));
    });

    test('a shop set to charge no GST says so, with no tax', () {
      final o = Gstr3bOutward.fromJson({
        'section3_1': {'a': {'taxable': 0, 'igst': 0, 'cgst': 0, 'sgst': 0}},
        'no_gst_shop': {'bills': 2, 'returns': 1, 'value': 130},
      });
      expect(o.totalTax, 0);
      expect(o.note, startsWith('This shop is set to charge no GST: 2 bills'));
    });

    test('an empty answer is a failed read, never zero tax', () {
      expect(() => Gstr3bOutward.fromJson(null), throwsFormatException);
      expect(() => Gstr3bOutward.fromJson(<String, dynamic>{}), throwsFormatException);
    });
  });

  group('GSTR-3B screen', () {
    testWidgets('shows the server tax on sales and the note', (tester) async {
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(screen(() async => Gstr3bOutward.fromJson(answer)));
      await tester.pumpAndSettle();
      expect(find.text('3.1 Outward supplies'), findsOneWidget);
      expect(find.text('3 inter-state invoices'), findsOneWidget);
      // The server's 514.51 (no purchases, so no ITC): net to pay, tax on
      // your sales, net line and 3.1's total tax. IGST 420 once.
      expect(find.text(Money.inr(514.51)), findsNWidgets(4));
      expect(find.text(Money.inr(420)), findsOneWidget);
      expect(find.textContaining("worked out from each line's saved rate"), findsOneWidget);
    });

    testWidgets('offline: the error card (NET-01), not a zero return, never the raw error', (tester) async {
      ErrorReporter.instance = ErrorReporter(store: MemoryErrorQueueStore(), sink: (_) async {});
      await tester.pumpWidget(screen(() async => throw const SocketException('Failed host lookup')));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bl-error-card')), findsOneWidget);
      expect(find.text('NET-01'), findsOneWidget);
      expect(find.textContaining('Could not load GSTR-3B: no internet.'), findsOneWidget);
      expect(find.textContaining('Failed host lookup'), findsNothing);
      expect(find.text('3.1 Outward supplies'), findsNothing);
    });
  });
}
