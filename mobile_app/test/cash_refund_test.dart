// Cash return and refund on the phone (boards Phone 1-10):
//   * pure rules: breakdown lines, the limit as shown, slide words, failures
//   * the return form's "How do you settle this?" in every state: keep as
//     credit, money back, over the limit, part clears a debt, nothing can go
//     back, offline, staff without the right, refused, unclear + re-read,
//     one id per opened form, walk-in
//   * Pay back credit (Phone 4), the statement's refund line and its sheet
//     (Phone 5, Phone 9: owner vs staff, delete), the returns list
//
// Every figure here is made up.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_errors.dart' show kBillStillSavingText;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/utils/return_refund.dart';
import 'package:mobile_app/core/design/bl_widgets.dart' show BlSlide;
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/statement_window.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_detail_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_statement_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/finance/data/recurring.dart' show todayIst;
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart'
    show tenantProfileProvider;
import 'package:mobile_app/features/refunds/data/client_refund.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/refunds/presentation/pay_back_sheet.dart';
import 'package:mobile_app/features/refunds/presentation/refund_widgets.dart';
import 'package:mobile_app/features/returns/data/models/sales_return.dart';
import 'package:mobile_app/features/returns/presentation/sales_return_form_screen.dart';
import 'package:mobile_app/features/returns/presentation/sales_returns_tab.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/bill_actions.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class _FakeSync extends Fake implements SyncService {
  _FakeSync([this.saleNotSaved]);

  /// When set, the bill is not on the server yet: the return guard says so.
  final String? saleNotSaved;

  @override
  Future<void> ensureBillSent(String saleId) async {}

  @override
  Future<void> ensureSaleOnServer(String saleId,
      {Duration wait = SyncService.kBillSendWait}) async {
    if (saleNotSaved != null) throw BillNotSentException(saleNotSaved!);
  }
}

class _Api implements RefundsApi {
  bool online = true;
  bool can = true;
  Object? canFails;
  double Function(double? value) limit = (v) => v ?? 500;
  Object? limitFails;
  double? balance = 0;

  final returns = <Map<String, Object?>>[];
  final returnOutcomes = <Object>[];
  Map<String, dynamic>? returnFound;
  ClientRefund? refundFound;

  final credits = <Map<String, Object?>>[];
  final creditOutcomes = <Object>[];

  final deletes = <String>[];
  final deleteOutcomes = <Object>[];

  List<ClientRefund> refunds = [];
  List<Map<String, dynamic>> clientReturnRows = [];
  int limitReads = 0;

  @override
  Future<bool> isOnline() async => online;
  @override
  Future<bool> canRefund() async {
    if (canFails != null) throw canFails!;
    return can;
  }

  @override
  Future<double> refundLimit(String t, String? c, {double? returnValue}) async {
    limitReads++;
    if (limitFails != null) throw limitFails!;
    return limit(returnValue);
  }

  @override
  Future<double?> clientBalance(String t, String c) async => balance;

  @override
  Future<void> processReturn({
    required String id,
    required String tenantId,
    String? saleId,
    String? invoiceId,
    String? clientId,
    String? clientName,
    required List<Map<String, dynamic>> items,
    required double totalAmount,
    String? reason,
    required String date,
    double? refundAmount,
    String? refundMethod,
  }) async {
    returns.add({
      'id': id,
      'total': totalAmount,
      'amount': refundAmount,
      'method': refundMethod,
    });
    if (returnOutcomes.isNotEmpty) {
      final o = returnOutcomes.removeAt(0);
      if (o is! bool) throw o;
    }
  }

  @override
  Future<Map<String, dynamic>?> returnRow(String t, String id) async => returnFound;
  @override
  Future<ClientRefund?> refundRow(String t, String id) async => refundFound;

  @override
  Future<Map<String, dynamic>> refundCredit({
    required String id,
    required String tenantId,
    required String clientId,
    required double amount,
    required String method,
    required String date,
    String? notes,
  }) async {
    credits.add({'id': id, 'amount': amount, 'method': method});
    if (creditOutcomes.isNotEmpty) {
      final o = creditOutcomes.removeAt(0);
      if (o is Map<String, dynamic>) return o;
      throw o;
    }
    return {
      'duplicate': false,
      'refund_id': id,
      'amount': amount,
      'method': method,
      'credit_left': 0,
    };
  }

  @override
  Future<Map<String, dynamic>> deleteRefund(String t, String id) async {
    deletes.add(id);
    if (deleteOutcomes.isNotEmpty) {
      final o = deleteOutcomes.removeAt(0);
      if (o is Map<String, dynamic>) return o;
      throw o;
    }
    return {'deleted': true, 'already': false, 'refund_id': id};
  }

  @override
  Future<List<ClientRefund>> clientRefunds(String t, String c) async => refunds;
  @override
  Future<List<ClientRefund>> refundsOn(String t, String d) async => refunds;
  @override
  Future<List<ClientRefund>> returnRefunds(String t) async => refunds;
  @override
  Future<List<Map<String, dynamic>>> clientReturns(String t, String c) async =>
      clientReturnRows;
}

TenantContext _ctx(List<String> roles) => TenantContext(
      userProfile: UserProfile(
          id: 'U1', email: '', name: 'User', roles: roles, tenantId: 'T1'),
      tenant: const Tenant(
          id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
    );

// The shop's day, which the forms date their records by.
String _today() => todayIst();

PostgrestException _refused(String msg, String hint) =>
    PostgrestException(message: msg, code: 'P0001', hint: hint);

/// A named client's paid bill: two lines, no GST, so a return of one unit
/// of each is ₹860.
Invoice _bill({String? clientId = 'C1', String method = 'CASH', double paid = 2450}) =>
    Invoice(
      id: 'SAL-S1',
      clientId: clientId,
      clientName: clientId == null ? null : 'Test Client',
      invoiceDate: _today(),
      grandTotal: 2450,
      paidAmount: paid,
      paymentMethod: method,
      saleId: 'SAL-S1',
      items: const [
        {'id': 'P1', 'name': 'Rice 5kg', 'quantity': 2, 'rate': 500, 'taxRate': 0},
        {'id': 'P2', 'name': 'Oil 1L', 'quantity': 3, 'rate': 360, 'taxRate': 0},
      ],
    );

Future<void> _slide(WidgetTester t, Key key) async {
  await t.drag(find.byKey(key), const Offset(500, 0));
  await t.pumpAndSettle();
}

String _slideLabel(WidgetTester t, Key key) =>
    (t.widget(find.byKey(key)) as BlSlide).label;

bool _slideOn(WidgetTester t, Key key) =>
    (t.widget(find.byKey(key)) as BlSlide).enabled;

void main() {
  // ── pure rules ────────────────────────────────────────────────────────────
  group('rules', () {
    test('Phone 2: part clears a debt, the rest goes back', () {
      const plan = SettlePlan(value: 860, limit: 660);
      expect(plan.cleared, 200);
      final lines = refundBreakdown(
          plan: plan, amount: 660, method: RefundMethod.cash, owedBill: 'INV-1');
      expect([for (final l in lines) l.label], [
        'First clears what they owe on INV-1',
        'Paid back now in cash',
      ]);
      expect([for (final l in lines) l.amount], [200, 660]);
    });

    test('Phone 6: a smaller amount leaves the rest as credit', () {
      const plan = SettlePlan(value: 860, limit: 660);
      final lines =
          refundBreakdown(plan: plan, amount: 500, method: RefundMethod.upi);
      expect(lines.map((l) => l.label), [
        'First clears what they owe',
        'Paid back now by UPI',
        'Stays as credit on their account',
      ]);
      expect(lines.last.amount, 160);
    });

    test('no breakdown when nothing clears, or the amount is refused', () {
      expect(
          refundBreakdown(
              plan: const SettlePlan(value: 860, limit: 860),
              amount: 860,
              method: RefundMethod.cash),
          isEmpty);
      expect(
          refundBreakdown(
              plan: const SettlePlan(value: 860, limit: 660),
              amount: 700,
              method: RefundMethod.cash),
          isEmpty);
    });

    test('amount checks and the over-limit words', () {
      expect(checkRefundAmount(null, 500), AmountCheck.empty);
      expect(checkRefundAmount(0, 500), AmountCheck.zero);
      expect(checkRefundAmount(500.004, 500), AmountCheck.ok);
      expect(checkRefundAmount(500.5, 500), AmountCheck.over);
      expect(overLimitText(860), 'Only ₹860 can go back. Lower the amount.');
      expect(overLimitText(500, held: true), 'Only ₹500 is held');
      expect(parseRefundAmount('1,200.505'), 1200.51);
      expect(parseRefundAmount(''), isNull);
      expect(amountText(659.5), '659.50');
      expect(rupees(860), '₹860');
    });

    test('slide words', () {
      expect(returnSlideLabel(units: 0, payBack: false), 'Pick what is coming back');
      expect(returnSlideLabel(units: 3, payBack: false), 'Slide to return 3 units');
      expect(returnSlideLabel(units: 1, payBack: false), 'Slide to return 1 unit');
      expect(returnSlideLabel(units: 3, payBack: true, amount: 860),
          'Slide to return and pay ₹860');
      expect(
          returnSlideLabel(
              units: 3, payBack: true, amount: 900, check: AmountCheck.over),
          'Lower the amount to go on');
      expect(
          returnSlideLabel(units: 3, payBack: true, check: AmountCheck.empty),
          'Enter the amount to go on');
    });

    test('card lines and the account after', () {
      expect(moneyBackSubtitle(const SettlePlan(value: 860, limit: 860)),
          'They paid for this bill, so up to ₹860 can go back');
      expect(
          moneyBackSubtitle(const SettlePlan(value: 860, limit: 660),
              where: OwedWhere.otherBill, otherBill: 'INV-2'),
          'They still owe ₹200 on INV-2, so up to ₹660 can go back');
      expect(keepCreditSubtitle(const SettlePlan(value: 860, limit: 660)),
          '₹200 comes off what they owe, ₹660 stays as credit');
      expect(accountAfterText(-500), 'Still in advance · ₹500');
      expect(accountAfterText(0), 'Settled · ₹0');
      expect(accountAfterText(200), 'Owes ₹200');
      expect(leftOnAccountText(-160), '₹160 in advance');
      expect(walkInStartMethod('UPI'), RefundMethod.upi);
      expect(walkInStartMethod('CARD'), RefundMethod.cash);
      expect(walkInStartMethod('NEFT'), RefundMethod.bank);
      expect(walkInStartMethod(null), RefundMethod.cash);
    });

    test('failures: refused shows the server, unclear never says not saved', () {
      final refused = _refused('Only ₹500 can go back now.', 'REFUND_OVER_CREDIT');
      expect(refundFailureKind(refused), RefundFailure.refused);
      expect(refundFailureText(refused, where: 'Returns'),
          'Only ₹500 can go back now.');
      expect(
          refundFailureKind(
              const PostgrestException(message: 'x', code: 'PGRST202')),
          RefundFailure.notOnServer);
      final t = TimeoutException('slow');
      expect(refundFailureKind(t), RefundFailure.unclear);
      final text = refundFailureText(t, where: 'Returns');
      expect(text, startsWith('May have gone through'));
      expect(text.toLowerCase(), isNot(contains('not saved')));
      expect(refundFailureKind('offline'), RefundFailure.notSent);
    });

    test('return failures: bill missing, over-return, transport', () {
      const fk = PostgrestException(
          message: 'insert or update on table "sales_returns" violates foreign '
              'key constraint "sales_returns_sale_id_fkey"',
          code: '23503');
      expect(returnFailureText(fk),
          'This bill is still being saved. Try again in a moment.');
      // Another foreign key is not the bill: the server's words, as before.
      const other = PostgrestException(
          message: 'violates foreign key constraint "sales_returns_client_id_fkey"',
          code: '23503');
      expect(returnFailureText(other), contains('client_id_fkey'));
      const over = PostgrestException(
          message: 'Only 0 of Britannia Bread left to return on this bill.',
          code: '23514',
          details: 'Sold 1, already returned 1, this return asks for 1.',
          hint: 'RETURN_QTY_EXCEEDS_SOLD');
      expect(refundFailureKind(over), RefundFailure.refused);
      expect(returnFailureText(over),
          'Only 0 of Britannia Bread left to return on this bill. Nothing was saved.');
      final t = TimeoutException('slow');
      expect(returnFailureText(t),
          'May have gone through. Check Returns before trying again.');
      expect(returnFailureText(t).toLowerCase(), isNot(contains('nothing was saved')));
    });

    test('return before dispatch: a definite refusal, nothing saved', () {
      const e = PostgrestException(
          message: 'This bill has not been dispatched yet. Dispatch it or edit '
              'the bill instead.',
          code: '23514',
          hint: 'RETURN_BEFORE_DISPATCH');
      expect(refundFailureKind(e), RefundFailure.refused);
      expect(returnFailureText(e),
          'This bill has not been dispatched yet. Dispatch it or edit the '
          'bill instead. Nothing was saved.');
      expect(returnFailureText(e).toLowerCase(), isNot(contains('check')));
      // A voided bill (20270161) stays the server's own sentence.
      const v = PostgrestException(
          message: 'This bill is voided. Unvoid it first, then record or undo '
              'its return.',
          code: 'P0001',
          hint: 'BILL_IS_VOIDED');
      expect(refundFailureKind(v), RefundFailure.refused);
      expect(returnFailureText(v), startsWith('This bill is voided.'));
    });

    test('fulfillment status: read from the sale row, carried to the bill', () {
      expect(isPendingDispatch('PENDING_DISPATCH'), isTrue);
      expect(isPendingDispatch('pending_dispatch'), isTrue);
      expect(isPendingDispatch('DISPATCHED'), isFalse);
      expect(isPendingDispatch('FULFILLED'), isFalse);
      expect(isPendingDispatch(null), isFalse);
      final s = Sale.fromJson(
          {'id': 'SAL-D1', 'fulfillment_status': 'PENDING_DISPATCH'});
      expect(s.fulfillmentStatus, 'PENDING_DISPATCH');
      expect(Invoice.fromSale(s).fulfillmentStatus, 'PENDING_DISPATCH');
      expect(Sale.fromJson({'id': 'SAL-D2'}).fulfillmentStatus, isNull);
    });

    test('statement window: returns and refunds have their own totals', () {
      final w = statementWindow(
        const [
          (date: '2026-11-18', debit: 2450, credit: 0),
          (date: '2026-11-18', debit: 0, credit: 2450),
          (date: '2026-12-13', debit: 0, credit: 860),
          (date: '2026-12-13', debit: 860, credit: 0),
        ],
        0,
        '2026-11-01',
        '2026-12-31',
        kinds: const [
          LedgerKind.bill,
          LedgerKind.payment,
          LedgerKind.ret,
          LedgerKind.refund,
        ],
      );
      expect(w.billed, 2450);
      expect(w.received, 2450);
      expect(w.returned, 860);
      expect(w.paidBack, 860);
      expect(w.bills, 1);
      expect(w.payments, 1);
      expect(w.returns, 1);
      expect(w.refunds, 1);
      expect(w.closing, 0);
    });

    test('a bill whose return has a refund is held, with its heading', () {
      expect(billHeldCodes, contains('RETURN_HAS_REFUND'));
      expect(billRefusalHeading('RETURN_HAS_REFUND'), 'It has a refund');
    });
  });

  // ── the return form ───────────────────────────────────────────────────────
  group('return form', () {
    late _Api api;
    setUp(() => api = _Api());

    Future<void> pump(WidgetTester t,
        {Invoice? invoice, List<Sale> sales = const [], _FakeSync? sync, Future<ReturnBillAnswer>? bill}) async {
      t.view.physicalSize = const Size(400, 2400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          refundsApiProvider.overrideWithValue(api),
          syncServiceProvider.overrideWithValue(sync ?? _FakeSync()),
          returnBillReaderProvider.overrideWithValue((_) => bill ?? Future.value((bill: null, known: null, failed: false))),
          tenantContextProvider.overrideWith((ref) async => _ctx(['OWNER'])),
          tenantProfileProvider.overrideWith((ref) async => null),
          recentSalesProvider.overrideWith((ref) async => sales),
          invoicesProvider.overrideWith((ref) async => []),
          clientsProvider.overrideWith((ref) async => []),
        ],
        // Opened from a screen, as on the phone, so "back" has somewhere
        // to go.
        child: MaterialApp(
          home: Builder(
            builder: (c) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(c).push(MaterialPageRoute(
                    builder: (_) =>
                        SalesReturnFormScreen(invoice: invoice ?? _bill()))),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
    }

    /// One of each line: ₹500 + ₹360 = ₹860.
    Future<void> pickTwo(WidgetTester t) async {
      await t.tap(find.text('Rice 5kg'));
      await t.pump();
      await t.tap(find.text('Oil 1L'));
      await t.pump(const Duration(milliseconds: 400));
      await t.pumpAndSettle();
    }

    const slide = ValueKey('return-slide');

    testWidgets('Phone 1: starts on keep as credit; sends no refund',
        (t) async {
      api.limit = (v) => v ?? 0; // a paid bill: all of it can go back
      await pump(t);
      await pickTwo(t);
      expect(find.text('HOW DO YOU SETTLE THIS?'), findsOneWidget);
      expect(find.text('Keep as credit on their account'), findsOneWidget);
      expect(find.text('They paid for this bill, so up to ₹860 can go back'),
          findsOneWidget);
      expect(_slideLabel(t, slide), 'Slide to return 2 units');
      await _slide(t, slide);
      expect(api.returns, hasLength(1));
      expect(api.returns.single['amount'], isNull);
      expect(api.returns.single['method'], isNull);
      expect(api.returns.single['id'], startsWith('CRN-'));
    });

    testWidgets('Phone 1/5: give money back, then the done screen',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.balance = 0;
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('refund-amount')), findsOneWidget);
      expect(find.text('All of it'), findsOneWidget);
      expect(_slideLabel(t, slide), 'Slide to return and pay ₹860');
      api.refundFound = ClientRefund(
          id: 'RFD-x', amount: 860, method: 'CASH', date: _today());
      await _slide(t, slide);
      expect(api.returns.single['amount'], 860);
      expect(api.returns.single['method'], 'CASH');
      expect(find.text('Return done, ₹860 paid back'), findsOneWidget);
      expect(find.text('Paid back in cash'), findsOneWidget);
      expect(find.text('Settled · ₹0'), findsOneWidget);
      expect(find.text('₹860 goes out of the cash book today.'), findsOneWidget);
      expect(find.byKey(const ValueKey('refund-print-slip')), findsOneWidget);
      expect(find.byKey(const ValueKey('refund-share-slip')), findsOneWidget);
    });

    testWidgets('Phone 8: over the most is red, and the slide stays off',
        (t) async {
      api.limit = (v) => v ?? 0;
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const ValueKey('refund-amount')), '900');
      await t.pumpAndSettle();
      expect(find.text('Only ₹860 can go back. Lower the amount.'),
          findsOneWidget);
      expect(find.text('Use ₹860'), findsOneWidget);
      expect(_slideLabel(t, slide), 'Lower the amount to go on');
      expect(_slideOn(t, slide), isFalse);
      await t.tap(find.text('Use ₹860'));
      await t.pumpAndSettle();
      expect(_slideOn(t, slide), isTrue);
    });

    testWidgets('Phone 2/6: part clears a debt; a smaller amount stays credit',
        (t) async {
      api.limit = (v) => 660;
      await pump(t);
      await pickTwo(t);
      expect(find.text('₹200 comes off what they owe, up to ₹660 can go back'),
          findsOneWidget);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      expect(find.text('First clears what they owe'), findsOneWidget);
      expect(find.text('Paid back now in cash'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('refund-method-UPI')));
      await t.enterText(find.byKey(const ValueKey('refund-amount')), '500');
      await t.pumpAndSettle();
      expect(find.text('Paid back now by UPI'), findsOneWidget);
      expect(find.text('Stays as credit on their account'), findsOneWidget);
      expect(_slideLabel(t, slide), 'Slide to return and pay ₹500');
      await _slide(t, slide);
      expect(api.returns.single['amount'], 500);
      expect(api.returns.single['method'], 'UPI');
    });

    testWidgets('Phone 3: nothing can go back, one fixed result', (t) async {
      api.limit = (v) => 0;
      api.balance = 2450;
      await pump(t, invoice: _bill(paid: 0));
      await pickTwo(t);
      expect(find.text('Take it off what they owe'), findsOneWidget);
      expect(find.text('Give money back now'), findsNothing);
      expect(find.text('No money to give back: this bill has not been paid yet.'),
          findsOneWidget);
      expect(find.text('₹1,590'), findsOneWidget);
      expect(_slideLabel(t, slide), 'Slide to return 2 units');
    });

    testWidgets('offline: money back is not offered; keep as credit still works',
        (t) async {
      api.online = false;
      await pump(t);
      await pickTwo(t);
      expect(find.text(kRefundNeedsInternet), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('refund-amount')), findsNothing);
      expect(api.limitReads, 0);
      expect(_slideLabel(t, slide), 'Slide to return 2 units');
    });

    testWidgets('staff without the right: the card says so', (t) async {
      api.can = false;
      await pump(t);
      await pickTwo(t);
      expect(find.text(kRefundNotAllowed), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('refund-amount')), findsNothing);
    });

    testWidgets('an older server: plain line, keep as credit only', (t) async {
      api.canFails = const PostgrestException(message: 'no', code: 'PGRST202');
      await pump(t);
      await pickTwo(t);
      expect(find.text(kRefundNotOnServer), findsOneWidget);
    });

    testWidgets('refused: the server sentence, the form kept, limit re-read',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(
          _refused('Only ₹500 can go back now.', 'REFUND_OVER_RETURN'));
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      final before = api.limitReads;
      await _slide(t, slide);
      expect(find.text('Only ₹500 can go back now.'), findsOneWidget);
      expect(find.byKey(const ValueKey('refund-check-again')), findsNothing);
      expect(find.byType(SalesReturnFormScreen), findsOneWidget);
      expect(api.limitReads, greaterThan(before));
    });

    testWidgets('other refusals: the server words in the box', (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(_refused(
          'This login cannot pay money back.', 'REFUND_NOT_ALLOWED'));
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      await _slide(t, slide);
      expect(find.byKey(const ValueKey('refund-error')), findsOneWidget);
      expect(find.text('This login cannot pay money back.'), findsOneWidget);
    });

    group('the figure is not sure', () {
      // 500 paid with its GST inside, in a shop that now adds GST on top.
      final paid500 = Invoice(
        id: 'SAL-S1',
        clientName: 'Walk-in',
        invoiceDate: _today(),
        grandTotal: 500,
        paidAmount: 500,
        paymentMethod: 'CASH',
        saleId: 'SAL-S1',
        items: const [
          {'id': 'P1', 'name': 'Rice 5kg', 'quantity': 1, 'rate': 500, 'taxRate': 18},
        ],
      );
      const note = ValueKey('return-unsure');
      Future<void> pick(WidgetTester t) async {
        await t.tap(find.text('Rice 5kg'));
        await t.pumpAndSettle();
      }

      testWidgets('while the bill is asked for; sure once the answer is there', (t) async {
        final answer = Completer<ReturnBillAnswer>();
        await pump(t, invoice: paid500, bill: answer.future);
        expect(find.byKey(note), findsNothing);
        await pick(t);
        expect(find.textContaining('Checking how this bill was made'), findsOneWidget);
        expect(_slideLabel(t, slide), 'Slide to return and pay');
        answer.complete((bill: null, known: const KnownBill('INCLUSIVE', 500), failed: false));
        await t.pumpAndSettle();
        expect(find.byKey(note), findsNothing);
        expect(_slideLabel(t, slide), 'Slide to return and pay ₹500');
      });

      testWidgets('when it could not be read: said, and it can still be sent', (t) async {
        await pump(t, invoice: paid500, bill: Future.value((bill: null, known: null, failed: true)));
        await pick(t);
        expect(find.textContaining('This bill could not be checked'), findsOneWidget);
        expect(find.text('About ₹500'), findsWidgets);
        expect(_slideLabel(t, slide), 'Slide to return and pay');
        await _slide(t, slide);
        expect(api.returns, hasLength(1));
      });
    });

    testWidgets('a free line stays free: no price is made up for it', (t) async {
      await pump(t,
          invoice: Invoice(
            id: 'SAL-S1',
            clientId: 'C1',
            clientName: 'Test Client',
            invoiceDate: _today(),
            grandTotal: 1000,
            paidAmount: 1000,
            paymentMethod: 'CASH',
            saleId: 'SAL-S1',
            items: const [
              {'id': 'P1', 'name': 'Rice 5kg', 'quantity': 2, 'rate': 500, 'taxRate': 0},
              {'id': 'P2', 'name': 'Oil 1L', 'quantity': 3, 'rate': 0, 'taxRate': 0},
            ],
          ));
      await pickTwo(t);
      expect(find.textContaining('₹500'), findsWidgets);
      expect(find.textContaining('₹700'), findsNothing); // 500 + 1000 / 5 units
    });

    testWidgets('bill still being saved: nothing is sent, says so', (t) async {
      api.limit = (v) => v ?? 0;
      await pump(t, sync: _FakeSync(kBillStillSavingText));
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      await _slide(t, slide);
      expect(api.returns, isEmpty, reason: 'the return waits for its bill');
      expect(find.text(kBillStillSavingText), findsOneWidget);
      expect(find.byType(SalesReturnFormScreen), findsOneWidget);
    });

    testWidgets('the bill missing on the server (FK): the same plain sentence',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(const PostgrestException(
          message: 'insert or update on table "sales_returns" violates foreign '
              'key constraint "sales_returns_sale_id_fkey"',
          code: '23503',
          details: 'Key (sale_id)=(SAL-S1) is not present in table "sales".'));
      await pump(t);
      await pickTwo(t);
      await _slide(t, slide);
      expect(find.text(kBillStillSavingText), findsOneWidget);
      expect(find.textContaining('foreign key'), findsNothing);
      expect(find.byKey(const ValueKey('refund-check-again')), findsNothing);
    });

    testWidgets('returned more than sold: the server sentence, nothing saved',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(const PostgrestException(
          message: 'Only 0 of Rice 5kg left to return on this bill.',
          code: '23514',
          details: 'Sold 2, already returned 2, this return asks for 1.',
          hint: 'RETURN_QTY_EXCEEDS_SOLD'));
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      await _slide(t, slide);
      expect(
          find.text('Only 0 of Rice 5kg left to return on this bill. '
              'Nothing was saved.'),
          findsOneWidget);
      expect(find.textContaining('May have gone through'), findsNothing);
      expect(find.byKey(const ValueKey('refund-check-again')), findsNothing);
      expect(find.byType(SalesReturnFormScreen), findsOneWidget);
    });

    testWidgets('not dispatched yet: the server sentence, nothing saved',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(const PostgrestException(
          message: 'This bill has not been dispatched yet. Dispatch it or edit '
              'the bill instead.',
          code: '23514',
          hint: 'RETURN_BEFORE_DISPATCH'));
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      await _slide(t, slide);
      expect(
          find.text('This bill has not been dispatched yet. Dispatch it or '
              'edit the bill instead. Nothing was saved.'),
          findsOneWidget);
      expect(find.textContaining('May have gone through'), findsNothing);
      expect(find.byKey(const ValueKey('refund-check-again')), findsNothing);
      expect(find.byType(SalesReturnFormScreen), findsOneWidget);
    });

    testWidgets('unclear: "may have gone through", re-read finds it, done',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(TimeoutException('slow'));
      await pump(t);
      await pickTwo(t);
      await t.tap(find.byKey(const ValueKey('settle-back')));
      await t.pumpAndSettle();
      await _slide(t, slide);
      expect(find.textContaining('May have gone through'), findsOneWidget);
      expect(find.textContaining('Not saved'), findsNothing);
      api.returnFound = {'id': api.returns.single['id'], 'total_amount': 860};
      api.refundFound = ClientRefund(
          id: 'RFD-x', amount: 860, method: 'CASH', date: _today());
      await t.tap(find.byKey(const ValueKey('refund-check-again')));
      await t.pumpAndSettle();
      expect(find.text('Return done, ₹860 paid back'), findsOneWidget);
      expect(api.returns, hasLength(1));
    });

    testWidgets('one id per opened form: a retry resends the same id',
        (t) async {
      api.limit = (v) => v ?? 0;
      api.returnOutcomes.add(TimeoutException('slow'));
      await pump(t);
      await pickTwo(t);
      await _slide(t, slide);
      expect(_slideOn(t, slide), isFalse);
      await t.tap(find.byKey(const ValueKey('refund-check-again')));
      await t.pumpAndSettle();
      expect(find.textContaining('Not recorded yet'), findsOneWidget);
      expect(_slideOn(t, slide), isTrue);
      await _slide(t, slide);
      expect(api.returns, hasLength(2));
      expect(api.returns[0]['id'], api.returns[1]['id']);
    });

    testWidgets('Phone 7: walk-in pays back the full value, by how it was paid',
        (t) async {
      await pump(t, invoice: _bill(clientId: null, method: 'UPI'));
      await pickTwo(t);
      expect(find.text('MONEY BACK'), findsOneWidget);
      expect(find.text('Goes back to the customer'), findsOneWidget);
      expect(_slideLabel(t, slide), 'Slide to return and pay ₹860');
      expect(api.limitReads, 0);
      api.refundFound = ClientRefund(
          id: 'RFD-x', amount: 860, method: 'UPI', date: _today());
      await _slide(t, slide);
      // The amount is never sent for a walk-in: the server pays the value.
      expect(api.returns.single['amount'], isNull);
      expect(api.returns.single['method'], 'UPI');
      expect(find.text('Return done, ₹860 paid back'), findsOneWidget);
    });

    testWidgets('walk-in offline: nothing sent, says why', (t) async {
      api.online = false;
      await pump(t, invoice: _bill(clientId: null));
      await pickTwo(t);
      await _slide(t, slide);
      expect(api.returns, isEmpty);
      expect(find.text(kWalkInNeedsInternet), findsOneWidget);
    });

    testWidgets('walk-in on a server without refunds: plain return is sent',
        (t) async {
      api.returnOutcomes
          .add(const PostgrestException(message: 'no', code: 'PGRST202'));
      await pump(t, invoice: _bill(clientId: null, method: 'UPI'));
      await pickTwo(t);
      await _slide(t, slide);
      expect(api.returns, hasLength(2));
      expect(api.returns[1]['method'], isNull);
      expect(find.text('Return processed. Stock restored.'), findsOneWidget);
    });
  });

  // ── Pay back credit (Phone 4) ────────────────────────────────────────────
  group('pay back credit', () {
    late _Api api;
    setUp(() => api = _Api());
    const slide = ValueKey('pay-back-slide');
    final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: -500);

    Future<void> pump(WidgetTester t, {List<String> roles = const ['OWNER']}) async {
      t.view.physicalSize = const Size(400, 1600);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          refundsApiProvider.overrideWithValue(api),
          tenantContextProvider.overrideWith((ref) async => _ctx(roles)),
          clientsProvider.overrideWith((ref) async => [client]),
          recentSalesProvider.overrideWith((ref) async => []),
          invoicesProvider.overrideWith((ref) async => []),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (c) => Center(
                child: TextButton(
                    onPressed: () => showPayBackSheet(c, client),
                    child: const Text('open')),
              ),
            ),
          ),
        ),
      ));
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
    }

    testWidgets('pays back with one id, then the done screen', (t) async {
      await pump(t);
      expect(find.text('Pay back credit'), findsOneWidget);
      expect(find.text('Test Client has ₹500 with you. Give back some or all of it.'),
          findsOneWidget);
      expect(find.text('Settled · ₹0'), findsOneWidget);
      expect(_slideLabel(t, slide), 'Slide to pay back ₹500');
      await _slide(t, slide);
      expect(api.credits.single['id'], startsWith('RFD-'));
      expect(api.credits.single['method'], 'CASH');
      expect(find.text('₹500 paid back to Test Client'), findsOneWidget);
    });

    testWidgets('over what is held: red line, slide off', (t) async {
      await pump(t);
      await t.enterText(find.byKey(const ValueKey('pay-back-amount')), '600');
      await t.pumpAndSettle();
      expect(find.text('Only ₹500 is held'), findsOneWidget);
      expect(_slideOn(t, slide), isFalse);
      expect(_slideLabel(t, slide), 'Lower the amount to go on');
      await t.enterText(find.byKey(const ValueKey('pay-back-amount')), '200');
      await t.pumpAndSettle();
      expect(find.text('Still in advance · ₹300'), findsOneWidget);
    });

    testWidgets('offline: says so, sends nothing', (t) async {
      api.online = false;
      await pump(t);
      expect(find.text(kPayBackNeedsInternet), findsOneWidget);
      expect(_slideOn(t, slide), isFalse);
      expect(api.limitReads, 0);
    });

    testWidgets('a login without the right is told plainly', (t) async {
      api.can = false;
      await pump(t, roles: ['STAFF']);
      expect(find.text(kRefundNotAllowed), findsOneWidget);
      expect(_slideOn(t, slide), isFalse);
    });

    testWidgets('refused over credit: the server sentence as the red line',
        (t) async {
      api.creditOutcomes.add(_refused(
          'Test Client holds only ₹300 now. Pay back at most that.',
          'REFUND_OVER_CREDIT'));
      await pump(t);
      await _slide(t, slide);
      expect(find.text('Test Client holds only ₹300 now. Pay back at most that.'),
          findsOneWidget);
    });

    testWidgets('unclear, then a retry: same id, a replay is done', (t) async {
      api.creditOutcomes.add(TimeoutException('slow'));
      api.creditOutcomes.add(<String, dynamic>{
        'duplicate': true,
        'amount': 500,
        'method': 'CASH',
        'credit_left': 0,
      });
      await pump(t);
      await _slide(t, slide);
      expect(find.textContaining('May have gone through'), findsOneWidget);
      // Off until the refund has been read by its id.
      expect(_slideOn(t, slide), isFalse);
      await t.tap(find.byKey(const ValueKey('refund-check-again')));
      await t.pumpAndSettle();
      expect(find.textContaining('Not paid back yet'), findsOneWidget);
      await _slide(t, slide);
      expect(api.credits, hasLength(2));
      expect(api.credits[0]['id'], api.credits[1]['id']);
      expect(find.text('₹500 paid back to Test Client'), findsOneWidget);
    });

    testWidgets('the client sheet offers it only when they hold credit',
        (t) async {
      await t.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => _ctx(['OWNER'])),
          recentSalesProvider.overrideWith((ref) async => []),
        ],
        child: MaterialApp(home: Scaffold(body: ClientDetailSheet(client: client))),
      ));
      await t.pumpAndSettle();
      expect(find.text('Pay back credit'), findsOneWidget);
      expect(find.text('Cash, UPI or bank · up to ₹500'), findsOneWidget);
      await t.pumpWidget(ProviderScope(
        overrides: [
          tenantContextProvider.overrideWith((ref) async => _ctx(['OWNER'])),
          recentSalesProvider.overrideWith((ref) async => []),
        ],
        child: MaterialApp(
            home: Scaffold(
                body: ClientDetailSheet(
                    client: Client(id: 'C2', name: 'Other', outstandingBalance: 300)))),
      ));
      await t.pumpAndSettle();
      expect(find.text('Pay back credit'), findsNothing);
    });
  });

  // ── the statement line and its sheet (Phone 5, Phone 9) ──────────────────
  group('statement', () {
    late _Api api;
    setUp(() {
      api = _Api()
        ..refunds = [
          ClientRefund(
              id: 'RFD-CRN-1',
              clientId: 'C1',
              returnId: 'CRN-1',
              amount: 860,
              method: 'CASH',
              date: _today()),
        ]
        ..clientReturnRows = [
          {
            'id': 'CRN-1',
            'sale_id': 'SAL-S1',
            'total_amount': 860,
            'date': _today(),
            'items': [
              {'quantity': 1},
              {'quantity': 2},
            ],
          },
        ];
    });

    Future<void> pump(WidgetTester t, List<String> roles,
        {List<Override> slip = const []}) async {
      t.view.physicalSize = const Size(400, 2000);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: 0);
      await t.pumpWidget(ProviderScope(
        overrides: [
          refundsApiProvider.overrideWithValue(api),
          syncServiceProvider.overrideWithValue(_FakeSync()),
          tenantContextProvider.overrideWith((ref) async => _ctx(roles)),
          clientsProvider.overrideWith((ref) async => [client]),
          invoicesProvider.overrideWith((ref) async => []),
          recentSalesProvider.overrideWith((ref) async => [
                Sale(
                    id: 'SAL-S1',
                    shopId: 'C1',
                    paymentMethod: 'CASH',
                    totalAmount: 2450,
                    paidAmount: 2450,
                    date: _today()),
              ]),
          clientPaymentsForClientProvider.overrideWith((ref, id) async => []),
          saleReceiptsForClientProvider.overrideWith((ref, id) async => []),
          productsProvider.overrideWith((ref) async => []),
          businessProfileProvider.overrideWith((ref) async => null),
          ...slip,
        ],
        child: MaterialApp(home: ClientStatementSheet(client: client)),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('the refund line, the return line and Paid back', (t) async {
      await pump(t, ['OWNER']);
      expect(find.text('Refund paid ₹860 · Cash'), findsOneWidget);
      expect(find.text('Sales return · #S1'), findsOneWidget);
      expect(find.textContaining('for #S1 return'), findsOneWidget);
      expect(find.text('Returned · 1 return'), findsOneWidget);
      expect(find.text('Paid back · 1 refund'), findsOneWidget);
    });

    testWidgets('a refund sorts after its return on the same day', (t) async {
      await pump(t, ['OWNER']);
      // Newest first on screen: the refund sits above the return.
      final refundY = t.getTopLeft(find.text('Refund paid ₹860 · Cash')).dy;
      final returnY = t.getTopLeft(find.text('Sales return · #S1')).dy;
      expect(refundY, lessThan(returnY));
    });

    testWidgets('the sheet prints and shares the slip by refund id', (t) async {
      final out = <(String, bool)>[];
      await pump(t, ['STAFF'], slip: [
        refundSlipRendererProvider
            .overrideWithValue((id) async => Uint8List.fromList([1, 2, 3])),
        refundSlipOutputProvider
            .overrideWithValue((bytes, id, share) async => out.add((id, share))),
      ]);
      await t.tap(find.byKey(const ValueKey('refund-row-RFD-CRN-1')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('refund-print-action')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('refund-share-action')));
      await t.pumpAndSettle();
      expect(out, [('RFD-CRN-1', false), ('RFD-CRN-1', true)]);
    });

    testWidgets('no slip page on the web yet: says so plainly', (t) async {
      await pump(t, ['OWNER'], slip: [
        refundSlipRendererProvider.overrideWithValue(
            (id) async => throw Exception('Embed page never signalled readiness')),
      ]);
      await t.tap(find.byKey(const ValueKey('refund-row-RFD-CRN-1')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('refund-print-action')));
      await t.pumpAndSettle();
      expect(find.text(kSlipFailed), findsOneWidget);
    });

    testWidgets('owner: the sheet has Delete refund; delete slides', (t) async {
      await pump(t, ['OWNER']);
      await t.tap(find.byKey(const ValueKey('refund-row-RFD-CRN-1')));
      await t.pumpAndSettle();
      expect(find.text('Delete refund'), findsOneWidget);
      expect(find.text(kRefundLocked), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('refund-delete-action')));
      await t.pumpAndSettle();
      expect(find.text('Delete this refund?'), findsOneWidget);
      expect(find.text('Stays. Stock is not touched.'), findsOneWidget);
      await _slide(t, const ValueKey('refund-delete-slide'));
      expect(api.deletes, ['RFD-CRN-1']);
    });

    testWidgets('owner: a refused delete shows the server sentence', (t) async {
      api.deleteOutcomes.add(_refused(
          'Only the owner can delete a refund.', 'REFUND_DELETE_OWNER_ONLY'));
      await pump(t, ['OWNER']);
      await t.tap(find.byKey(const ValueKey('refund-row-RFD-CRN-1')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('refund-delete-action')));
      await t.pumpAndSettle();
      await _slide(t, const ValueKey('refund-delete-slide'));
      expect(find.text('Only the owner can delete a refund.'), findsOneWidget);
    });

    testWidgets('staff: no delete, told to ask the owner', (t) async {
      await pump(t, ['STAFF']);
      await t.tap(find.byKey(const ValueKey('refund-row-RFD-CRN-1')));
      await t.pumpAndSettle();
      expect(find.text('Delete refund'), findsNothing);
      expect(find.text(kRefundOwnerOnly), findsOneWidget);
    });

    testWidgets('unreadable: says so, the rest of the statement stays',
        (t) async {
      api = _ThrowingApi();
      await pump(t, ['OWNER']);
      expect(find.byKey(const ValueKey('statement-moneyback-unread')),
          findsOneWidget);
      expect(find.text('Refund paid ₹860 · Cash'), findsNothing);
    });
  });

  // ── the returns list ─────────────────────────────────────────────────────
  testWidgets('a return row says what was paid back', (t) async {
    final api = _Api()
      ..refunds = [
        ClientRefund(
            id: 'RFD-CRN-1',
            returnId: 'CRN-1',
            amount: 860,
            method: 'UPI',
            date: _today()),
      ];
    await t.pumpWidget(ProviderScope(
      overrides: [
        refundsApiProvider.overrideWithValue(api),
        tenantContextProvider.overrideWith((ref) async => _ctx(['OWNER'])),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Column(children: [
            SalesReturnRow(
                ret: SalesReturn(
                    id: 'CRN-1',
                    tenantId: 'T1',
                    items: const [],
                    totalAmount: 860,
                    date: _today())),
            SalesReturnRow(
                ret: SalesReturn(
                    id: 'CRN-2',
                    tenantId: 'T1',
                    items: const [],
                    totalAmount: 100,
                    date: _today())),
          ]),
        ),
      ),
    ));
    await t.pumpAndSettle();
    expect(find.text('₹860 paid back by UPI'), findsOneWidget);
    expect(find.byKey(const ValueKey('return-paid-back-CRN-2')), findsNothing);
  });
}

class _ThrowingApi extends _Api {
  @override
  Future<List<ClientRefund>> clientRefunds(String t, String c) async =>
      throw TimeoutException('offline');
}
