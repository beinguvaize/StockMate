// The Record payment sheet with an unconfirmed earlier attempt: it says so,
// the slide is off while the bill is read, then the real figures show.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/invoices/data/bill_payment_notes.dart';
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
          check: (_) => gate.future,
          drop: (_, _) => '',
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
    expect(t.widget<BlSlide>(find.byType(BlSlide)).label, contains('400'));
    await t.pumpWidget(const SizedBox());
  });

  Future<void> pumpSheet(
    WidgetTester t, {
    required Future<void> Function(double, String, SheetSession) onRecord,
    required Future<BillPaymentCheck> Function() check,
    String Function(PendingBillPayment, BillPaymentCheck?)? drop,
    double total = 1000,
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
              grandTotal: total,
              paidAmount: 0,
              paymentStatus: 'UNPAID'),
          onRecord: onRecord,
          pending: pending,
          check: (_) => check(),
          drop: drop ?? (_, _) => '',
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
      onRecord: (amt, method, sheet) => recordOnSaleBill(store,
          tenantId: 'T1',
          saleId: 'SAL-1',
          amount: amt,
          date: '2026-12-22',
          method: method,
          sheet: sheet,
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

  testWidgets('already saved: the sheet stays, box holds that payment', (t) async {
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
    expect(t.widget<BlSlide>(find.byType(BlSlide)).label, contains('400'));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('already saved: box holds that payment, not all that is left',
      (t) async {
    final sent = <double>[];
    final p = PendingBillPayment(
        id: 'CP-2',
        tenantId: 'T1',
        saleId: 'SAL-1',
        amount: 500,
        method: 'CASH',
        date: '2026-12-22',
        savedAt: DateTime.now());
    await pumpSheet(
      t,
      total: 2000,
      pending: () async => const [],
      check: () async => const BillPaymentCheck(
          paid: 500, total: 2000, landed: [], unconfirmed: []),
      onRecord: (amt, _, _) async {
        sent.add(amt);
        if (sent.length == 1) throw PaymentAlreadySaved(p);
      },
    );
    await slide(t);
    expect(t.widget<BlSlide>(find.byType(BlSlide)).label, contains('500'));
    await slide(t);
    expect(sent.last, 500);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a held send keeps what was typed (and shows the note)',
      (t) async {
    final sent = <double>[];
    await pumpSheet(
      t,
      pending: () async => const [], // a different shop id would find nothing
      check: () async => BillPaymentCheck(
          paid: 500, total: 1000, landed: [_earlier], unconfirmed: const []),
      onRecord: (amt, _, _) async {
        sent.add(amt);
        if (sent.length == 1) throw UnconfirmedPaymentExists([_earlier]);
      },
    );
    await t.enterText(find.byType(TextField), '300');
    await slide(t);
    expect(find.textContaining('was saved'), findsOneWidget);
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, '300');
    await slide(t);
    expect(sent, [300, 300]);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('walk-in old attempt: the two choices', (t) async {
    final sent = <(double, String?)>[];
    final dropped = <String>[];
    Future<void> open() => pumpSheet(
          t,
          pending: () async => [_earlier],
          drop: (p, bill) {
            dropped.add(p.id);
            return newPaymentNote(p, bill);
          },
          check: () async => BillPaymentCheck(
              paid: 0,
              total: 1000,
              landed: const [],
              unconfirmed: const [],
              cannotTell: [_earlier],
              choose: [_earlier]),
          onRecord: (amt, _, sheet) async => sent.add((amt, sheet.resend)),
        );
    await open();
    await t.tap(find.textContaining('Resend the'));
    await t.pump();
    expect(sent, [(400.0, 'CP-1')]);
    await t.pumpWidget(const SizedBox());
    await open();
    await t.tap(find.text(kNewPaymentLabel));
    await t.pump();
    expect(dropped, ['CP-1']);
    expect(find.textContaining('it will be counted twice'), findsOneWidget);
    expect(find.textContaining('paid of'), findsOneWidget);
    expect(find.text(kNewPaymentLabel), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a failed Resend does not turn the next payment into the old one',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    final store = PendingBillPayments.instance..forgetMemory();
    final old = PendingBillPayment(
        id: 'CP-OLD',
        tenantId: 'T1',
        saleId: 'SAL-1',
        amount: 500,
        method: 'CASH',
        date: '2026-12-22',
        savedAt: DateTime.now().subtract(const Duration(days: 1)));
    await store.add(old);
    var online = false;
    final sent = <(double, String, String)>[];
    await pumpSheet(
      t,
      pending: () => store.forBill('T1', 'SAL-1'),
      check: () async => BillPaymentCheck(
          paid: 0,
          total: 1000,
          landed: const [],
          unconfirmed: const [],
          cannotTell: [old],
          choose: [old]),
      onRecord: (amt, method, sheet) async {
        if (!online) throw 'Recording a payment on this bill needs the internet.';
        await recordOnSaleBill(store,
            tenantId: 'T1',
            saleId: 'SAL-1',
            amount: amt,
            date: '2026-12-23',
            method: method,
            sheet: sheet,
            settle: (
                {required amount,
                required method,
                required date,
                required opId}) async {
          sent.add((amount, date, opId));
          return {'paid_amount': amount};
        });
      },
    );
    await t.tap(find.textContaining('Resend the'));
    await t.pump();
    expect(find.textContaining('needs the internet'), findsOneWidget);
    online = true;
    await t.enterText(find.byType(TextField), '300');
    await slide(t);
    expect(sent, hasLength(1));
    expect((sent.single.$1, sent.single.$2), (300.0, '2026-12-23'));
    expect(sent.single.$3, isNot('CP-OLD'));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('signed-in shop differs from the bill\'s: note shown, not held '
      'for ever', (t) async {
    SharedPreferences.setMockInitialValues({});
    final store = PendingBillPayments.instance..forgetMemory();
    await store.add(PendingBillPayment(
        id: 'CP-B',
        tenantId: 'BILL-SHOP',
        saleId: 'SAL-1',
        amount: 400,
        method: 'CASH',
        date: '2026-12-22',
        savedAt: DateTime.now()));
    final sent = <double>[];
    await pumpSheet(
      t,
      pending: () => store.forBill('SIGNED-IN-SHOP', 'SAL-1'),
      check: () => checkPendingPayments(store, 'SAL-1',
          readBill: (_) async =>
              {'tenant_id': 'BILL-SHOP', 'paidAmount': 0, 'totalAmount': 1000},
          hasReceipt: (_, _) async => null),
      onRecord: (amt, method, sheet) async {
        await recordOnSaleBill(store,
            tenantId: 'BILL-SHOP',
            saleId: 'SAL-1',
            amount: amt,
            date: '2026-12-23',
            method: method,
            sheet: sheet,
            settle: (
                {required amount,
                required method,
                required date,
                required opId}) async {
          sent.add(amount);
          return {'paid_amount': amount};
        });
      },
    );
    await t.enterText(find.byType(TextField), '300');
    await slide(t);
    expect(sent, isEmpty);
    expect(find.textContaining('may or may not'), findsOneWidget);
    await slide(t);
    expect(sent, [300]);
    await t.pumpWidget(const SizedBox());
  });

  for (final landed300 in [true, false]) {
    testWidgets(
        'already saved, and the re-read also clears the ₹300: it is said '
        '(${landed300 ? 'landed' : 'did not land'})', (t) async {
      SharedPreferences.setMockInitialValues({});
      final store = PendingBillPayments.instance..forgetMemory();
      PendingBillPayment held(String id, double amount, String method,
              Duration age) =>
          PendingBillPayment(
              id: id,
              tenantId: 'T1',
              saleId: 'SAL-1',
              amount: amount,
              method: method,
              date: '2026-12-23',
              savedAt: DateTime.now().subtract(age));
      await store.add(held('CP-300', 300, 'UPI',
          landed300 ? Duration.zero : const Duration(hours: 1)));
      await store.add(held('CP-100', 100, 'CASH', Duration.zero));
      final receipts = {'CP-100', if (landed300) 'CP-300'};
      var online = false;
      await pumpSheet(
        t,
        pending: () => store.forBill('T1', 'SAL-1'),
        check: () => checkPendingPayments(store, 'SAL-1',
            readBill: (_) async {
              if (!online) throw TimeoutException('bad connection');
              return {
                'tenant_id': 'T1',
                'paidAmount': landed300 ? 400 : 100,
                'totalAmount': 1000
              };
            },
            hasReceipt: (p, _) async => receipts.contains(p.id)),
        onRecord: (amt, method, sheet) async {
          await recordOnClientBill((_, _) async => {'duplicate': true}, store,
              tenantId: 'T1',
              clientId: 'C1',
              saleId: 'SAL-1',
              amount: amt,
              date: '2026-12-23',
              method: method,
              sheet: sheet);
        },
      );
      online = true;
      await t.enterText(find.byType(TextField), '100');
      await slide(t);
      await t.pump();
      expect(find.textContaining('was already saved'), findsOneWidget);
      expect(
          find.textContaining(landed300
              ? 'The earlier payment of ₹300 (UPI) from 23 Dec was saved.'
              : 'The payment of ₹300 (UPI) from 23 Dec did not reach the server'),
          findsOneWidget);
      expect(await store.forBill('T1', 'SAL-1'), isEmpty);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('same amount just reported saved: asked; No sends nothing',
      (t) async {
    final sent = <bool>[];
    await pumpSheet(
      t,
      pending: () async => const [],
      check: () async => const BillPaymentCheck(
          paid: 500, total: 1000, landed: [], unconfirmed: []),
      onRecord: (_, _, sheet) async {
        if (!sheet.another) {
          throw RepeatOfSaved(500, 'CASH', DateTime.now());
        }
        sent.add(sheet.another);
      },
    );
    for (final answer in ['No, it is the same payment', 'Record another ₹500']) {
      t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(
          find.text('₹500 cash was already saved on this bill a moment ago. '
              'Record another ₹500 cash?'),
          findsOneWidget);
      final no = t.widget<FilledButton>(find.byType(FilledButton));
      expect(no.autofocus, true, reason: 'the default is No');
      expect(sent, isEmpty);
      await t.tap(find.text(answer));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(PaymentSheet), findsOneWidget);
      expect(sent, answer.startsWith('No') ? isEmpty : [true]);
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('unreadable saved notes are said on the sheet', (t) async {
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
          warning: () async => PendingBillPayments.damagedLine,
          onRecord: (_, _, _) async {},
          pending: () async => const [],
          check: (_) async => const BillPaymentCheck(
              paid: 0, total: 1000, landed: [], unconfirmed: []),
          drop: (_, _) => '',
        ),
      ),
    ));
    await t.pump();
    expect(find.text(PendingBillPayments.damagedLine), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  test('the resend buttons name the method', () {
    PendingBillPayment p(String method) => PendingBillPayment(
        id: method,
        tenantId: 'T1',
        saleId: 'S',
        amount: 100,
        method: method,
        date: '2026-12-23',
        savedAt: DateTime.now());
    expect(resendLabel(p('CASH')),
        'Resend the ₹100 cash from 23 Dec (safe: counted once)');
    expect(resendLabel(p('UPI')), contains('₹100 UPI from'));
  });
}
