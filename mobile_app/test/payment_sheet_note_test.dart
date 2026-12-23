// The Record payment sheet with an unconfirmed earlier attempt: it says so,
// the slide is off while the bill is read, then the real figures show.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/invoices/data/client_bill_payment.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';

final _earlier = PendingBillPayment(
    id: 'CP-1',
    tenantId: 'T1',
    saleId: 'SAL-1',
    amount: 400,
    method: 'CASH',
    date: '2026-12-22',
    savedAt: DateTime.now());

void main() {
  GoogleFonts.config.allowRuntimeFetching = false;

  testWidgets('note and disabled slide while checking, then the bill',
      (t) async {
    // Wide: the test font is far wider than the app's.
    t.view.physicalSize = const Size(900, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final gate = Completer<BillPaymentCheck>();
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PaymentSheet(
          invoice: Invoice(
              id: 'SAL-1',
              grandTotal: 1000,
              paidAmount: 0,
              paymentStatus: 'UNPAID'),
          onRecord: (_, _, _) async {},
          pending: () async => [_earlier],
          check: () => gate.future,
        ),
      ),
    ));
    await t.pump();
    expect(find.textContaining('may have been saved. Checking'), findsOneWidget);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).enabled, false);

    gate.complete(BillPaymentCheck(
        paid: 400, total: 1000, landed: [_earlier], unconfirmed: const []));
    await t.pump();
    await t.pump();
    expect(find.textContaining('was saved'), findsOneWidget);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).enabled, true);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).label, contains('600'));
    await t.pumpWidget(const SizedBox());
  });

  Future<void> pumpSheet(
    WidgetTester t, {
    required Future<void> Function(double, String, Set<String>) onRecord,
    required Future<BillPaymentCheck> Function() check,
    required Future<List<PendingBillPayment>> Function() pending,
  }) async {
    t.view.physicalSize = const Size(900, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PaymentSheet(
          invoice: Invoice(
              id: 'SAL-1',
              grandTotal: 1000,
              paidAmount: 0,
              paymentStatus: 'UNPAID'),
          onRecord: onRecord,
          pending: pending,
          check: check,
        ),
      ),
    ));
    await t.pump();
    await t.pump();
  }

  Future<void> slide(WidgetTester t) async {
    await t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
    await t.pump();
  }

  testWidgets('walk-in: another amount is sent after the note', (t) async {
    SharedPreferences.setMockInitialValues({});
    final store = PendingBillPayments.instance..forgetMemory();
    await store.add(_earlier);
    final sent = <double>[];
    await pumpSheet(
      t,
      pending: () => store.forBill('T1', 'SAL-1'),
      check: () async => BillPaymentCheck(
          paid: 0,
          total: 1000,
          landed: const [],
          unconfirmed: const [],
          cannotTell: [_earlier]),
      onRecord: (amt, method, checked) => recordOnSaleBill(store,
          tenantId: 'T1',
          saleId: 'SAL-1',
          amount: amt,
          date: '2026-12-22',
          method: method,
          checked: checked,
          settle: (
              {required amount,
              required method,
              required date,
              required opId}) async {
        sent.add(amount);
        return {'paid_amount': amount};
      }),
    );
    await t.enterText(find.byType(TextField), '250');
    await slide(t);
    expect(sent, [250]);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a held send is never silent', (t) async {
    await pumpSheet(
      t,
      pending: () async => [_earlier],
      check: () async => throw TimeoutException('x'),
      onRecord: (_, _, _) async => throw UnconfirmedPaymentExists([_earlier]),
    );
    await slide(t);
    expect(find.textContaining('was not sent'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('already saved: the sheet stays, shows what is left', (t) async {
    var tries = 0;
    await pumpSheet(
      t,
      pending: () async => const [],
      check: () async => const BillPaymentCheck(
          paid: 500, total: 1000, landed: [], unconfirmed: []),
      onRecord: (_, _, _) async {
        tries++;
        throw PaymentAlreadySaved(_earlier);
      },
    );
    await slide(t);
    expect(tries, 1);
    expect(find.textContaining('was already saved'), findsOneWidget);
    expect(find.textContaining('slide again'), findsOneWidget);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).label, contains('500'));
    await t.pumpWidget(const SizedBox());
  });
}
