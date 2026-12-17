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
import 'package:mobile_app/core/design/bl_widgets.dart' show BlSlide, showBlSheet;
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
import 'package:mobile_app/features/purchases/presentation/purchase_detail_screen.dart'
    show statusMoveActions;
import 'package:mobile_app/features/returns/presentation/providers/returns_provider.dart';
import 'package:mobile_app/features/returns/presentation/purchase_return_form_screen.dart';
import 'package:mobile_app/features/returns/presentation/sales_returns_tab.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/bill_actions.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';
import 'package:mobile_app/features/sales/presentation/sales_screen.dart'
    show SalesHoldHint, kSalesHoldHintSeen;
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class _FakeSync extends Fake implements SyncService {
  // The bill is on the server (nothing queued at once): the delete sheet's
  // guard lets it through. The queued case: bill_guard_at_once_test.
  @override
  Future<void> ensureSaleOnServer(String saleId,
      {Duration wait = SyncService.kBillSendWait}) async {}
}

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
  Future<int> purchaseReturnCount(String t, List<String> ids) async =>
      ids.length == 1 && lineReturns.containsKey(ids.single)
          ? lineReturns[ids.single]!
          : purchaseReturns;
  @override
  Future<({int count, double sum})> purchaseLaterPayments(String t, List<String> ids) async =>
      ids.length == 1 && linePays.containsKey(ids.single)
          ? linePays[ids.single]!
          : laterPays;
  @override
  Future<double> supplierOwed(String t, String s) async => owedSupplier;
  final purchaseWhole = <bool>[];
  Map<String, String> names = {};
  /// Returns / later payments for one line, by line id (the one-line check).
  Map<String, int> lineReturns = {};
  Map<String, ({int count, double sum})> linePays = {};
  ({int count, String? last}) kept = (count: 0, last: null);

  @override
  Future<Map<String, String>> productNames(String t, List<String> ids) async => names;
  @override
  Future<({int count, String? last})> clientBillsKept(String t, String c) async => kept;
  @override
  Future<Map<String, dynamic>> deletePurchase(String t, String id,
      {bool wholeBill = true}) async {
    purchaseDeletes.add(id);
    purchaseWhole.add(wholeBill);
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
  final supplierEdits = <Map<String, Object?>>[];
  @override
  Future<String?> editSupplierPayment(String t, String id,
      {required double amount,
      required String method,
      required String date,
      required String? note,
      required String? referenceNo}) async {
    supplierEdits.add({
      'id': id,
      'amount': amount,
      'method': method,
      'note': note,
      'reference': referenceNo,
    });
    return id;
  }
}

/// Drags a "Slide to ..." knob all the way: the final step of a delete.
Future<void> _slide(WidgetTester t, String label) async {
  await t.drag(find.byWidgetPredicate((w) => w is BlSlide && w.label == label),
      const Offset(400, 0));
  await t.pumpAndSettle();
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

    test('a reversed collection (20270230) is money out, not netted into sales', () {
      final r = saleReceiptsByMode([
        {'amount': 200, 'mode': 'CASH', 'direction': 'IN', 'note': 'POS sale'},
        {'amount': 600, 'mode': 'CASH', 'direction': 'OUT', 'note': 'Collection reversed'},
        {'amount': 50, 'mode': 'UPI', 'direction': 'OUT', 'note': 'Collection reversed'},
      ]);
      expect([r.cash, r.bank, r.cashReversed, r.bankReversed], [200, 0, 600, 50]);
      expect(isCollectionReversal({'direction': 'IN', 'note': 'Collection reversed'}), isFalse);
      expect(isCollectionReversal({'direction': 'OUT', 'note': 'Sale edit'}), isFalse);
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
      await _slide(t, 'Slide to delete bill');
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
      await _slide(t, 'Slide to delete bill');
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
      expect(find.text('It has a return'), findsOneWidget);
      // Board 13: the next step beside Close, and no slide to delete.
      expect(find.text('Open Returns'), findsOneWidget);
      expect(find.byType(BlSlide), findsNothing);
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
      expect(find.text('Delete Anand Stores?'), findsOneWidget);
      expect(find.textContaining('They still owe you ${Money.inr(16000)}'),
          findsOneWidget);
      expect(find.text('Collect payment'), findsWidgets);
      expect(find.byType(BlSlide), findsNothing);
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
      await _slide(t, 'Slide to delete client');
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
      await _slide(t, 'Slide to delete client');
      expect(find.text('This client still has money on their account'),
          findsOneWidget);
      expect(find.text('Delete Anand Stores?'), findsOneWidget);
    });
  });

  // ── follow-up: purchases, server refusals, bill payments ──────────────────
  group('purchase order menu', () {
    test('received: no Mark pending / Mark ordered, Delete stays last', () {
      expect(statusMoveActions('RECEIVED'), isEmpty);
      expect(statusMoveActions('COMPLETED'), isEmpty);
      final a = purchaseMenuActions(extra: statusMoveActions('RECEIVED'));
      expect(a.map((x) => x.label), ['Edit purchase', 'Delete purchase']);
      expect(a.last.danger, isTrue);
    });

    test('not yet received: the moves stay, never to the status it has', () {
      expect(statusMoveActions('ORDERED').map((x) => x.label), ['Mark pending']);
      expect(statusMoveActions('PENDING').map((x) => x.label), ['Mark ordered']);
      final a = purchaseMenuActions(extra: statusMoveActions('ORDERED'));
      expect(a.map((x) => x.label), ['Edit purchase', 'Mark pending', 'Delete purchase']);
      final entries = blRowMenuEntries(a);
      expect(entries.whereType<PopupMenuDivider>(), hasLength(1));
      expect(entries[entries.length - 2], isA<PopupMenuDivider>());
    });
  });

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
          syncServiceProvider.overrideWithValue(_FakeSync()),
          moneyActionsProvider.overrideWithValue(api),
          tenantContextProvider.overrideWith((ref) async => _owner),
          suppliersProvider.overrideWith((ref) async => []),
          supplierOutstandingProvider.overrideWith((ref) async => null),
          supplierAgingProvider.overrideWith((ref) async => null),
          productsProvider.overrideWith((ref) async => []),
          salesReturnsProvider.overrideWith((ref, id) async => []),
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
      await _slide(t, 'Slide to delete purchase');
      expect(api.purchaseDeletes, ['PUR-1']);
      expect(find.text('Delete purchase PO-PUR1?'), findsNothing);
    });

    testWidgets('purchase: not_found from the server is never "deleted"', (t) async {
      api.purchaseLines = [
        {'id': 'PUR-1', 'total_amount': 100, 'payment_type': 'CASH', 'quantity': 1},
      ];
      api.purchaseNotFound = true;
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await _slide(t, 'Slide to delete purchase');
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
      await _slide(t, 'Slide to delete purchase');
      expect(find.textContaining('4 of the 10 on this bill are already sold'), findsOneWidget);
      expect(find.text('Purchase PO-PUR1 cannot be deleted'), findsOneWidget);
      expect(find.text('Some of these goods are already sold'), findsOneWidget);
      expect(find.text('Make a purchase return'), findsOneWidget);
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
      await _slide(t, 'Slide to delete bill');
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
      await _slide(t, 'Slide to delete client');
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
      await _slide(t, 'Slide to delete payment');
      expect(find.textContaining('May have gone through'), findsOneWidget);
      await _slide(t, 'Slide to delete payment');
      expect(find.text('Delete this payment?'), findsNothing);
      expect(find.text('Payment deleted.'), findsOneWidget);
      expect(api.supplierDeletes, ['SP-1', 'SP-1']);
    });

    testWidgets('supplier payment: "already deleted" on a first try is shown',
        (t) async {
      api.supplierDeleteOutcomes.add(goneAlready);
      await open(t, (c, r) => confirmDeleteSupplierPayment(c, sp, const [sp]));
      await _slide(t, 'Slide to delete payment');
      expect(find.text('Delete this payment?'), findsOneWidget);
      expect(find.textContaining('not found, or already deleted'), findsOneWidget);
    });

    // ── board 06/07: whole bill or one line ─────────────────────────────────
    final twoLines = [
      {'id': 'PUR-1', 'supplier_id': 'S1', 'total_amount': 5040, 'paid_amount': 0,
       'payment_type': 'CREDIT', 'quantity': 24, 'linked_product_id': 'PR1',
       'date': '2026-11-18'},
      {'id': 'PUR-2', 'supplier_id': 'S1', 'total_amount': 5920, 'paid_amount': 0,
       'payment_type': 'CREDIT', 'quantity': 40, 'linked_product_id': 'PR2',
       'date': '2026-11-18'},
    ];

    testWidgets('purchase, two lines: one line only sends that line, not the bill',
        (t) async {
      api.purchaseLines = twoLines;
      api.names = {'PR1': 'Rice 5 kg', 'PR2': 'Soap 4 pack'};
      api.owedSupplier = 10960;
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      expect(find.text('Delete from PO-PUR1'), findsOneWidget);
      expect(find.text('The whole bill'), findsOneWidget);
      // Nothing picked yet: nothing to continue with.
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(find.text('Delete from PO-PUR1'), findsOneWidget);
      await t.tap(find.text('One line only'));
      await t.pumpAndSettle();
      await t.tap(find.text('Soap 4 pack'));
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(find.text('Delete Soap 4 pack from PO-PUR1?'), findsOneWidget);
      expect(find.textContaining('This line of ${Money.inr(5920)} is removed'),
          findsOneWidget);
      expect(find.textContaining('Its 40 pieces come back out of stock.'),
          findsOneWidget);
      expect(find.text('1 product, 40 pieces'), findsOneWidget);
      expect(find.textContaining('${Money.inr(5040)} now ${Money.inr(10960)}',
          findRichText: true), findsOneWidget);
      await _slide(t, 'Slide to delete line');
      expect(api.purchaseDeletes, ['PUR-2']);
      expect(api.purchaseWhole, [false]);
      expect(find.text('The line was deleted from PO-PUR1. Its stock came back out.'),
          findsOneWidget);
    });

    testWidgets('purchase, two lines: the whole bill is one call with p_whole_bill',
        (t) async {
      api.purchaseLines = twoLines;
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await t.tap(find.text('The whole bill'));
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(find.text('Delete purchase PO-PUR1?'), findsOneWidget);
      expect(find.text('2 products, 64 pieces'), findsOneWidget);
      await _slide(t, 'Slide to delete purchase');
      expect(api.purchaseDeletes, ['PUR-1']);
      expect(api.purchaseWhole, [true]);
    });

    testWidgets("a payment on one line holds that line only (the web's rule)",
        (t) async {
      api.purchaseLines = twoLines;
      api.names = {'PR1': 'Rice 5 kg', 'PR2': 'Soap 4 pack'};
      api.laterPays = (count: 1, sum: 500.0); // the bill as a whole
      api.linePays = {'PUR-1': (count: 0, sum: 0.0), 'PUR-2': (count: 1, sum: 500.0)};
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await t.tap(find.text('One line only'));
      await t.pumpAndSettle();
      await t.tap(find.text('Soap 4 pack'));
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(find.text('This line cannot be deleted'), findsOneWidget);
      expect(find.text('A payment is recorded against it'), findsOneWidget);
      expect(find.byType(BlSlide), findsNothing);
      expect(api.purchaseDeletes, isEmpty);
    });

    testWidgets('the other line, with no payment of its own, can go', (t) async {
      api.purchaseLines = twoLines;
      api.names = {'PR1': 'Rice 5 kg', 'PR2': 'Soap 4 pack'};
      api.laterPays = (count: 1, sum: 500.0);
      api.linePays = {'PUR-1': (count: 0, sum: 0.0), 'PUR-2': (count: 1, sum: 500.0)};
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      // The whole bill is held by the payment on line 2.
      await t.tap(find.text('The whole bill'));
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      expect(find.text('Purchase PO-PUR1 cannot be deleted'), findsOneWidget);
      expect(find.byType(BlSlide), findsNothing);
    });

    testWidgets('a line refused by the server: its reason, a return as next step',
        (t) async {
      api.purchaseLines = twoLines;
      api.names = {'PR1': 'Rice 5 kg', 'PR2': 'Soap 4 pack'};
      api.deleteFails = const PostgrestException(
          message: 'PURCHASE_GOODS_USED: Rice 5 kg: 6 of the 24 on this bill are already sold or used.',
          code: 'P0001',
          hint: 'PURCHASE_GOODS_USED');
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await t.tap(find.text('One line only'));
      await t.pumpAndSettle();
      await t.tap(find.text('Rice 5 kg'));
      await t.pumpAndSettle();
      await t.tap(find.text('Continue'));
      await t.pumpAndSettle();
      await _slide(t, 'Slide to delete line');
      expect(api.purchaseWhole, [false]);
      expect(find.text('Rice 5 kg: 6 of the 24 on this bill are already sold or used.'),
          findsOneWidget);
      expect(find.text('Some of these goods are already sold'), findsOneWidget);
      await t.tap(find.text('Make a purchase return'));
      await t.pumpAndSettle();
      expect(find.byType(PurchaseReturnFormScreen), findsOneWidget);
    });

    testWidgets('a slide that is not dragged far enough deletes nothing',
        (t) async {
      api.purchaseLines = [
        {'id': 'PUR-1', 'total_amount': 100, 'payment_type': 'CASH', 'quantity': 1},
      ];
      await open(t, (c, r) => confirmDeletePurchase(c, r, po));
      await t.drag(find.widgetWithText(BlSlide, 'Slide to delete purchase'),
          const Offset(60, 0));
      await t.pumpAndSettle();
      expect(api.purchaseDeletes, isEmpty);
      expect(find.text('Delete purchase PO-PUR1?'), findsOneWidget);
    });

    testWidgets('bill with a return: Open Returns goes to the returns list',
        (t) async {
      api.sale = {'id': 'S7', 'totalAmount': 500, 'paymentMethod': 'CREDIT'};
      api.returns = 1;
      await open(t, (c, r) => confirmDeleteBill(c, r,
          const BillTarget(saleId: 'S7', name: 'SAL-S7')));
      expect(find.text('Bill SAL-S7 cannot be deleted here'), findsOneWidget);
      expect(find.text('It has a return'), findsOneWidget);
      await t.tap(find.text('Open Returns'));
      await t.pumpAndSettle();
      expect(find.byType(SalesReturnsTab), findsOneWidget);
      expect(api.deleted, isEmpty);
    });

    testWidgets('bill refused by the server: no next step it cannot take',
        (t) async {
      api.sale = {'id': 'S8', 'totalAmount': 500, 'paymentMethod': 'CASH',
                  'paymentStatus': 'PAID', 'paidAmount': 500};
      api.deleteFails = const PostgrestException(
          message: 'Invoice INV-0003 is a GST invoice, so it keeps its number.',
          code: 'P0001',
          hint: 'BILL_IS_GST_INVOICE');
      await open(t, (c, r) => confirmDeleteBill(c, r,
          const BillTarget(saleId: 'S8', name: 'SAL-S8')));
      await _slide(t, 'Slide to delete bill');
      expect(find.text('It is a GST invoice'), findsOneWidget);
      expect(find.text('Open Returns'), findsNothing);
      expect(find.text('Close'), findsOneWidget);
    });

    testWidgets('client, settled: what stays, then one slide deletes', (t) async {
      api.balance = 0;
      api.kept = (count: 42, last: '2026-11-02');
      await open(t, (c, r) => confirmDeleteClient(c, r,
          client: Client(id: 'C1', name: 'Anand Stores')));
      expect(find.text('Settled, ${Money.inr(0)}'), findsOneWidget);
      expect(find.text('42 bills, last 2 Nov'), findsOneWidget);
      expect(find.text('To bring them back, add the client again.'), findsOneWidget);
      await _slide(t, 'Slide to delete client');
      expect(api.clientDeletes, ['C1']);
    });

    // ── board 02: edit a supplier payment ───────────────────────────────────
    testWidgets('edit supplier payment: Was is the whole payment; slide saves it',
        (t) async {
      // Reduced motion: the amber knob does not nudge, and a tap confirms.
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final parts = [
        SupplierPayment(id: 'SUPP-A', supplierId: 'S1', amount: 3000, method: 'CASH',
            date: '2026-11-22', referenceNo: '4471',
            createdAt: DateTime(2026, 11, 22, 16, 10)),
        SupplierPayment(id: 'SUPP-A-1', supplierId: 'S1', amount: 2000, method: 'CASH',
            date: '2026-11-22', createdAt: DateTime(2026, 11, 22, 16, 10)),
      ];
      await open(t, (c, r) => showBlSheet<bool>(
          context: c,
          builder: (_) => SupplierPaymentEditorSheet(
              payment: parts.first,
              group: supplierPaymentGroup(parts.first, parts),
              supplierName: 'Ravi Traders',
              owedNow: 64335,
              onDelete: (_) async => false)));
      expect(find.text('Edit Payment'), findsOneWidget);
      expect(
          find.text('Paid to Ravi Traders on 22 Nov, 4:10 pm. Was ${Money.inr(5000)}.'),
          findsOneWidget);
      await t.enterText(
          find.byKey(const ValueKey('edit-supplier-payment-amount')), '4500');
      await t.pumpAndSettle();
      expect(find.textContaining('You owe after: ${Money.inr(64835)}',
          findRichText: true), findsOneWidget);
      // The reference the payment had is shown and sent back.
      expect(find.text('4471'), findsOneWidget);
      await t.tap(find.widgetWithText(BlSlide, 'Slide to save ${Money.inr(4500)}'));
      await t.pumpAndSettle();
      expect(api.supplierEdits.single['amount'], 4500);
      expect(api.supplierEdits.single['reference'], '4471');
      expect(find.text('Edit Payment'), findsNothing);
    });

    testWidgets('edit supplier payment: the red Delete payment opens the delete',
        (t) async {
      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      var asked = 0;
      await open(t, (c, r) => showBlSheet<bool>(
          context: c,
          builder: (_) => SupplierPaymentEditorSheet(
              payment: sp,
              onDelete: (_) async {
                asked++;
                return false;
              })));
      await t.tap(find.text('Delete payment'));
      await t.pumpAndSettle();
      expect(asked, 1);
      expect(api.supplierEdits, isEmpty);
    });

    testWidgets('Sales: the press-and-hold hint is one plain line (board 11)',
        (t) async {
      await t.pumpWidget(const MaterialApp(home: Scaffold(body: SalesHoldHint())));
      expect(find.text('Press and hold a bill for more actions'), findsOneWidget);
      // Remembered like the Clients swipe hint: once seen, gone for good.
      expect(kSalesHoldHintSeen, 'sales.holdHintSeen');
    });
  });
}
