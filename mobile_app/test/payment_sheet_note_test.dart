// The Record payment sheet with an unconfirmed earlier attempt: it says so,
// the slide is off while the bill is read, then the real figures show.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/invoices/data/client_bill_payment.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';

const _earlier = PendingBillPayment(
    id: 'CP-1', saleId: 'SAL-1', amount: 400, method: 'CASH', date: '2026-12-22');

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
          pending: () async => const [_earlier],
          check: () => gate.future,
        ),
      ),
    ));
    await t.pump();
    expect(find.textContaining('may have been saved. Checking'), findsOneWidget);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).enabled, false);

    gate.complete(const BillPaymentCheck(
        paid: 400, total: 1000, landed: [_earlier], unconfirmed: []));
    await t.pump();
    await t.pump();
    expect(find.textContaining('was saved'), findsOneWidget);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).enabled, true);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).label, contains('600'));
    await t.pumpWidget(const SizedBox());
  });
}
