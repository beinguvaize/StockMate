import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';

// The day's figures and log from rows (computeDayBookLedger). Made-up figures.
DayBookLedger day({
  double opening = 0,
  List<Map<String, dynamic>> sales = const [],
  List<Map<String, dynamic>> ledger = const [],
  List<Map<String, dynamic>> expenses = const [],
  List<Map<String, dynamic>> purchases = const [],
}) =>
    computeDayBookLedger(
      date: '2026-12-17',
      openingBal: opening,
      isLocked: false,
      rec: null,
      hasOpening: true,
      prevClosing: null,
      sales: sales,
      expenses: expenses,
      collections: const [],
      purchases: purchases,
      saleLedger: ledger,
      refunds: const [],
    );

Map<String, dynamic> row(String id, String bill, double amt, String note,
        {String dir = 'IN', String mode = 'CASH', String at = '2026-12-17T10:00:00Z'}) =>
    {'id': id, 'ref_id': bill, 'amount': amt, 'direction': dir, 'mode': mode, 'note': note, 'created_at': at};

void main() {
  test('same-day bill with a later collection reversed: each once, balance ends at closing', () {
    // Bill raised today: 200 at the till, 400 collected later today, 200 of it reversed.
    final l = day(opening: 0, sales: [
      {'id': 'SAL-1', 'totalAmount': 1000, 'paymentMethod': 'CASH', 'created_at': '2026-12-17T09:00:00Z'},
    ], ledger: [
      row('T1', 'SAL-1', 200, 'POS sale', at: '2026-12-17T09:00:00Z'),
      row('T2', 'SAL-1', 400, 'Collection on sale', at: '2026-12-17T11:00:00Z'),
      row('T3', 'SAL-1', 200, 'Collection reversed', dir: 'OUT', at: '2026-12-17T12:00:00Z'),
    ]);
    expect([l.cashSales, l.cashReversed, l.cashOut, l.closingBal], [600, 200, 200, 400]);
    expect(l.entries.map((e) => [e.title, e.amount]).toList(), [
      ['Sale', 200.0],
      ['Payment Received', 400.0],
      ['Collection reversed', 200.0],
    ]);
    expect(l.entries.last.runningBalance, l.closingBal);
  });

  test('an older bill reversed today, a UPI reversal and a UPI sale: only cash moves the drawer', () {
    final l = day(opening: 500, sales: [
      {'id': 'SAL-2', 'totalAmount': 300, 'paymentMethod': 'UPI', 'created_at': '2026-12-17T09:00:00Z'},
    ], ledger: [
      row('T4', 'SAL-2', 300, 'POS sale', mode: 'UPI', at: '2026-12-17T09:00:00Z'),
      row('T5', 'SAL-OLD', 150, 'Collection reversed', dir: 'OUT', at: '2026-12-17T10:00:00Z'),
      row('T6', 'SAL-OLD2', 50, 'Collection reversed', dir: 'OUT', mode: 'UPI', at: '2026-12-17T11:00:00Z'),
    ], expenses: [
      {'id': 'E1', 'amount': 100, 'category': 'Tea', 'created_at': '2026-12-17T12:00:00Z'},
    ]);
    expect([l.cashSales, l.bankSales, l.cashReversed, l.bankReversed], [0, 300, 150, 50]);
    expect([l.cashOut, l.closingBal], [250, 250]);
    expect(l.entries.last.runningBalance, l.closingBal);
    expect(l.entries.where((e) => e.title == 'Collection reversed').length, 2);
  });
}
