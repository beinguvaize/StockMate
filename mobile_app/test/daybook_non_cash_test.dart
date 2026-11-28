import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;

/// Pay kept back against a staff advance (PAYADV-…) and an advance written
/// off (ADVWO-…) are expenses that moved no money. The Day Book lists them
/// but must not take them out of the drawer, or the day-close balance is
/// short by exactly that much.
void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase.connect(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('the offline day-close leaves advance expenses out of cash out', () async {
    Future<void> add(String id, double amount) => db.into(db.expenses).insert(
        ExpensesCompanion.insert(
            id: id, tenantId: 'T1', category: 'Salary', amount: amount,
            date: DateTime.parse('2026-11-30T09:00:00Z')));
    await add('PAY-run1-e1', 7200);
    await add('PAYADV-run1-e1', 1500);
    await add('ADVWO-op1', 300);
    await add('EX-1', 100);

    // A client that cannot reach anything: the cache path, as in airplane mode.
    final repo = DaybookRepository(SupabaseClient('http://127.0.0.1:9', 'anon'), db);
    final ledger = await repo.buildLedger(
        tenantId: 'T1', date: '2026-11-30', dayBookList: const []);

    expect(ledger.fromCache, isTrue);
    expect(ledger.totalExpenses, 9100, reason: 'they are still expenses');
    expect(ledger.nonCashExpenses, 1800);
    expect(ledger.moneyExpenses, 7300);
    expect(ledger.cashOut, 7300);
    expect(ledger.closingBal, -7300);
    final adv = ledger.entries.firstWhere((e) => e.id == 'PAYADV-run1-e1');
    expect(adv.noCash, isTrue);
    expect(adv.note, contains('no money moved'));
    // The running balance does not move on a no-money row.
    expect(ledger.entries.last.runningBalance, -7300);
  });
}
