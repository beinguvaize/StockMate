// GSTR-3B net tax to pay is the server's set-off (get_gstr3b_setoff), never
// tax minus ITC worked out on the phone. Drawing phone-gst-net, boards B–E.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/errors/error_reporter.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart';
import 'package:mobile_app/features/reports/data/gstr3b_inward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_outward.dart';
import 'package:mobile_app/features/reports/data/gstr3b_setoff.dart';
import 'package:mobile_app/features/reports/data/report_providers.dart';
import 'package:mobile_app/features/reports/presentation/gstr3b_screen.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_load_failed.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

// Made-up figures. Tax: CGST 100, SGST 100. Claimable ITC: CGST 160, SGST 40.
// CGST credit may not pay SGST, so SGST 60 is cash and CGST 60 is left over.
// Tax minus ITC would wrongly say 0.
const _outward = {
  'section3_1': {'a': {'taxable': 1000, 'igst': 0, 'cgst': 100, 'sgst': 100}},
};
const _inward = {
  'registration': 'REGULAR',
  'itc': {'igst': 0, 'cgst': 160, 'sgst': 40, 'cess': 0},
  'ineligible': {'igst': 0, 'cgst': 7, 'sgst': 7},
};
const _setoff = {
  'liability': {'igst': 0, 'cgst': 100, 'sgst': 100, 'cess': 0},
  'credit': {'igst': 0, 'cgst': 160, 'sgst': 40, 'cess': 0},
  'paid_via_itc': {'igst': 0, 'cgst': 100, 'sgst': 40, 'cess': 0},
  'itc_used': {'igst': 0, 'cgst': 100, 'sgst': 40, 'cess': 0},
  'cash': {'igst': 0, 'cgst': 0, 'sgst': 60, 'cess': 0},
  'cash_total': 60,
  'leftover': {'igst': 0, 'cgst': 60, 'sgst': 0, 'cess': 0},
  'leftover_total': 60,
};

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

final _sent = <Map<String, dynamic>>[];
late MemoryErrorQueueStore _queue;

Future<void> _pump(WidgetTester t,
    {Future<Gstr3bSetoff> Function()? setoff,
    Future<Gstr3bOutward> Function()? outward,
    bool settle = true,
    bool fails = false}) async {
  t.view.physicalSize = const Size(1080, 4000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      tenantContextProvider.overrideWith((ref) async => _owner),
      reportGstr3bOutwardProvider.overrideWith(
          (ref, p) => (outward ?? () async => Gstr3bOutward.fromJson(_outward))()),
      reportGstr3bInwardProvider.overrideWith((ref, p) async => Gstr3bInward.fromJson(_inward)),
      reportGstr3bSetoffProvider.overrideWith(
          (ref, p) => (setoff ?? () async => Gstr3bSetoff.fromJson(_setoff))()),
      purchasesProvider.overrideWith((ref, tenantId) async => <Purchase>[]),
    ],
    child: const MaterialApp(home: Gstr3bScreen()),
  ));
  if (settle) fails ? await _settle(t) : await t.pumpAndSettle();
}

/// Lets the error capture (app version, support log queue) finish for real.
/// Only on failure screens: real async would also let google_fonts reach for
/// the network.
Future<void> _settle(WidgetTester t) async {
  await t.pumpAndSettle();
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await t.pumpAndSettle();
}

void main() {
  setUp(() {
    PackageInfo.setMockInitialValues(
        appName: 'app', packageName: 'app', version: '0.0.0', buildNumber: '0', buildSignature: '');
    _sent.clear();
    _queue = MemoryErrorQueueStore();
    ErrorReporter.instance =
        ErrorReporter(store: _queue, sink: (row) async => _sent.add(row));
  });

  group('Gstr3bSetoff.fromJson', () {
    test('reads every head; text figures and missing heads included', () {
      final s = Gstr3bSetoff.fromJson({..._setoff, 'cash_total': '60'});
      expect(s.cashTotal, 60);
      expect(s.liabilityTotal, 200);
      expect(s.paidViaItcTotal, 140);
      expect(s.itcUsedTotal, 140);
      expect(s.creditTotal, 200);
      expect(s.leftover['cgst'], 60);
      // The card ties: tax − used = net; claimable − used = left over.
      expect(s.liabilityTotal - s.paidViaItcTotal, s.cashTotal);
      expect(s.creditTotal - s.itcUsedTotal, s.leftoverTotal);
      final bare = Gstr3bSetoff.fromJson(
          {'cash': {}, 'cash_total': 0, 'liability': {}, 'paid_via_itc': {}});
      expect(bare.cash, {'igst': 0, 'cgst': 0, 'sgst': 0, 'cess': 0});
    });

    test('an answer without the figures the screen shows is a failed read', () {
      for (final bad in [
        null,
        const {},
        'x',
        const {'cash': {}, 'liability': {}, 'paid_via_itc': {}},
        const {'cash': {}, 'cash_total': 0, 'paid_via_itc': {}},
        const {'cash': {}, 'cash_total': 0, 'liability': {}},
      ]) {
        expect(() => Gstr3bSetoff.fromJson(bad), throwsFormatException);
      }
    });
  });

  group('read failure words', () {
    test('a read never changes the books; plain advice, never write advice', () {
      final busy = readFailure(PostgrestException(message: 'busy', code: '57014'));
      expect(busy.outcome, ErrorOutcome.noChange);
      final dropped = ErrorResult(errorCodeInfo('NET-02'), outcome: ErrorOutcome.noChange);
      expect(readFailedMessage(dropped, 'GSTR-3B'),
          'Could not load GSTR-3B: connection dropped. Nothing was changed. Tap Try again.');
      final srv = ErrorResult(errorCodeInfo('SRV-02'), outcome: ErrorOutcome.noChange);
      expect(readFailedMessage(srv, 'GSTR-3B'),
          'Could not load GSTR-3B: server busy. Nothing was changed. Wait a minute and tap Try again.');
    });
  });

  group('GSTR-3B screen', () {
    testWidgets('board C: the card is the server sum; left over sits apart', (t) async {
      await _pump(t);
      expect(find.text('Tax on your sales'), findsOneWidget);
      expect(find.text('GST on purchases used this month'), findsOneWidget);
      expect(find.text('Net tax to pay'), findsOneWidget);
      expect(find.text('Tax already paid on purchases (ITC)'), findsNothing);
      // Hero + card line: the server's 60, not 200 − 200 = 0.
      expect(find.text(Money.inr(60)), findsNWidgets(4)); // hero, net line, left over tile, section 4
      expect(find.text('− ${Money.inr(140)}'), findsNWidgets(2)); // card + section 4
      expect(find.byKey(const Key('gstr3b-left-over')), findsOneWidget);
      expect(find.text('Purchase GST left over for next month'), findsOneWidget);
      expect(
          find.text('${Money.inr(200)} claimable − ${Money.inr(140)} used this month. '
              "Not part of this month's sum."),
          findsOneWidget);
    });

    testWidgets('section 4: claimable, used, left over, not claimable', (t) async {
      await _pump(t);
      expect(find.text('Claimable, from GST-registered suppliers'), findsOneWidget);
      expect(find.text("Used against this month's tax"), findsOneWidget);
      expect(find.text('Left over for next month'), findsOneWidget);
      expect(find.text('Not claimable'), findsOneWidget);
      expect(find.text(Money.inr(14)), findsOneWidget);
    });

    testWidgets('board B: nothing left over, no tile, no left-over row', (t) async {
      await _pump(t,
          setoff: () async => Gstr3bSetoff.fromJson({
                ..._setoff,
                'credit': {'igst': 0, 'cgst': 100, 'sgst': 40, 'cess': 0},
                'leftover': {},
                'leftover_total': 0,
              }));
      expect(find.byKey(const Key('gstr3b-left-over')), findsNothing);
      expect(find.text('Left over for next month'), findsNothing);
    });

    testWidgets('board E: one skeleton until every read is back, no figures', (t) async {
      final gate = Completer<Gstr3bSetoff>();
      await _pump(t, setoff: () => gate.future, settle: false);
      await t.pump();
      expect(find.byKey(const Key('gstr3b-loading')), findsOneWidget);
      expect(find.text('3.1 Outward supplies'), findsNothing);
      expect(find.textContaining('₹'), findsNothing);
      gate.complete(Gstr3bSetoff.fromJson(_setoff));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('gstr3b-loading')), findsNothing);
      expect(find.text('3.1 Outward supplies'), findsOneWidget);
    });

    testWidgets('board D: a failed read is the error card over the screen; logged; Try again reloads', (t) async {
      var calls = 0;
      await _pump(t, fails: true, setoff: () async {
        calls++;
        if (calls == 1) throw PostgrestException(message: 'canceling statement due to statement timeout', code: '57014');
        return Gstr3bSetoff.fromJson(_setoff);
      });
      expect(find.byKey(const Key('bl-error-card')), findsOneWidget);
      expect(find.text('No change to the books'), findsOneWidget);
      expect(find.textContaining('Could not load GSTR-3B:'), findsOneWidget);
      expect(find.textContaining('canceling statement'), findsNothing);
      expect(find.textContaining('₹'), findsNothing);
      expect(find.text('No figures are shown until all of GSTR-3B loads.'), findsOneWidget);
      // The real error went to the support log, not the screen.
      final logged = [..._sent.map((r) => '$r'), ..._queue.rows];
      expect(logged, isNotEmpty);
      expect(logged.last, contains('canceling statement'));

      await t.tap(find.byKey(const Key('report-try-again')));
      await _settle(t);
      expect(find.byKey(const Key('bl-error-card')), findsNothing);
      expect(find.text('GST on purchases used this month'), findsOneWidget);
    });

    // Outward failing: gstr3b_outward_test.dart; inward failing:
    // gst_from_bills_test.dart. One failure screen per test file, because the
    // app version captureError reads is cached per run and a second fake-async
    // test cannot await the first one's future.
  });
}
