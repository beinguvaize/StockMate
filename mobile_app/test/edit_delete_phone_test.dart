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
import 'package:mobile_app/core/utils/ids.dart' show ActionId;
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
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart'
    show BillPaymentRoute, billPaymentRoute, salePaymentKey;
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/purchases/presentation/purchase_actions.dart';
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
  List<Map<String, dynamic>> invoices = [];
  double? balance = 16000;
  bool hasDeletePurchase = true;
  List<Map<String, dynamic>> purchaseLines = [];
  int purchaseReturns = 0;
  ({int count, double sum}) laterPays = (count: 0, sum: 0.0);
  double owedSupplier = 0;
  final purchaseDeletes = <String>[];
  final settled = <(String, double, String)>[];
  final settleOpIds = <String>[];
  /// What successive delete_supplier_payment calls do: an error to throw, or
  /// a total to answer. Empty: answer 0.
  final supplierDeleteOutcomes = <Object>[];
  final supplierDeletes = <String>[];
  Object? deleteFails;
  bool purchaseNotFound = false;
  final deleted = <String>[];
  final clientDeletes = <String>[];

  @override
  Future<bool> isOnline() async => online;
  @override
  Future<Map<String, dynamic>?> saleRow(String t, String id) async => sale;
  @override
  Future<int> saleReturnCount(String t, String id) async => returns;
  @override
  Future<List<Map<String, dynamic>>> saleInvoices(String t, String id) async => invoices;
  @override
  Future<bool> deletePurchaseAvailable(String t) async => hasDeletePurchase;
  @override
  Future<List<Map<String, dynamic>>> purchaseBillLines(String t, String id) async =>
      purchaseLines;
  @override
  Future<int> purchaseReturnCount(String t, List<String> ids) async => purchaseReturns;
  @override
  Future<({int count, double sum})> purchaseLaterPayments(String t, List<String> ids) async =>
      laterPays;
  @override
  Future<double> supplierOwed(String t, String s) async => owedSupplier;
  @override
  Future<Map<String, dynamic>> deletePurchase(String t, String id) async {
    purchaseDeletes.add(id);
    if (deleteFails != null) throw deleteFails!;
    if (purchaseNotFound) {
      return {'bill_id': null, 'deleted_lines': 0, 'already_deleted': false, 'not_found': true};
    }
    return {'bill_id': id, 'deleted_lines': purchaseLines.length, 'already_deleted': false};
  }

  @override
  Future<Map<String, dynamic>?> settleSalePayment(String t, String saleId,
      {required double amount,
      required String method,
      required String date,
      required String opId}) async {
    settled.add((saleId, amount, method));
    settleOpIds.add(opId);
    return {'sale_id': saleId};
  }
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
  Future<double> deleteSupplierPayment(String t, String id) async {
    supplierDeletes.add(id);
    if (supplierDeleteOutcomes.isEmpty) return 0;
    final o = supplierDeleteOutcomes.removeAt(0);
    if (o is num) return o.toDouble();
    throw o;
  }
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

    test('purchases: edit on the computer, delete is real (held offline)', () {
      final a = purchaseMenuActions(showOpen: true, online: true);
      expect(a.map((x) => x.label), ['Open purchase', 'Edit purchase', 'Delete purchase']);
      expect(a[1].held, kPurchaseEditHeld);
      expect(a[2].held, isNull);
      expect(purchaseMenuActions(online: false).last.held, kNeedsInternetPurchase);
    });

    test('the server GST rule: the automatic INV-<sale> invoice is not one', () {
      expect(isGstTaxInvoice(saleId: 'S1', invoiceId: 'INV-S1'), isFalse);
      expect(isGstTaxInvoice(saleId: 'S1', invoiceId: null), isFalse);
      expect(isGstTaxInvoice(saleId: 'S1', invoiceId: 'INV-2026-0142-x'), isTrue);
      const credit = BillTarget(saleId: 'S1', name: 'INV-0012');
      expect(billMenuActions(credit, online: true).last.held, isNull);
    });

    test('an IRN done or in progress holds delete; failed does not', () {
      expect(irnBlocks(null, 'PENDING'), isTrue);
      expect(irnBlocks('abc', null), isTrue);
      expect(irnBlocks(null, 'FAILED'), isFalse);
      const b = BillTarget(saleId: 'S1', name: 'SAL-1', hasIrn: true);
      final a = billMenuActions(b, online: true);
      expect(a.last.label, 'Delete bill');
      expect(a.last.held, kIrnHeld);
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
              sale: {'id': 'S1', 'totalAmount': 1, 'paymentMethod': 'CASH'},
              returns: 0,
              invoices: [
                {'id': 'INV-2026-77', 'invoice_number': 'INV-2026-77'}
              ]).held,
          kGstHeld);
      // The automatic invoice of a credit bill is not held.
      expect(
          BillDeletePreview.fromServer(
              sale: {'id': 'S1', 'totalAmount': 1, 'paymentMethod': 'CREDIT'},
              returns: 0,
              invoices: [
                {'id': 'INV-S1', 'invoice_number': 'INV-0012'}
              ]).held,
          isNull);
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

  // ── follow-up: purchases, server refusals, bill payments ──────────────────
  group('purchase delete preview', () {
    test('credit bill: what you owe goes down by what it still adds', () {
      final p = PurchaseDeletePreview.fromServer(lines: [
        {'id': 'P1', 'total_amount': 1000, 'paid_amount': 200, 'payment_type': 'CREDIT', 'quantity': 10, 'date': '2026-11-20'},
        {'id': 'P2', 'total_amount': 500, 'paid_amount': 0, 'payment_type': 'CREDIT', 'quantity': 5},
      ], returns: 0, laterPayments: (count: 0, sum: 0.0), owedNow: 3000);
      expect(p.held, isNull);
      expect(p.total, 1500);
      expect(p.owedOnBill, 1300);
      expect(p.owedAfter, 1700);
      expect(p.paidWithBill, 200); // its own -PAY money
      expect(p.pieces, 15);
      expect(purchaseDeleteBody(p, supplierName: 'Ravi Traders'),
          contains('What you owe Ravi Traders goes down by'));
    });

    test('cash bill: owed unchanged, its cash comes back', () {
      final p = PurchaseDeletePreview.fromServer(lines: [
        {'id': 'P1', 'total_amount': 800, 'paid_amount': 0, 'payment_type': 'CASH', 'quantity': 4},
      ], returns: 0, laterPayments: (count: 0, sum: 0.0), owedNow: 100);
      expect(p.owedAfter, 100);
      expect(p.paidWithBill, 800);
    });

    test('a return or later payments: held, in the server\'s words', () {
      final line = [{'id': 'P1', 'total_amount': 1, 'payment_type': 'CREDIT'}];
      expect(
          PurchaseDeletePreview.fromServer(
                  lines: line, returns: 1, laterPayments: (count: 0, sum: 0.0))
              .held,
          kPurchaseReturnHeld);
      expect(
          PurchaseDeletePreview.fromServer(
                  lines: line, returns: 0, laterPayments: (count: 2, sum: 900.0))
              .held,
          startsWith('2 payments of'));
      expect(
          PurchaseDeletePreview.fromServer(
                  lines: [{'id': 'P1', 'deleted_at': 'x'}],
                  returns: 0,
                  laterPayments: (count: 0, sum: 0.0))
              .held,
          'This purchase is already deleted.');
    });
  });

  group('record payment on a bill', () {
    test('a client credit bill: a receipt; any other bill: the server', () {
      expect(billPaymentRoute({'paymentMethod': 'CREDIT', 'shopId': 'C1'}),
          BillPaymentRoute.clientReceipt);
      expect(billPaymentRoute({'paymentMethod': 'CASH', 'shopId': 'C1'}),
          BillPaymentRoute.server);
      expect(billPaymentRoute({'paymentMethod': 'CREDIT'}), BillPaymentRoute.server);
      expect(billPaymentRoute(null), BillPaymentRoute.legacyInvoice);
    });

    test('one op id per payment: same bill, amount and method keep it', () {
      final ids = ActionId('CP');
      final first = ids.forAction(salePaymentKey('S1', 500, 'CASH'));
      // Pressed again after an unclear failure: the same payment, same id.
      expect(ids.forAction(salePaymentKey('S1', 500, 'CASH')), first);
      // A different amount or method is a different payment.
      expect(ids.forAction(salePaymentKey('S1', 400, 'CASH')), isNot(first));
      final second = ids.current;
      expect(ids.forAction(salePaymentKey('S1', 400, 'UPI')), isNot(second));
      // Confirmed: the next payment of the same amount is a new one.
      final third = ids.current;
      ids.done();
      expect(ids.forAction(salePaymentKey('S1', 400, 'UPI')), isNot(third));
    });

    test('the op id reaches settle_sale_payment', () async {
      final api = _FakeApi();
      await api.settleSalePayment('T', 'S1',
          amount: 500, method: 'CASH', date: '2026-12-06', opId: 'CP-abc');
      expect(api.settleOpIds, ['CP-abc']);
    });

    test('an unclear result says check this bill, never resent', () {
      expect(writeFailureText(TimeoutException('x'), where: 'this bill'),
          'May have gone through. Check this bill before trying again.');
    });
  });

  group('refusal codes', () {
    test('the code comes from HINT; the message is shown as is', () {
      const e = PostgrestException(
          message: 'This client still owes you 16,000.00. Collect it first.',
          code: 'P0001',
          hint: 'CLIENT_OWES');
      expect(refusalCode(e), 'CLIENT_OWES');
      expect(writeFailureText(e), e.message);
      expect(refusalCode(TimeoutException('x')), isNull);
    });
  });

  group('sheets', () {
    late _FakeApi api;
    setUp(() => api = _FakeApi());

    Future<void> open(WidgetTester t, Future<void> Function(BuildContext, WidgetRef) go) async {
      t.view.physicalSize = const Size(360, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          moneyActionsProvider.overrideWithValue(api),
          tenantContextProvider.overrideWith((ref) async => _owner),
          suppliersProvider.overrideWith((ref) async => []),
          supplierOutstandingProvider.overrideWith((ref) async => null),
          supplierAgingProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: TextButton(
                    onPressed: () => go(context, ref), child: const Text('go')),
              ),
            ),
          ),
        ),
      ));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
    }

    const po = PurchaseTarget(id: 'PUR-1', name: 'PO-PUR1', supplierName: 'Ravi Traders');

    testWidgets('purchase: figures from the server, one delete_purchase call', (t) async {
      api.purchaseLines = [
        {'id': 'PUR-1', 'supplier_id': 'S1', 'total_amount': 1000, 'paid_amount': 0,
         'payment_type': 'CREDIT', 'quantity': 10, 'date': '2026-11-20'},
      ];
      api.owedSupplier = 3000;
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      expect(find.text('Delete purchase PO-PUR1?'), findsOneWidget);
      expect(find.text('1 product, 10 pieces'), findsOneWidget);
      expect(find.text('You owe Ravi after'), findsOneWidget);
      expect(find.textContaining('${Money.inr(2000)} now ${Money.inr(3000)}',
          findRichText: true), findsOneWidget);
      await t.tap(find.widgetWithText(GestureDetector, 'Delete purchase').last);
      await t.pumpAndSettle();
      expect(api.purchaseDeletes, ['PUR-1']);
      expect(find.text('Delete purchase PO-PUR1?'), findsNothing);
    });

    testWidgets('purchase: not_found from the server is never "deleted"', (t) async {
      api.purchaseLines = [
        {'id': 'PUR-1', 'total_amount': 100, 'payment_type': 'CASH', 'quantity': 1},
      ];
      api.purchaseNotFound = true;
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await t.tap(find.widgetWithText(GestureDetector, 'Delete purchase').last);
      await t.pumpAndSettle();
      expect(find.text(kPurchaseNotOnServer), findsOneWidget);
      expect(find.textContaining('PO-PUR1 deleted'), findsNothing);
    });

    testWidgets('purchase: old server keeps it held, nothing sent', (t) async {
      api.hasDeletePurchase = false;
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      expect(find.text(kPurchaseDeleteOldServer), findsOneWidget);
      expect(api.purchaseDeletes, isEmpty);
    });

    testWidgets('purchase: a server refusal is shown as is', (t) async {
      api.purchaseLines = [
        {'id': 'PUR-1', 'total_amount': 100, 'payment_type': 'CASH', 'quantity': 1},
      ];
      api.deleteFails = const PostgrestException(
          message: 'Rice: 4 of the 10 on this bill are already sold or used, so the bill cannot be deleted.',
          code: 'P0001',
          hint: 'PURCHASE_GOODS_USED');
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await t.tap(find.widgetWithText(GestureDetector, 'Delete purchase').last);
      await t.pumpAndSettle();
      expect(find.textContaining('4 of the 10 on this bill are already sold'), findsOneWidget);
      expect(find.text('Purchase PO-PUR1 cannot be deleted here'), findsOneWidget);
    });

    testWidgets('bill: the server refusal (BILL_HAS_IRN) becomes the held state', (t) async {
      api.sale = {'id': 'S9', 'totalAmount': 500, 'paymentMethod': 'CASH',
                  'paymentStatus': 'PAID', 'paidAmount': 500};
      api.deleteFails = const PostgrestException(
          message: 'Invoice INV-0003 has an e-invoice number (IRN), so the bill cannot be deleted here.',
          code: 'P0001',
          hint: 'BILL_HAS_IRN');
      await open(t, (c, r) => confirmDeleteBill(c, r,
          const BillTarget(saleId: 'S9', name: 'SAL-S9')));
      await t.tap(find.widgetWithText(GestureDetector, 'Delete bill').last);
      await t.pumpAndSettle();
      expect(find.textContaining('has an e-invoice number (IRN)'), findsOneWidget);
      expect(find.text('Bill SAL-S9 cannot be deleted here'), findsOneWidget);
    });

    testWidgets('client: the server CLIENT_HAS_ADVANCE sentence is shown', (t) async {
      api.balance = 0; // the phone's pre-check passes; the server knows better
      api.deleteFails = const PostgrestException(
          message: 'This client has 500.00 paid in advance. Use it on a bill or pay it back, then delete.',
          code: 'P0001',
          hint: 'CLIENT_HAS_ADVANCE');
      await open(t, (c, r) => confirmDeleteClient(c, r,
          client: Client(id: 'C1', name: 'Anand Stores')));
      await t.tap(find.widgetWithText(GestureDetector, 'Delete client').last);
      await t.pumpAndSettle();
      expect(find.textContaining('has 500.00 paid in advance'), findsOneWidget);
    });

    const sp = SupplierPayment(
        id: 'SP-1', supplierId: 'S1', amount: 900, method: 'CASH', date: '2026-12-01');
    const goneAlready = PostgrestException(
        message: 'Payment SP-1 not found, or already deleted', code: 'P0001');

    testWidgets('supplier payment: unclear, then "already deleted" = it landed',
        (t) async {
      api.supplierDeleteOutcomes.addAll([TimeoutException('slow'), goneAlready]);
      await open(t, (c, r) => confirmDeleteSupplierPayment(c, sp, const [sp]));
      await t.tap(find.widgetWithText(GestureDetector, 'Delete payment').last);
      await t.pumpAndSettle();
      expect(find.textContaining('May have gone through'), findsOneWidget);
      await t.tap(find.widgetWithText(GestureDetector, 'Delete payment').last);
      await t.pumpAndSettle();
      expect(find.text('Delete this payment?'), findsNothing);
      expect(find.text('Payment deleted.'), findsOneWidget);
      expect(api.supplierDeletes, ['SP-1', 'SP-1']);
    });

    testWidgets('supplier payment: "already deleted" on a first try is shown',
        (t) async {
      api.supplierDeleteOutcomes.add(goneAlready);
      await open(t, (c, r) => confirmDeleteSupplierPayment(c, sp, const [sp]));
      await t.tap(find.widgetWithText(GestureDetector, 'Delete payment').last);
      await t.pumpAndSettle();
      expect(find.text('Delete this payment?'), findsOneWidget);
      expect(find.textContaining('not found, or already deleted'), findsOneWidget);
    });
  });
}
