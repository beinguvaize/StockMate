// The phone's Day Book must show the same figures as the web for the same
// day. These mirror the web tests' fixtures figure for figure:
//   src/lib/dayBook.test.js, src/lib/dayBookView.test.js,
//   src/lib/dayBookFixes.test.jsx (carriedOpeningFor).

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';

DayBookRecord rec(Map<String, dynamic> m) =>
    DayBookRecord.fromMap({'id': m['id'] ?? 'DB-${m['date']}', ...m});

Map<String, dynamic> sale(Map<String, dynamic> o) => {
      'date': '2026-07-11',
      'updated_at': '2026-07-11T10:00:00Z',
      'totalAmount': 1000,
      'paidAmount': 0,
      'paymentMethod': 'CREDIT',
      'paymentStatus': 'PENDING',
      ...o,
    };

void main() {
  group('receivedOnDay (dayBook.test.js)', () {
    test('a credit sale settled later puts nothing in the drawer that day', () {
      expect(receivedOnDay(sale({'totalAmount': 5670, 'paidAmount': 5670, 'paymentStatus': 'PAID', 'updated_at': '2026-08-01T13:11:41Z'})), 0);
      expect(receivedOnDay(sale({'paidAmount': 400, 'paymentStatus': 'PARTIAL', 'updated_at': '2026-07-30T09:00:00Z'})), 0);
    });
    test('money genuinely taken at the counter', () {
      expect(receivedOnDay(sale({'paidAmount': 200, 'paymentStatus': 'PARTIAL'})), 200);
      expect(receivedOnDay(sale({'paidAmount': 1000, 'paymentStatus': 'PAID'})), 1000);
      expect(receivedOnDay(sale({'paymentMethod': 'CASH', 'paymentStatus': 'PAID', 'paidAmount': 1000})), 1000);
      expect(receivedOnDay(sale({'paymentMethod': 'CASH', 'paymentStatus': 'PARTIAL', 'totalAmount': 320, 'paidAmount': 200})), 200);
      expect(receivedOnDay(sale({'paymentMethod': 'CASH', 'paymentStatus': 'PENDING', 'paidAmount': null})), 1000);
      expect(receivedOnDay(sale({'paidAmount': null})), 0);
      expect(receivedOnDay(sale({'paymentMethod': 'CASH', 'paymentStatus': 'PAID', 'paidAmount': 1000, 'updated_at': '2026-08-01T00:00:00Z'})), 1000);
    });
    test('settledLater compares dates, not times', () {
      expect(settledLater({'date': '2026-07-11', 'updated_at': '2026-07-11T23:59:59Z'}), isFalse);
      expect(settledLater({'date': '2026-07-11', 'updated_at': '2026-07-12T00:00:01Z'}), isTrue);
      expect(settledLater({'date': '2026-07-11'}), isFalse);
      expect(settledLater({}), isFalse);
    });
    test('caps at the total', () {
      expect(receivedOnDay(sale({'paymentMethod': 'CASH', 'totalAmount': 100, 'paidAmount': 500, 'paymentStatus': 'PARTIAL'})), 100);
    });
  });

  group('carriedOpening (dayBook.test.js)', () {
    final closed1Aug = rec({'date': '2026-08-01', 'is_closed': true, 'closing_balance': 31769, 'physical_cash': 33564});
    test('carries from the last COUNTED day', () {
      final r = carriedOpening('2026-08-02', [closed1Aug], {})!;
      expect(r.opening, 33564);
      expect(r.from, '2026-08-01');
      expect(r.counted, isTrue);
    });
    test('replays the days in between; not the target or the anchor', () {
      final net = {'2026-08-02': -12500.0, '2026-08-05': -32047.0, '2026-08-07': -14400.0};
      expect(carriedOpening('2026-08-10', [closed1Aug], net)!.opening, 33564 - 12500 - 32047 - 14400);
      expect(carriedOpening('2026-08-05', [closed1Aug], {'2026-08-05': -32047})!.opening, 33564);
      expect(carriedOpening('2026-08-03', [closed1Aug], {'2026-08-01': -999})!.opening, 33564);
    });
    test('ignores open days; falls back to the computed close; null when never closed', () {
      final open3Aug = rec({'date': '2026-08-03', 'is_closed': false, 'closing_balance': 0});
      expect(carriedOpening('2026-08-10', [closed1Aug, open3Aug], {})!.from, '2026-08-01');
      final noCount = rec({'date': '2026-06-26', 'is_closed': true, 'closing_balance': 48477.45});
      final r = carriedOpening('2026-06-27', [noCount], {})!;
      expect(r.opening, closeTo(48477.45, 0.001));
      expect(r.counted, isFalse);
      expect(carriedOpening('2026-08-10', [], {}), isNull);
      expect(carriedOpening('', [closed1Aug], {}), isNull);
    });
  });

  group('saleReceiptsByMode (dayBook.test.js)', () {
    test('splits by where the money landed; reversal subtracts; unknown left out', () {
      final r = saleReceiptsByMode([
        {'amount': 3775, 'mode': 'CASH', 'direction': 'IN'},
        {'amount': 1185, 'mode': 'CASH', 'direction': 'IN'},
        {'amount': 500, 'mode': 'UPI', 'direction': 'IN'},
      ]);
      expect([r.cash, r.bank, r.total], [4960, 500, 5460]);
      for (final m in kBankMethods) {
        expect(saleReceiptsByMode([{'amount': 100, 'mode': m, 'direction': 'IN'}]).bank, 100, reason: m);
      }
      expect(saleReceiptsByMode([
        {'amount': 1000, 'mode': 'CASH', 'direction': 'IN'},
        {'amount': 250, 'mode': 'CASH', 'direction': 'OUT'},
      ]).cash, 750);
      expect(saleReceiptsByMode([{'amount': 300}]).cash, 300);
      expect(saleReceiptsByMode([{'amount': 999, 'mode': 'CRYPTO', 'direction': 'IN'}]).total, 0);
      expect(saleReceiptsByMode([]).total, 0);
    });
  });

  // dayBookView.test.js: one sample day.
  const d = '2026-11-26';
  String at(String hm) => '${d}T$hm:00+05:30';
  DayRows dayRows({List<Map<String, dynamic>>? expenses, List<Map<String, dynamic>> advanceMoves = const []}) => DayRows(
        sales: [
          {'id': 's1', 'date': d, 'totalAmount': 1240, 'paidAmount': 1240, 'paymentStatus': 'PAID', 'paymentMethod': 'CASH', 'created_at': at('09:12'), 'updated_at': at('09:12'), 'items': [{'name': 'Flour'}, {'name': 'Salt'}]},
          {'id': 's2', 'date': d, 'totalAmount': 2400, 'paidAmount': 0, 'paymentStatus': 'PENDING', 'paymentMethod': 'CREDIT', 'created_at': at('10:05'), 'updated_at': at('10:05'), 'customerInfo': {'name': 'Shop A'}, 'items': [{'name': 'Rice'}]},
          {'id': 's3', 'date': d, 'totalAmount': 1980, 'paidAmount': 1980, 'paymentStatus': 'PAID', 'paymentMethod': 'UPI', 'created_at': at('13:02'), 'updated_at': at('13:02'), 'location_id': 'L2'},
        ],
        saleReceipts: [
          {'id': 't1', 'date': d, 'direction': 'IN', 'amount': 1240, 'mode': 'CASH', 'ref_type': 'SALE'},
          {'id': 't3', 'date': d, 'direction': 'IN', 'amount': 1980, 'mode': 'UPI', 'ref_type': 'SALE', 'location_id': 'L2'},
        ],
        clientPayments: [{'id': 'c1', 'date': d, 'amount': 3600, 'payment_method': 'CASH', 'notes': 'November dues', 'created_at': at('10:40')}],
        expenses: expenses ??
            [
              {'id': 'e1', 'date': d, 'amount': 600, 'payment_method': 'CASH', 'category': 'Packing', 'note': 'Bags', 'created_at': at('14:20')},
              {'id': 'e2', 'date': d, 'amount': 1200, 'payment_method': 'UPI', 'category': 'Transport', 'created_at': at('17:10')},
            ],
        purchases: [{'id': 'p1', 'date': d, 'total_amount': 9800, 'payment_type': 'BANK', 'created_at': at('11:30')}],
        supplierPayments: [{'id': 'sp1', 'date': d, 'amount': 2500, 'payment_method': 'CASH', 'supplier_name': 'Dairy', 'created_at': at('12:15')}],
        advanceMoves: advanceMoves,
      );
  final opened = [
    rec({'id': 'DB-1', 'date': d, 'opening_balance': 12980}),
    rec({'id': 'DB-0', 'date': '2026-11-25', 'closing_balance': 12980}),
  ];

  group('buildDayLedger (dayBookView.test.js)', () {
    final l = buildDayLedger(selectedDate: d, day: dayRows(), dayBook: opened);

    test('splits receipts into cash, bank and credit', () {
      expect(l.cashSales, 1240);
      expect(l.bankSales, 1980);
      expect(l.creditSales, 2400);
      expect(l.cashCollect, 3600);
      expect(l.cashIn, 4840);
      expect(l.bankIn, 1980);
    });

    test('splits payments into the drawer and the bank', () {
      expect(l.totalExpenses, 1800);
      expect(l.cashExpenses, 600);
      expect(l.bankExpenses, 1200);
      expect(l.bankPurchPaid, 9800);
      expect(l.cashSupPay, 2500);
      expect(l.totalPurchPaid, 12300);
      expect(l.cashOut, 3100);
    });

    test('closes at opening + cash in − cash out, and the log ties out', () {
      expect(l.openingBal, 12980);
      expect(l.closingBal, 14720);
      expect(l.entries.last.runningBalance, 14720);
      expect(l.prevClosing, 12980);
    });

    test('orders the log by time and leaves non-cash lines off the drawer', () {
      expect(l.entries.map((e) => e.id), ['s1', 's2', 'c1', 'p1', 'sp1', 's3', 'e1', 'e2']);
      final credit = l.entries.firstWhere((e) => e.id == 's2');
      expect(credit.type, EntryType.creditSale);
      expect(credit.noCash, isTrue);
      expect(credit.note, 'Rice · Paid 0 of 2400 · due 2400');
      expect(l.entries.firstWhere((e) => e.id == 'p1').noCash, isTrue);
      expect(l.entries.firstWhere((e) => e.id == 'e2').noCash, isTrue, reason: 'a UPI expense is not drawer cash');
      expect(l.entries.firstWhere((e) => e.id == 'sp1').title, 'Supplier — Dairy');
    });

    test('carries an unopened day from the last closed count', () {
      final l2 = buildDayLedger(selectedDate: d, day: dayRows(), dayBook: [
        rec({'id': 'x', 'date': '2026-11-25', 'is_closed': true, 'physical_cash': 12000, 'closing_balance': 12100}),
      ]);
      expect(l2.hasOpening, isFalse);
      expect(l2.carriedFrom, '2026-11-25');
      expect(l2.carriedCounted, isTrue);
      expect(l2.openingBal, 12000);
    });

    test('reads the closed state and the saved count from the day_book row', () {
      final l3 = buildDayLedger(selectedDate: d, day: dayRows(), dayBook: [
        rec({'id': 'DB-1', 'date': d, 'opening_balance': 100, 'is_closed': true, 'closed_at': '2026-11-26T16:12:00Z', 'physical_cash': 50, 'variance': -2}),
      ]);
      expect(l3.isLocked, isTrue);
      expect(l3.savedPhysicalCash, 50);
      expect(l3.savedVariance, -2);
    });

    test('a credit purchase is neither cash nor bank (the phone used to count it as cash)', () {
      final r = dayCashFlow(const DayRows(purchases: [{'total_amount': 500, 'payment_type': 'CREDIT'}]));
      expect(r.cashPurchPaid, 0);
      expect(r.bankPurchPaid, 0);
    });
  });

  group('staff advances and non-cash expenses (dayBookView.test.js)', () {
    final l = buildDayLedger(
      selectedDate: d,
      dayBook: opened,
      day: dayRows(
        expenses: [
          ...dayRows().expenses,
          {'id': 'e3', 'date': d, 'amount': 1000, 'payment_method': 'ADVANCE', 'category': 'Salary', 'created_at': at('18:00')},
          {'id': 'e4', 'date': d, 'amount': 200, 'payment_method': 'ADJUSTMENT', 'category': 'Inventory Write-off', 'created_at': at('18:05')},
        ],
        advanceMoves: [
          {'id': 'a1', 'date': d, 'direction': 'OUT', 'amount': 500, 'mode': 'CASH', 'ref_type': 'STAFF_ADVANCE', 'created_at': at('15:00')},
          {'id': 'a2', 'date': d, 'direction': 'IN', 'amount': 300, 'mode': 'UPI', 'ref_type': 'STAFF_ADVANCE', 'created_at': at('16:00')},
        ],
      ),
    );
    test('ADVANCE / ADJUSTMENT expenses are in neither cash nor bank', () {
      expect(l.totalExpenses, 3000);
      expect(l.cashExpenses, 600);
      expect(l.bankExpenses, 1200);
      expect(l.nonCashExpenses, 1200);
    });
    test('an advance given in cash leaves the drawer; one paid back by UPI is bank', () {
      expect(l.cashOut, 3600);
      expect(l.bankIn, 2280);
      expect(l.closingBal, 12980 + 4840 - 3600);
      expect(l.entries.last.runningBalance, l.closingBal);
    });
    test('a carried opening replays an in-between day\'s advance', () {
      final l2 = buildDayLedger(
        selectedDate: d,
        day: dayRows(),
        dayBook: [rec({'id': 'x', 'date': '2026-11-24', 'is_closed': true, 'physical_cash': 1000})],
        gap: const DayRows(advanceMoves: [
          {'id': 'g1', 'date': '2026-11-25', 'direction': 'OUT', 'amount': 400, 'mode': 'CASH', 'ref_type': 'STAFF_ADVANCE'},
        ]),
      );
      expect(l2.openingBal, 600);
    });
  });

  group('carriedOpeningFor (dayBookFixes.test.jsx)', () {
    final closed = rec({'id': 'DB-20', 'date': '2026-11-20', 'is_closed': true, 'physical_cash': 5000, 'closing_balance': 4990});
    const rows = DayRows(
      sales: [{'id': 's21', 'date': '2026-11-21', 'totalAmount': 1000, 'paymentMethod': 'CASH', 'paymentStatus': 'PAID'}],
      saleReceipts: [
        {'id': 't21', 'date': '2026-11-21', 'direction': 'IN', 'amount': 1000, 'mode': 'CASH'},
        {'id': 't22', 'date': '2026-11-22', 'direction': 'IN', 'amount': 700, 'mode': 'UPI'},
      ],
      expenses: [{'id': 'e21', 'date': '2026-11-21', 'amount': 200, 'payment_method': 'CASH'}],
      clientPayments: [{'id': 'c23', 'date': '2026-11-23', 'amount': 300, 'payment_method': 'CASH'}],
      supplierPayments: [{'id': 'sp23', 'date': '2026-11-23', 'amount': 1000, 'payment_method': 'CASH'}],
      purchases: [{'id': 'p22', 'date': '2026-11-22', 'total_amount': 9000, 'payment_type': 'BANK'}],
    );

    test('replays days with no day_book row', () {
      final r = carriedOpeningFor(selectedDate: '2026-11-25', dayBook: [closed], gap: rows)!;
      expect(r.opening, 5000 + 800 - 700);
      expect(r.from, '2026-11-20');
      expect(r.counted, isTrue);
    });

    test('equals the sum of dayCashFlow per day (one rule)', () {
      double net(String day) => dayCashFlow(rows.where((x) => x == day)).net;
      expect(carriedOpeningFor(selectedDate: '2026-11-25', dayBook: [closed], gap: rows)!.opening,
          5000 + net('2026-11-21') + net('2026-11-22') + net('2026-11-23'));
    });

    test('ignores the anchor day, the target day and later days', () {
      final extra = DayRows(
        sales: rows.sales, saleReceipts: rows.saleReceipts, clientPayments: rows.clientPayments,
        supplierPayments: rows.supplierPayments, purchases: rows.purchases,
        expenses: [
          ...rows.expenses,
          {'id': 'x20', 'date': '2026-11-20', 'amount': 999, 'payment_method': 'CASH'},
          {'id': 'x25', 'date': '2026-11-25', 'amount': 999, 'payment_method': 'CASH'},
          {'id': 'x26', 'date': '2026-11-26', 'amount': 999, 'payment_method': 'CASH'},
        ],
      );
      expect(carriedOpeningFor(selectedDate: '2026-11-25', dayBook: [closed], gap: extra)!.opening, 5100);
    });

    test('anchors on the all-stores drawer only (the phone has no store picker)', () {
      final other = rec({'id': 'DB-24', 'date': '2026-11-24', 'is_closed': true, 'physical_cash': 1, 'location_id': 'L2'});
      expect(carriedOpeningFor(selectedDate: '2026-11-25', dayBook: [closed, other], gap: rows)!.from, '2026-11-20');
    });

    test('is null when the drawer was never closed', () {
      expect(carriedOpeningFor(selectedDate: '2026-11-25', dayBook: [], gap: rows), isNull);
    });

    test('feeds the page: an unopened day opens at the carried figure', () {
      final l = buildDayLedger(selectedDate: '2026-11-25', day: DayRows.empty, dayBook: [closed], gap: rows);
      expect(l.openingBal, 5100);
      expect(l.carriedFrom, '2026-11-20');
    });
  });
}
