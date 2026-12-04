// What a purchase takes out of the drawer on the Day Book.
//
// A bill bought on credit with nothing paid was being shown as "Cash
// purchases", added to "Cash out" and taken off the closing balance, because
// every purchase that was not a bank method was treated as cash for its full
// total. The server posts no money movement for a credit bill
// (post_purchase_to_ledger), so the phone must not invent one.
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;

void main() {
  group('purchasePaidAtCounter', () {
    test('a credit bill with nothing paid moves no money', () {
      final m = purchasePaidAtCounter(
          {'payment_type': 'CREDIT', 'total_amount': 800, 'paid_amount': 0});
      expect(m.cash, 0);
      expect(m.bank, 0);
      expect(m.onCredit, isTrue);
    });

    test('every credit spelling the server knows is credit', () {
      for (final t in ['credit', 'Udhaar', 'POST-CAPITAL']) {
        final m = purchasePaidAtCounter({'payment_type': t, 'total_amount': 500});
        expect(m.onCredit, isTrue, reason: t);
        expect(m.cash + m.bank, 0, reason: t);
      }
    });

    test('a cash bill is cash for what was paid', () {
      final m = purchasePaidAtCounter(
          {'payment_type': 'CASH', 'total_amount': 300, 'paid_amount': 300});
      expect(m.cash, 300);
      expect(m.bank, 0);
      expect(m.onCredit, isFalse);
    });

    test('a missing payment type is cash, as the server reads it', () {
      expect(purchasePaidAtCounter({'total_amount': 120}).cash, 120);
    });

    test('bank and UPI bills are not from the drawer', () {
      for (final t in ['BANK', 'UPI', 'CHEQUE', 'CARD']) {
        final m = purchasePaidAtCounter({'payment_type': t, 'total_amount': 450});
        expect(m.bank, 450, reason: t);
        expect(m.cash, 0, reason: t);
      }
    });

    test('a cash bill with no paid figure (cached row) is paid in full', () {
      final m = purchasePaidAtCounter({'payment_type': 'CASH', 'total_amount': 90});
      expect(m.cash, 90);
    });

    test('a cash bill never counts more than was paid, or more than its total', () {
      expect(
          purchasePaidAtCounter(
              {'payment_type': 'CASH', 'total_amount': 500, 'paid_amount': 200}).cash,
          200);
      expect(
          purchasePaidAtCounter(
              {'payment_type': 'CASH', 'total_amount': 500, 'paid_amount': 900}).cash,
          500);
    });
  });

  group('Day Book ledger', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.connect(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<void> purchase(String id, double total, String? type) =>
        db.into(db.purchases).insert(PurchasesCompanion.insert(
              id: id,
              tenantId: 'T1',
              quantity: 1,
              totalAmount: total,
              date: DateTime(2026, 11, 16),
              paymentType: Value(type),
              createdAt: Value(DateTime(2026, 11, 16, 10)),
            ));

    test('credit purchases stay out of cash out and the closing balance',
        () async {
      await purchase('PUR-CR1', 800, 'CREDIT');
      await purchase('PUR-CR2', 1100, 'CREDIT');
      await purchase('PUR-CASH', 300, 'CASH');
      await purchase('PUR-BANK', 450, 'UPI');

      // Unreachable server: the repository reads the cache, as in airplane mode.
      final repo = DaybookRepository(SupabaseClient('http://127.0.0.1:9', 'anon'), db);
      final ledger = await repo.buildLedger(
          tenantId: 'T1', date: '2026-11-16', dayBookList: const []);

      expect(ledger.cashPurchPaid, 300);
      expect(ledger.bankPurchPaid, 450);
      expect(ledger.cashOut, 300);
      expect(ledger.closingBal, -300);

      final credit = ledger.entries.where((e) => e.id.startsWith('PUR-CR')).toList();
      expect(credit, hasLength(2));
      for (final e in credit) {
        expect(e.type, EntryType.creditPurchase);
        expect(e.title, isNot(contains('Payment')));
      }
      // The list's running balance ends where it would without the credit bills.
      final withoutCredit = ledger.entries
          .where((e) => e.type == EntryType.expense)
          .fold<double>(0, (t, e) => t - e.amount);
      expect(ledger.entries.last.runningBalance, withoutCredit);
    });
  });
}
