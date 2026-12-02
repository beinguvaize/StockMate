// Edit and delete on the phone (boards P1-P5) and the "every collection is
// one receipt" parity (server 20270104):
//   * statement maths with receipt allocations, and the old-server fallback
//   * Day Book: a later collection is not counted on two days
//   * the bill menu and its held states; the delete-bill sheet's figures
//   * the unclear-result wording ("May have gone through ...")
//   * delete client: blocked while money is owed either way
//   * supplier payments: the group a delete removes, and the held credit note

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/design/bl_row_menu.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client_payment.dart';
import 'package:mobile_app/features/clients_suppliers/data/statement_credits.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_statement_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/delete_client_sheet.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/supplier_payments.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/bill_actions.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class _FakeSync extends Fake implements SyncService {}

class _FakeApi implements MoneyActionsApi {
  bool online = true;
  Map<String, dynamic>? sale;
  int returns = 0;
  Map<String, dynamic>? invoice;
  double? balance = 16000;
  Object? deleteFails;
  final deleted = <String>[];
  final clientDeletes = <String>[];

  @override
  Future<bool> isOnline() async => online;
  @override
  Future<Map<String, dynamic>?> saleRow(String t, String id) async => sale;
  @override
  Future<int> saleReturnCount(String t, String id) async => returns;
  @override
  Future<Map<String, dynamic>?> saleInvoice(String t, String id) async => invoice;
  @override
  Future<double?> clientBalance(String t, String id) async => balance;
  @override
  Future<void> deleteSale(String t, String id) async {
    deleted.add(id);
    if (deleteFails != null) throw deleteFails!;
  }

  @override
  Future<void> deleteClient(String t, String id) async {
    clientDeletes.add(id);
    if (deleteFails != null) throw deleteFails!;
  }

  @override
  Future<List<Map<String, dynamic>>> supplierPayments(String t, String s) async => [];
  @override
  Future<double> deleteSupplierPayment(String t, String id) async => 0;
  @override
  Future<String?> editSupplierPayment(String t, String id,
          {required double amount,
          required String method,
          required String date,
          required String? note,
          required String? referenceNo}) async =>
      id;
}

String _today() {
  final d = DateTime.now();
  return '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

void main() {
  // ── statement maths ───────────────────────────────────────────────────────
  group('receipts on bills', () {
    test('receipt_paid on the bill wins; else the receipts naming it', () {
      final m = receiptMoneyBySale(
        saleReceiptPaid: {'S1': 300, 'S2': 0},
        allocations: [
          [const ReceiptAllocation('S1', 100), const ReceiptAllocation('S2', 50)],
          null, // an old receipt
          [const ReceiptAllocation('S2', 25)],
        ],
      );
      expect(m['S1'], 300);
      expect(m['S2'], 75);
    });

    test('old server: no columns, nothing taken off', () {
      final m = receiptMoneyBySale(
          saleReceiptPaid: {'S1': 0}, allocations: [null, null]);
      expect(m, isEmpty);
      expect(ownPaid(500, m['S1'] ?? 0), 500);
    });

    test('own money never goes below zero', () {
      expect(ownPaid(200, 300), 0);
      expect(ownPaid(500, 300), 200);
    });

    test('a receipt names its bills; an old one says nothing', () {
      String name(String id) => 'Bill #$id';
      expect(
          receiptBillsLine(allocations: null, amount: 100, billName: name), isNull);
      expect(receiptBillsLine(allocations: const [], amount: 100, billName: name),
          'kept as advance');
      expect(
          receiptBillsLine(
              allocations: const [ReceiptAllocation('A', 60), ReceiptAllocation('B', 40)],
              amount: 100,
              billName: name),
          'on Bill #A, Bill #B');
      expect(
          receiptBillsLine(
              allocations: const [ReceiptAllocation('A', 60)],
              amount: 100,
              billName: name),
          'on Bill #A, rest as advance');
    });

    test('allocated_to parses from the server list, the cache and a string', () {
      expect(parseAllocations(null), isNull);
      expect(parseAllocations('[{"sale_id":"S1","amount":"12.5"}]')!.single.amount,
          12.5);
      expect(parseAllocations([
        {'sale_id': 'S1', 'amount': 10}
      ])!.single.saleId, 'S1');
      expect(parseAllocations([]), isEmpty);
    });
  });

  // ── Day Book ──────────────────────────────────────────────────────────────
  group('Day Book', () {
    test('sale money by mode from the cash book; OUT reduces it', () {
      final r = saleReceiptsByMode([
        {'amount': 400, 'mode': 'CASH'},
        {'amount': 100, 'mode': 'UPI'},
        {'amount': 50, 'mode': 'CASH', 'direction': 'OUT'},
        {'amount': 999, 'mode': 'WEIRD'},
      ]);
      expect(r.cash, 350);
      expect(r.bank, 100);
    });

    test('a later receipt is counted on its own day only', () {
      // 1 Dec: a 1,000 cash bill, 400 paid at the counter. 2 Dec: the client
      // pays 600; the server spreads the receipt onto the bill.
      final sale = {
        'id': 'S1',
        'totalAmount': 1000,
        'paymentMethod': 'CASH',
        'paymentStatus': 'PAID',
        'paidAmount': 1000,
        'receipt_paid': 600,
      };
      final day1 = offlineSaleTakings(sale); // the bill's own day
      const day2 = 600.0; // the receipt, from client_payments
      expect(day1, 400);
      expect(day1 + day2, 1000, reason: 'never 1,600');
    });

    test('old server (no receipt_paid): the bill counts in full, as before', () {
      expect(
          offlineSaleTakings(
              {'totalAmount': 1000, 'paymentMethod': 'CASH', 'paidAmount': 1000}),
          1000);
    });
  });

  // ── bill menu ─────────────────────────────────────────────────────────────
  group('bill menu', () {
    const bill = BillTarget(saleId: 'S1', name: 'SAL-1', clientId: 'C1');
    test('a bill: open, edit on the computer, delete', () {
      final a = billMenuActions(bill, online: true);
      expect(a.map((x) => x.label), ['Open bill', 'Edit bill', 'Delete bill']);
      expect(a[1].held, kEditOnComputer);
      expect(a[2].held, isNull);
      expect(a[2].danger, isTrue);
    });

    test('offline: delete says it needs the internet (never queued)', () {
      expect(billMenuActions(bill, online: false).last.held, kNeedsInternetDelete);
    });

    test('a bill still on this phone cannot be deleted yet', () {
      const w = BillTarget(saleId: 'S1', name: 'SAL-1', waiting: true);
      expect(billMenuActions(w, online: true).last.held, kWaitingHeld);
    });

    testWidgets('a GST invoice: edit and delete held with the plain reason',
        (t) async {
      const inv = BillTarget(
          saleId: 'S1', name: 'INV-2026-0142', isGstInvoice: true, hasIrn: true);
      final a = billMenuActions(inv, online: true);
      expect(a.map((x) => x.label),
          ['Open invoice', 'Edit invoice', 'Delete invoice']);
      expect(a[0].held, isNull);
      expect(a[1].held, startsWith(kGstHeld));
      expect(a[2].held, contains('IRN'));
      // One reason line for the two held lines.
      final entries = blRowMenuEntries(a);
      expect(entries.whereType<PopupMenuDivider>(), hasLength(1));
      expect(entries.length, 3 + 1 + 1);
    });

    test('purchases: both held, with why', () {
      final a = purchaseMenuActions();
      expect(a.every((x) => x.held != null), isTrue);
      expect(a.last.held, kPurchaseDeleteHeld);
    });
  });

  // ── delete-bill figures ───────────────────────────────────────────────────
  group('delete-bill preview', () {
    test('credit bill: the balance drops by the bill; cash book no change', () {
      final p = BillDeletePreview.fromServer(sale: {
        'totalAmount': 6000,
        'paymentMethod': 'CREDIT',
        'paidAmount': 2000, // receipts, not counter money
        'items': [
          {'quantity': 10},
          {'quantity': 4}
        ],
        'date': '2026-11-08',
      }, returns: 0, balance: 16000);
      expect(p.held, isNull);
      expect(p.ownMoney, 0);
      expect(p.owedAfter, 10000);
      expect(p.products, 2);
      expect(p.pieces, 14);
      expect(billDeleteBody(p, clientName: 'Anand Stores'),
          contains('credit bill is removed from Anand Stores'));
    });

    test('paid at the counter: balance unchanged, its money leaves the books', () {
      final p = BillDeletePreview.fromServer(sale: {
        'totalAmount': 1200,
        'paymentMethod': 'UPI',
        'paymentStatus': 'PAID',
        'paidAmount': 1200,
        'items': [
          {'quantity': 3}
        ],
      }, returns: 0, balance: 16000);
      expect(p.ownMoney, 1200);
      expect(p.owedAfter, 16000);
      expect(billDeleteBody(p, clientName: 'A'), contains('UPI received with it'));
    });

    test('receipt money on a cash bill goes back to the client (new server)', () {
      final p = BillDeletePreview.fromServer(sale: {
        'totalAmount': 1000,
        'paymentMethod': 'CASH',
        'paymentStatus': 'PAID',
        'paidAmount': 1000,
        'receipt_paid': 600,
      }, returns: 0, balance: 0);
      expect(p.ownMoney, 400);
      expect(p.receiptMoney, 600);
      // The 600 receipt becomes an advance.
      expect(p.owedAfter, -600);
    });

    test('a bill with a return, a GST invoice or already gone is held', () {
      expect(
          BillDeletePreview.fromServer(
                  sale: {'totalAmount': 1, 'paymentMethod': 'CASH'}, returns: 1)
              .held,
          kReturnHeld);
      expect(
          BillDeletePreview.fromServer(
              sale: {'totalAmount': 1, 'paymentMethod': 'CASH'},
              returns: 0,
              invoice: {'invoice_number': 'INV-1'}).held,
          kGstHeld);
      expect(
          BillDeletePreview.fromServer(sale: {'deleted_at': 'x'}, returns: 0).held,
          'This bill is already deleted.');
    });
  });

  // ── wording ───────────────────────────────────────────────────────────────
  group('failure wording', () {
    test('unclear: may have gone through; never "Not saved"', () {
      final t = writeFailureText(TimeoutException('slow'));
      expect(t, mayHaveGoneThrough());
      expect(t, startsWith('May have gone through. Check the statement'));
      expect(t.contains('Not saved'), isFalse);
      expect(isUnclearFailure(TimeoutException('slow')), isTrue);
    });

    test('refused: the server reason, without its machine marker', () {
      const e = PostgrestException(
          message: 'EDIT_SUPPLIER_PAYMENT_OVER_BILL: 900 is more than bill B owes',
          code: 'P0001');
      expect(writeFailureText(e), '900 is more than bill B owes');
      expect(isUnclearFailure(e), isFalse);
    });

    test('a plain sentence is shown as it is', () {
      expect(writeFailureText(kNeedsInternetDelete), kNeedsInternetDelete);
    });
  });

  // ── supplier payments ─────────────────────────────────────────────────────
  group('supplier payment group', () {
    final at = DateTime.utc(2026, 11, 1);
    SupplierPayment p(String id, double a, {DateTime? when}) => SupplierPayment(
        id: id, supplierId: 'S', amount: a, method: 'CASH', date: '2026-11-01',
        createdAt: when ?? at);

    test('slices and advance uses of one Pay go together', () {
      final all = [
        p('SUPP-A', 100),
        p('SUPP-A-1', 200),
        p('SUPP-A-APP1', 50),
        p('SUPP-A-1-APP1', 25),
        p('SUPP-B', 999, when: DateTime.utc(2026, 11, 2)),
        p('SUPP-A-2', 5, when: DateTime.utc(2026, 11, 3)), // a later row
      ];
      final g = supplierPaymentGroup(all[1], all).map((x) => x.id).toSet();
      expect(g, {'SUPP-A', 'SUPP-A-1', 'SUPP-A-APP1', 'SUPP-A-1-APP1'});
    });

    test('a lone payment is its own group', () {
      final all = [p('SUPP-X', 10), p('SUPP-Y', 20)];
      expect(supplierPaymentGroup(all[0], all).single.id, 'SUPP-X');
    });
  });

  group('delete client', () {
    test('owes or holds an advance: blocked; settled: allowed', () {
      expect(clientDeleteState(16000), ClientDeleteState.owes);
      expect(clientDeleteState(-500), ClientDeleteState.advance);
      expect(clientDeleteState(0.2), ClientDeleteState.settled);
    });
  });

  // ── widgets ───────────────────────────────────────────────────────────────
  group('statement', () {
    late _FakeApi api;
    setUp(() => api = _FakeApi());

    Future<void> pump(WidgetTester t,
        {required List<Sale> sales,
        List<ClientPayment> payments = const [],
        double owed = 0}) async {
      t.view.physicalSize = const Size(360, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final client = Client(id: 'C1', name: 'Anand Stores', outstandingBalance: owed);
      await t.pumpWidget(ProviderScope(
        overrides: [
          syncServiceProvider.overrideWithValue(_FakeSync()),
          moneyActionsProvider.overrideWithValue(api),
          waitingBillIdsProvider.overrideWith((ref) => Stream.value(<String>{})),
          tenantContextProvider.overrideWith((ref) async => _owner),
          clientsProvider.overrideWith((ref) async => [client]),
          invoicesProvider.overrideWith((ref) async => <Invoice>[]),
          recentSalesProvider.overrideWith((ref) async => sales),
          clientPaymentsForClientProvider.overrideWith((ref, id) async => payments),
          saleReceiptsForClientProvider.overrideWith((ref, id) async => []),
          productsProvider.overrideWith((ref) async => []),
          businessProfileProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(home: ClientStatementSheet(client: client)),
      ));
      await t.pumpAndSettle();
    }

    testWidgets('new server: the receipt is credited once and names the bill',
        (t) async {
      final today = _today();
      await pump(t,
          owed: 0,
          sales: [
            Sale(
                id: 'SAL-X1',
                shopId: 'C1',
                paymentMethod: 'CASH',
                paymentStatus: 'PAID',
                totalAmount: 1000,
                paidAmount: 1000,
                receiptPaid: 600,
                date: today),
          ],
          payments: [
            ClientPayment(
                id: 'P1',
                clientId: 'C1',
                tenantId: 'T1',
                date: today,
                amount: 600,
                paymentMethod: 'UPI',
                allocatedTo: const [ReceiptAllocation('SAL-X1', 600)]),
          ]);
      // The bill's own 400, and the receipt's 600: never 1,000 + 600.
      expect(find.text('− ${Money.inr(400)}'), findsOneWidget);
      expect(find.text('− ${Money.inr(600)}'), findsOneWidget);
      expect(find.textContaining('on Bill #X1'), findsOneWidget);
      expect(find.text('Received · 2 payments'), findsOneWidget);
    });

    testWidgets('old server: the bill credits its whole paid amount, as before',
        (t) async {
      final today = _today();
      await pump(t, sales: [
        Sale(
            id: 'SAL-X1',
            shopId: 'C1',
            paymentMethod: 'CASH',
            paymentStatus: 'PAID',
            totalAmount: 1000,
            paidAmount: 1000,
            date: today),
      ]);
      // The ledger row and the Received total.
      expect(find.text('− ${Money.inr(1000)}'), findsNWidgets(2));
      expect(find.text('Received · 1 payment'), findsOneWidget);
      expect(find.textContaining('· on '), findsNothing);
    });

    testWidgets('bill ⋮ → Delete bill: true figures, one delete_sale call',
        (t) async {
      final today = _today();
      api.sale = {
        'id': 'SAL-X2',
        'totalAmount': 6000,
        'paymentMethod': 'CREDIT',
        'paidAmount': 0,
        'items': [
          {'quantity': 10},
          {'quantity': 4}
        ],
        'date': today,
      };
      await pump(t, owed: 16000, sales: [
        Sale(
            id: 'SAL-X2',
            shopId: 'C1',
            paymentMethod: 'CREDIT',
            totalAmount: 6000,
            paidAmount: 0,
            date: today),
      ]);
      await t.tap(find.byKey(const ValueKey('bill-actions-SAL-X2-SALE')));
      await t.pumpAndSettle();
      expect(find.text('Open bill'), findsOneWidget);
      expect(find.text(kEditOnComputer), findsOneWidget);
      await t.tap(find.text('Delete bill'));
      await t.pumpAndSettle();
      expect(find.text('Delete bill SAL-X2?'), findsOneWidget);
      expect(find.text('2 products, 14 pieces'), findsOneWidget);
      expect(find.text('Anand owes after'), findsOneWidget);
      expect(
          find.textContaining('${Money.inr(10000)} now ${Money.inr(16000)}',
              findRichText: true),
          findsOneWidget);
      expect(find.text('No change'), findsOneWidget);
      await t.tap(find.widgetWithText(GestureDetector, 'Delete bill').last);
      await t.pumpAndSettle();
      expect(api.deleted, ['SAL-X2']);
      expect(find.text('Delete bill SAL-X2?'), findsNothing);
      expect(find.textContaining('Bill SAL-X2 deleted.'), findsOneWidget);
    });

    testWidgets('an unclear result keeps the sheet and says may have gone through',
        (t) async {
      final today = _today();
      api.sale = {'totalAmount': 500, 'paymentMethod': 'CREDIT', 'date': today};
      api.deleteFails = TimeoutException('slow');
      await pump(t, owed: 500, sales: [
        Sale(id: 'SAL-X3', shopId: 'C1', paymentMethod: 'CREDIT', totalAmount: 500, date: today),
      ]);
      await t.tap(find.byKey(const ValueKey('bill-actions-SAL-X3-SALE')));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete bill'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(GestureDetector, 'Delete bill').last);
      await t.pumpAndSettle();
      expect(find.text('Delete bill SAL-X3?'), findsOneWidget);
      expect(find.text(mayHaveGoneThrough()), findsOneWidget);
      expect(find.textContaining('Not saved'), findsNothing);
    });

    testWidgets('offline: Delete bill is held, nothing is sent', (t) async {
      final today = _today();
      api.online = false;
      await pump(t, sales: [
        Sale(id: 'SAL-X4', shopId: 'C1', paymentMethod: 'CREDIT', totalAmount: 500, date: today),
      ]);
      await t.tap(find.byKey(const ValueKey('bill-actions-SAL-X4-SALE')));
      await t.pumpAndSettle();
      expect(find.text(kNeedsInternetDelete), findsOneWidget);
      await t.tap(find.text('Delete bill'), warnIfMissed: false);
      await t.pumpAndSettle();
      expect(find.text('Delete bill SAL-X4?'), findsNothing);
      expect(api.deleted, isEmpty);
    });

    testWidgets('a bill with a return is held in the sheet', (t) async {
      final today = _today();
      api.sale = {'totalAmount': 500, 'paymentMethod': 'CREDIT'};
      api.returns = 1;
      await pump(t, sales: [
        Sale(id: 'SAL-X5', shopId: 'C1', paymentMethod: 'CREDIT', totalAmount: 500, date: today),
      ]);
      await t.tap(find.byKey(const ValueKey('bill-actions-SAL-X5-SALE')));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete bill'));
      await t.pumpAndSettle();
      expect(find.text(kReturnHeld), findsOneWidget);
      expect(find.widgetWithText(GestureDetector, 'Delete bill'), findsNothing);
      expect(api.deleted, isEmpty);
    });

    testWidgets('More → Delete client is blocked while they owe', (t) async {
      api.balance = 16000;
      await pump(t, owed: 16000, sales: const []);
      await t.tap(find.bySemanticsLabel('More'));
      await t.pumpAndSettle();
      expect(find.text('Share statement as PDF'), findsOneWidget);
      expect(find.text('Edit client'), findsOneWidget);
      await t.tap(find.text('Delete client'));
      await t.pumpAndSettle();
      expect(find.text('Anand Stores cannot be deleted yet'), findsOneWidget);
      expect(find.textContaining('They still owe you ${Money.inr(16000)}'),
          findsOneWidget);
      expect(api.clientDeletes, isEmpty);
    });

    testWidgets('More → Delete client, settled: one soft delete', (t) async {
      api.balance = 0;
      await pump(t, owed: 0, sales: const []);
      await t.tap(find.bySemanticsLabel('More'));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete client'));
      await t.pumpAndSettle();
      expect(find.text('Delete Anand Stores?'), findsOneWidget);
      await t.tap(find.widgetWithText(GestureDetector, 'Delete client').last);
      await t.pumpAndSettle();
      expect(api.clientDeletes, ['C1']);
    });

    testWidgets('a refused client delete shows the server reason', (t) async {
      api.balance = 0;
      api.deleteFails = const PostgrestException(
          message: 'CLIENT_HAS_BALANCE: This client still has money on their account',
          code: 'P0001');
      await pump(t, owed: 0, sales: const []);
      await t.tap(find.bySemanticsLabel('More'));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete client'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(GestureDetector, 'Delete client').last);
      await t.pumpAndSettle();
      expect(find.text('This client still has money on their account'),
          findsOneWidget);
      expect(find.text('Delete Anand Stores?'), findsOneWidget);
    });
  });
}
