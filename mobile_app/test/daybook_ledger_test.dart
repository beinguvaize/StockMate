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
  List<Map<String, dynamic>> collections = const [],
  List<Map<String, dynamic>> refunds = const [],
}) =>
    computeDayBookLedger(
      date: '2026-12-17',
      openingBal: opening,
      isLocked: false,
      rec: null,
      hasOpening: true,
      purchaseLedger: [
        for (final p in purchases)
          {'id': 'A-${p['id']}', 'ref_id': p['id'], 'direction': 'OUT', 'amount': p['total_amount'], 'mode': p['payment_type']},
      ],
      sales: sales,
      expenses: expenses,
      collections: collections,
      purchases: purchases,
      saleLedger: ledger,
      refunds: refunds,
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

  test('ordinary day (Tester run 3): every rupee once, last running balance = closing', () {
    const d = '2026-12-16';
    String at(String hm) => '${d}T$hm:00Z';
    final sales = [
      {'id': 'SAL-1', 'totalAmount': 500, 'paymentMethod': 'CASH', 'created_at': at('09:00')},
      {'id': 'SAL-2', 'totalAmount': 300, 'paymentMethod': 'UPI', 'created_at': at('09:30')},
      {'id': 'SAL-3', 'totalAmount': 1000, 'paidAmount': 200, 'paymentMethod': 'CREDIT', 'shopId': 'C1', 'created_at': at('10:00')},
      {'id': 'SAL-4', 'totalAmount': 800, 'paidAmount': 300, 'paymentMethod': 'CASH', 'created_at': at('10:30')},
      // old-style bill, no cash-book row
      {'id': 'SAL-5', 'totalAmount': 150, 'paymentMethod': 'CASH', 'created_at': at('11:00')},
    ];
    final ledger = [
      row('T1', 'SAL-1', 500, 'POS sale', at: at('09:00')),
      row('T2', 'SAL-2', 300, 'POS sale', mode: 'UPI', at: at('09:30')),
      row('T4', 'SAL-4', 300, 'POS sale', at: at('10:30')),
      row('T6', 'SAL-OLD1', 250, 'Collection on sale', at: at('12:00')),
      row('T7', 'SAL-OLD2', 150, 'Collection on sale', mode: 'UPI', at: at('12:10')),
    ];
    final collections = [
      {'id': 'CP-SAL-3', 'amount': 200, 'payment_method': 'CASH', 'notes': 'Paid on bill SAL-3', 'created_at': at('10:00')},
      {'id': 'P1', 'amount': 400, 'payment_method': 'CASH', 'created_at': at('13:00')},
    ];
    final refunds = [
      {'id': 'RF1', 'amount': 150, 'method': 'CASH', 'created_at': at('16:00')},
      {'id': 'RF2', 'amount': 90, 'method': 'UPI', 'created_at': at('16:10')},
    ];
    final l = day(opening: 1000, sales: sales, ledger: ledger, collections: collections, refunds: refunds,
        purchases: [{'id': 'PU1', 'total_amount': 600, 'payment_type': 'CASH', 'created_at': at('14:00')}],
        expenses: [{'id': 'E1', 'amount': 100, 'category': 'Tea', 'created_at': at('15:00')}]);
    expect([l.cashSales, l.cashCollect, l.cashIn, l.cashOut, l.closingBal], [1050, 600, 1650, 850, 1800]);
    // the credit bill's counter money is one line: the client payment
    expect(l.entries.where((e) => e.id == 'SAL-3-paid'), isEmpty);
    expect(l.entries.last.runningBalance, l.closingBal);
    // and on the day with any one kind of row missing
    for (final drop in ['sales', 'ledger', 'collections', 'refunds']) {
      final one = day(opening: 1000,
          sales: drop == 'sales' ? const [] : sales,
          ledger: drop == 'ledger' ? const [] : ledger,
          collections: drop == 'collections' ? const [] : collections,
          refunds: drop == 'refunds' ? const [] : refunds);
      expect([drop, one.entries.isEmpty ? one.openingBal : one.entries.last.runningBalance], [drop, one.closingBal]);
    }
  });

  test('F8: a UPI expense is listed but does not move the drawer; cash one does', () {
    final l = day(opening: 500, expenses: [
      {'id': 'E1', 'amount': 100, 'category': 'Tea', 'payment_method': 'CASH', 'created_at': '2026-12-17T10:00:00Z'},
      {'id': 'E2', 'amount': 70, 'category': 'Rent', 'payment_method': 'UPI', 'created_at': '2026-12-17T11:00:00Z'},
    ]);
    expect([l.totalExpenses, l.cashOut, l.closingBal], [170, 100, 400]);
    expect(l.entries.length, 2);
    expect(l.entries.last.runningBalance, l.closingBal);
  });

  test('F7: walk-in credit counter money is shown, marked, and not in the closing', () {
    final l = day(opening: 500, sales: [
      {'id': 'SAL-9', 'totalAmount': 400, 'paidAmount': 100, 'paymentMethod': 'CREDIT',
       'date': '2026-12-17', 'created_at': '2026-12-17T09:00:00Z'},
    ]);
    expect([l.cashIn, l.closingBal], [0, 500]);
    final e = l.entries.firstWhere((x) => x.id == 'SAL-9-paid');
    expect([e.amount, e.note!.contains('not in the cash book')], [100, true]);
    expect(l.entries.last.runningBalance, l.closingBal);
  });

  test('F7: a client credit bill gets no walk-in counter line', () {
    final l = day(opening: 500, sales: [
      {'id': 'SAL-8', 'totalAmount': 400, 'paidAmount': 100, 'paymentMethod': 'CREDIT', 'shopId': 'C1',
       'created_at': '2026-12-17T09:00:00Z'},
    ], collections: [
      {'id': 'CP-SAL-8', 'amount': 100, 'payment_method': 'CASH', 'created_at': '2026-12-17T09:00:00Z'},
    ]);
    expect(l.entries.where((x) => x.id == 'SAL-8-paid'), isEmpty);
    expect([l.cashIn, l.closingBal - l.openingBal], [100, 100]);
  });

  test('a voided bill: no credit sale and no line; a client payment stays', () {
    Map<String, dynamic> bill(String id, String method, {double paid = 0, String? shop = 'C1'}) => {
          'id': id, 'totalAmount': 500, 'paidAmount': paid, 'paymentMethod': method,
          'paymentStatus': 'VOIDED', 'shopId': shop, 'date': '2026-12-17',
          'created_at': '2026-12-17T09:00:00Z',
        };
    final l = day(sales: [
      bill('SAL-1', 'CREDIT', paid: 100),
      bill('SAL-2', 'UPI'),
      bill('SAL-3', 'CREDIT', paid: 100, shop: null),
    ], collections: [
      {'id': 'CP-SAL-1', 'amount': 100, 'payment_method': 'CASH', 'created_at': '2026-12-17T09:00:00Z'},
    ]);
    expect([l.creditSales, l.cashSales, l.bankSales, l.closingBal], [0, 0, 0, 100]);
    expect(l.entries.map((e) => e.id).toList(), ['CP-SAL-1']);
  });

  test('a voided bill the cash book still holds money for keeps its line', () {
    final l = day(sales: [
      {'id': 'SAL-1', 'totalAmount': 500, 'paidAmount': 500, 'paymentMethod': 'CASH',
       'paymentStatus': 'VOIDED', 'created_at': '2026-12-17T09:00:00Z'},
    ], ledger: [row('T1', 'SAL-1', 500, 'POS sale')]);
    expect([l.cashSales, l.closingBal, l.entries.length], [500, 500, 1]);
  });

  test('cash book unreadable: a voided bill puts nothing in the drawer', () {
    final l = computeDayBookLedger(
      date: '2026-12-17', openingBal: 0, isLocked: false, rec: null, hasOpening: true, purchaseLedger: null,
      sales: [
        {'id': 'SAL-1', 'totalAmount': 500, 'paymentMethod': 'CASH', 'paymentStatus': 'VOIDED',
         'created_at': '2026-12-17T09:00:00Z'},
      ],
      expenses: const [], collections: const [], purchases: const [], saleLedger: null, refunds: const [],
    );
    expect([l.cashSales, l.closingBal, l.entries.length], [0, 0, 0]);
  });
}
