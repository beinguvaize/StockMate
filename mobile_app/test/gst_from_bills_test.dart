// GSTR-3B section 4 and GSTR-1 on the phone read get_gstr3b_inward and
// get_gstr1_outward (the web reads the same functions). No rate is ever
// assumed: a purchase with no GST saved claims nothing, and GSTR-1 never
// reads the automatic INV-<sale> invoice copies.

import 'package:flutter/material.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/reports/data/gstr1_outward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_inward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_outward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_setoff.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/gstr1_screen.dart';
import 'package:mobile_app/features/reports/presentation/gstr3b_screen.dart';

// get_gstr3b_inward's answer for a made-up month.
final Map<String, dynamic> inward = {
  'registration': 'REGULAR',
  'itc': {'igst': 0, 'cgst': 90, 'sgst': 90, 'cess': 0},
  'ineligible': {'igst': 0, 'cgst': 25, 'sgst': 25},
  'not_recorded': {'bills': 3, 'lines': 4, 'value': 5900},
  'no_gstin': {'bills': 1, 'lines': 1, 'tax': 50},
  'no_bill_no': {'bills': 0, 'lines': 0, 'tax': 0},
  'returns': {'count': 1, 'value': 118, 'netted': 1, 'igst': 0, 'cgst': 9, 'sgst': 9, 'not_netted': 0, 'not_netted_value': 0},
};

// get_gstr1_outward's answer for a made-up month.
final Map<String, dynamic> gstr1 = {
  'bills': [
    {'invoice_no': 'B-1', 'party_name': 'Buyer One', 'gstin': '32ABCDE1234F1Z5', 'b2b': true, 'inter': false,
     'value': 288.5, 'taxable': 250, 'igst': 0, 'cgst': 19.25, 'sgst': 19.25},
    {'invoice_no': 'B-2', 'party_name': 'Buyer Two', 'gstin': null, 'b2b': false, 'inter': true,
     'value': 111.99, 'taxable': 99.99, 'igst': 12, 'cgst': 0, 'sgst': 0},
    {'invoice_no': 'B-3', 'party_name': null, 'gstin': null, 'b2b': false, 'inter': false,
     'value': 10, 'taxable': 10, 'igst': 0, 'cgst': 0, 'sgst': 0},
    {'invoice_no': 'B-4', 'party_name': 'Buyer Three', 'gstin': null, 'b2b': false, 'inter': true,
     'value': 295000, 'taxable': 250000, 'igst': 45000, 'cgst': 0, 'sgst': 0},
  ],
  'totals': {'bills': 4, 'value': 295410.49, 'taxable': 250359.99, 'igst': 45012, 'cgst': 19.25, 'sgst': 19.25, 'tax': 45050.5},
  'returns': {'count': 1, 'value': 118, 'taxable': 100, 'igst': 0, 'cgst': 9, 'sgst': 9, 'tax': 18},
  'hsn': [],
  'gstr3b': {
    'unknown': {
      'rate_not_recorded': {'bills': 1, 'value': 500},
      'no_lines_no_tax': {'bills': 0, 'value': 0},
      'gst_above_bill': {'bills': 0, 'value': 0},
    },
    'no_gst_shop': {'bills': 0, 'value': 0},
  },
};

final Map<String, dynamic> outward = {
  'section3_1': {'a': {'taxable': 1000, 'igst': 0, 'cgst': 95, 'sgst': 95}},
};

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  group('Gstr3bInward.fromJson', () {
    test('ITC and the no-credit tax are the server figures', () {
      final i = Gstr3bInward.fromJson(inward);
      expect(i.totalItc, 180);
      expect(i.ineligible, 50);
      expect(i.notRecordedBills, 3);
      expect(i.notRecordedValue, 5900);
    });

    test('one plain note: purchases with no GST saved are counted, never 18%', () {
      final i = Gstr3bInward.fromJson(inward);
      expect(i.note, startsWith('3 purchase bills (${Money.inr(5900)}) saved no GST: no ITC is taken for them, no rate is assumed.'));
      expect(i.note, contains('1 purchase return take ${Money.inr(18)} off the ITC.'));
      expect(i.note, isNot(contains('18%')));
    });

    test('an empty answer is a failed read, never zero credit', () {
      expect(() => Gstr3bInward.fromJson(null), throwsFormatException);
      expect(() => Gstr3bInward.fromJson(<String, dynamic>{}), throwsFormatException);
    });
  });

  group('Gstr1Outward.fromJson', () {
    test('bills sorted by the server flags; B2CS added up', () {
      final g = Gstr1Outward.fromJson(gstr1);
      expect(g.b2b.map((b) => b.invoiceNo), ['B-1']);
      expect(g.b2cl.map((b) => b.invoiceNo), ['B-4']);
      expect(g.b2csTaxable, closeTo(109.99, 1e-9));
      expect(g.b2csIgst, 12);
      expect(g.totalTax, closeTo(45050.5, 1e-9));
      expect(g.bills, 4);
    });

    test('note: unreadable bills and returns', () {
      final g = Gstr1Outward.fromJson(gstr1);
      expect(g.note, contains('GST could not be read on 1 bill'));
      expect(g.note, contains('1 return (${Money.inr(118)}, GST ${Money.inr(18)}) not in these tables'));
    });

    test('a shop set to charge no GST: no bills, no tax, says so', () {
      final g = Gstr1Outward.fromJson({
        'bills': [],
        'totals': {'bills': 0, 'value': 0, 'taxable': 0, 'igst': 0, 'cgst': 0, 'sgst': 0, 'tax': 0},
        'gstr3b': {'no_gst_shop': {'bills': 281, 'value': 1000}},
      });
      expect(g.totalTax, 0);
      expect(g.b2b, isEmpty);
      expect(g.note, startsWith('This shop is set to charge no GST: 281 bills'));
    });

    test('an empty answer is a failed read', () {
      expect(() => Gstr1Outward.fromJson(null), throwsFormatException);
      expect(() => Gstr1Outward.fromJson({'bills': []}), throwsFormatException);
    });
  });

  group('screens', () {
    testWidgets('GSTR-3B: ITC is the server figure, with its note', (tester) async {
      _tall(tester);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => _owner),
          reportGstr3bOutwardProvider.overrideWith((ref, p) async => Gstr3bOutward.fromJson(outward)),
          reportGstr3bInwardProvider.overrideWith((ref, p) async => Gstr3bInward.fromJson(inward)),
          // The server set-off for these figures: CGST 95 - 90, SGST 95 - 90.
          reportGstr3bSetoffProvider.overrideWith((ref, p) async => Gstr3bSetoff.fromJson(const {
                'liability': {'igst': 0, 'cgst': 95, 'sgst': 95, 'cess': 0},
                'credit': {'igst': 0, 'cgst': 90, 'sgst': 90, 'cess': 0},
                'paid_via_itc': {'igst': 0, 'cgst': 90, 'sgst': 90, 'cess': 0},
                'cash': {'igst': 0, 'cgst': 5, 'sgst': 5, 'cess': 0},
                'cash_total': 10,
                'itc_used': {'igst': 0, 'cgst': 90, 'sgst': 90, 'cess': 0},
              })),
        ],
        child: const MaterialApp(home: Gstr3bScreen()),
      ));
      await tester.pumpAndSettle();
      expect(find.text(Money.inr(180)), findsOneWidget); // Claimable, from GST-registered suppliers
      // Used: once in the summary card, once in section 4.
      expect(find.text('− ${Money.inr(180)}'), findsNWidgets(2));
      expect(find.text(Money.inr(50)), findsOneWidget); // Not claimable
      // No GST recorded is said once, as its own line, not again in the note.
      expect(find.textContaining('have no GST recorded'), findsOneWidget);
      expect(find.textContaining('saved no GST'), findsNothing);
      expect(find.textContaining('take ${Money.inr(18)} off the ITC'), findsOneWidget);
      expect(find.textContaining('18%'), findsNothing);
    });

    testWidgets('GSTR-3B: a failed ITC read shows the error card, not the raw error', (tester) async {
      ErrorReporter.instance = ErrorReporter(store: MemoryErrorQueueStore(), sink: (_) async {});
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => _owner),
          reportGstr3bOutwardProvider.overrideWith((ref, p) async => Gstr3bOutward.fromJson(outward)),
          reportGstr3bInwardProvider.overrideWith((ref, p) async => throw Exception('Access denied')),
          reportGstr3bSetoffProvider.overrideWith((ref, p) async => throw Exception('Access denied')),
        ],
        child: const MaterialApp(home: Gstr3bScreen()),
      ));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bl-error-card')), findsOneWidget);
      expect(find.textContaining('Access denied'), findsNothing);
      expect(find.text('3.1 Outward supplies'), findsNothing);
    });

    testWidgets('GSTR-1: per-bill figures from the server and the note', (tester) async {
      _tall(tester);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => _owner),
          reportGstr1OutwardProvider.overrideWith((ref, p) async => Gstr1Outward.fromJson(gstr1)),
        ],
        child: const MaterialApp(home: Gstr1Screen()),
      ));
      await tester.pumpAndSettle();
      expect(find.text(Money.inr(250359.99)), findsOneWidget);
      expect(find.text('B-1'), findsOneWidget);
      expect(find.textContaining('GST could not be read on 1 bill'), findsOneWidget);
    });
  });
}
