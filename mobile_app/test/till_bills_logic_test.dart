// Till bills, pure logic: the phone port of src/lib/tillBills.js. The cases
// mirror src/lib/tillBills.test.js on branch web/till-bills, so the phone
// and the web describe one bill the same way. Invented shop data only.
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/sales/data/till_bills.dart';

final refusedStock = <String, dynamic>{
  'id': '7f3a91c2-0000-4000-8000-000000000001', 'op': 'SALE', 'ref_id': 's1', 'sale_id': 's1',
  'device_id': 'd1', 'bill_no': 'C1/26-27/1482', 'kind': 'REFUSED', 'code': 'NEGATIVE_STOCK_BLOCKED',
  'message': 'NEGATIVE_STOCK_BLOCKED: Rice 5 kg has 0.00 in stock and this bill needs 1.00',
  'detail': {'sqlstate': 'P0001'}, 'status': 'OPEN', 'attempts': 2,
  'first_at': '2026-12-13T04:12:00Z', 'last_at': '2026-12-13T07:40:00Z',
  'payload': {
    'sale_id': 's1', 'bill_no': 'C1/26-27/1482', 'billed_at': '2026-12-13T06:12:00Z',
    'cashier_id': 'u1', 'customer_id': null,
    'lines': [
      {'product_id': 'P1', 'qty': '1', 'unit_price': '420', 'gst_rate': 5},
      {'product_id': 'P2', 'qty': 2, 'unit_price': 165, 'gst_rate': 0, 'name': 'Dal 1 kg'},
    ],
    'payments': [{'method': 'CASH', 'amount': '1385.10'}], 'cash_tendered': '1500',
    'client_total': '1385.10',
  },
};
final refusedNo = {
  ...refusedStock, 'id': 'r2', 'ref_id': 's2', 'sale_id': 's2', 'bill_no': 'C2/26-27/877',
  'device_id': 'd2', 'code': 'BILL_NO_TAKEN', 'message': 'duplicate key', 'attempts': 1,
  'last_at': '2026-12-13T05:00:00Z', 'payload': {'bill_no': 'C2/26-27/877', 'client_total': 540},
};
final flagStock = <String, dynamic>{
  'id': 'f1', 'op': 'SALE', 'ref_id': 's3', 'sale_id': 's3', 'device_id': 'd1',
  'bill_no': 'C1/26-27/1479', 'kind': 'STOCK_BELOW_ZERO', 'code': 'STOCK_BELOW_ZERO',
  'status': 'OPEN', 'attempts': 1, 'first_at': '2026-12-13T05:50:00Z', 'last_at': '2026-12-13T05:50:00Z',
  'detail': {'offline': true, 'lines': [{'product_id': 'P9', 'name': 'Oil 1 L', 'had': 4, 'sold': 6, 'short': 2}]},
};
final flagTotal = <String, dynamic>{
  'id': 'f2', 'op': 'SALE', 'ref_id': 's4', 'sale_id': 's4', 'device_id': 'd2',
  'bill_no': 'C2/26-27/871', 'kind': 'TOTAL_DIFFERS', 'status': 'OPEN',
  'first_at': '2026-12-13T04:18:00Z', 'last_at': '2026-12-13T04:18:00Z',
  'detail': {'client_total': 1248.5, 'server_total': 1248.49, 'difference': 0.01},
};
final flagCredit = <String, dynamic>{
  'id': 'f3', 'op': 'SALE', 'ref_id': 's5', 'sale_id': 's5', 'bill_no': 'C2/26-27/865',
  'kind': 'CREDIT_LIMIT_PASSED', 'status': 'OPEN',
  'first_at': '2026-12-12T14:25:00Z', 'last_at': '2026-12-12T14:25:00Z',
  'detail': {'customer_id': 'c1', 'owed_before': 20000, 'this_bill_adds': 3400, 'limit': 20000},
};
final flagTender = <String, dynamic>{
  'id': 'f4', 'kind': 'TENDER_BOOKED_DIFFERENTLY', 'op': 'SALE', 'sale_id': 's6', 'status': 'OPEN',
  'last_at': '2026-12-12T12:00:00Z',
  'detail': {
    'payments': [{'method': 'CASH', 'amount': 500}, {'method': 'UPI', 'amount': 360}],
    'booked_as': 'CASH', 'paid': 860, 'total': 860,
  },
};
final flagShift = <String, dynamic>{
  'id': 'f5', 'op': 'SHIFT_CLOSE', 'ref_id': 'sh1', 'device_id': 'd1', 'bill_no': null,
  'kind': 'SHIFT_DIFFERENCE', 'status': 'OPEN',
  'first_at': '2026-12-12T15:35:00Z', 'last_at': '2026-12-12T15:35:00Z',
  'detail': {
    'counted': {'CASH': 18420, 'UPI': 6310}, 'expected_server': {'CASH': 18640, 'UPI': 6310},
    'difference': {'CASH': -220, 'UPI': 0}, 'provisional': false, 'bills_on_till': 64, 'bills_on_server': 64,
  },
};
final dealt = {...flagTotal, 'id': 'd9', 'status': 'RESOLVED', 'resolved_at': '2026-12-12T10:00:00Z', 'resolution_note': null};

void main() {
  group('who may review till bills (client copy of till_can_review)', () {
    test('owner and platform admin yes; template roles no; custom only with sales.edit', () {
      expect(canReviewTillBills(['OWNER'], null), true);
      expect(canReviewTillBills(['GLOBAL_ADMIN'], null), true);
      for (final r in ['STAFF', 'SALES', 'INVENTORY', 'DRIVER']) {
        expect(canReviewTillBills([r], {'sales': {'edit': true}}), false, reason: r);
      }
      expect(canReviewTillBills(['CUSTOM'], {'sales': {'edit': true}}), true);
      expect(canReviewTillBills(['CUSTOM'], {'sales': {'view': true}}), false);
      expect(canReviewTillBills(['MANAGER'], {'sales': {'edit': 'true'}}), true);
      expect(canReviewTillBills(null, null), false);
      expect(canReviewTillBills(['CUSTOM'], null), false);
    });
  });

  group('drawer count and Sales card', () {
    test('no till, unknown or zero: no count', () {
      expect(tillMenuBadge(null), null);
      expect(tillMenuBadge(const TillSummary(hasTill: false, openCount: 3, refusedOpen: 1)), null);
      expect(tillMenuBadge(const TillSummary(hasTill: true, openCount: 0, refusedOpen: 0)), null);
    });
    test('red while refused, amber when only flagged', () {
      expect(tillMenuBadge(const TillSummary(hasTill: true, openCount: 8, refusedOpen: 2)),
          (label: '8', tone: TillTone.bad));
      expect(tillMenuBadge(const TillSummary(hasTill: true, openCount: 6, refusedOpen: 0)),
          (label: '6', tone: TillTone.warn));
      expect(tillMenuBadge(const TillSummary(hasTill: true, openCount: 4000, refusedOpen: 0))!.label,
          '999+');
    });
    test('red card only while a bill is refused; flagged-only shops get the grey line', () {
      const flaggedOnly = TillSummary(hasTill: true, openCount: 6, refusedOpen: 0);
      const both = TillSummary(hasTill: true, openCount: 8, refusedOpen: 2);
      const none = TillSummary(hasTill: false, openCount: 0, refusedOpen: 0);
      expect(showsRefusedBanner(flaggedOnly), false);
      expect(showsRefusedBanner(none), false);
      expect(showsRefusedBanner(both), true);
      expect(showsFlaggedLine(flaggedOnly), true);
      expect(showsFlaggedLine(both), false);
      expect(showsFlaggedLine(none), false);
      expect(refusedBannerText(both),
          '2 bills from your tills were refused. They are not in your sales yet. 6 more are booked but flagged.');
      expect(refusedBannerText(const TillSummary(hasTill: true, openCount: 1, refusedOpen: 1)),
          '1 bill from your tills was refused. It is not in your sales yet.');
      expect(refusedCardTitle(both), '2 till bills refused');
      expect(refusedCardSub(both), 'Not in your sales yet · 6 more to check');
      expect(refusedCardSub(const TillSummary(hasTill: true, openCount: 1, refusedOpen: 1)),
          'Not in your sales yet');
      expect(flaggedLineText(flaggedOnly), '6 till bills to check');
      expect(flaggedLineText(const TillSummary(hasTill: true, openCount: 1, refusedOpen: 0)),
          '1 till bill to check');
    });
    test('the list read keeps the counts in step; a count means a till', () {
      const s = TillSummary(hasTill: false, openCount: 0, refusedOpen: 0);
      expect(s.withCounts(3, 1), const TillSummary(hasTill: true, openCount: 3, refusedOpen: 1));
      expect(s.withCounts(0, 0).hasTill, false);
    });
  });

  group('one row', () {
    test('till prefix from the bill number, or from another row of the same device', () {
      expect(tillPrefix('C1/26-27/1482'), 'C1');
      expect(tillPrefix('INV-1'), null);
      final dp = devicePrefixes([refusedStock, refusedNo, flagShift]);
      expect(dp, {'d1': 'C1', 'd2': 'C2'});
      expect(tillOf(flagShift, dp), 'C1');
      expect(billLabel(flagShift), 'Shift close');
      expect(billLabel(refusedStock), 'C1/26-27/1482');
      expect(billLabel({'op': 'VOID', 'bill_no': 'C1/26-27/9'}), 'Void of C1/26-27/9');
      expect(billShortNo(refusedStock), '1482');
      expect(billShortNo(flagShift), 'Shift close');
    });

    test('reads the stock refusal', () {
      final s = parseStockRefusal(refusedStock['message'])!;
      expect((s.name, s.have, s.want), ('Rice 5 kg', 0.0, 1.0));
      expect(parseStockRefusal('something else'), null);
    });

    test('plain words for every kind, never the raw message in the list', () {
      expect(describeItem(refusedStock),
          (title: 'Rice 5 kg had no stock left', sub: 'Your shop stops sales below zero · sent 2 times'));
      expect(describeItem(refusedNo),
          (title: 'Bill number already used', sub: 'Another bill of this shop has C2/26-27/877'));
      expect(describeItem({...refusedNo, 'code': 'WHATEVER_NEW', 'message': 'raw words'}).title,
          'The server refused this');
      expect(describeItem(flagStock),
          (title: 'Sold more than the stock showed', sub: 'Oil 1 L: sold 6, books had 4'));
      expect(describeItem(flagTotal).title, "Till's total was ₹0.01 different");
      expect(describeItem(flagTotal).sub, "Till said ₹1,248.50; the server's total was booked ₹1,248.49");
      expect(describeItem(flagCredit, const TillLookups(clients: {'c1': 'Test Traders'})).sub,
          'Test Traders now owes ₹23,400.00, limit ₹20,000.00');
      expect(describeItem(flagCredit).sub, startsWith('The customer now owes'));
      expect(describeItem(flagTender),
          (title: 'Split payment booked as one', sub: '₹500.00 Cash + ₹360.00 UPI booked as Cash'));
      expect(describeItem(flagShift),
          (title: 'Drawer count did not match', sub: 'Expected ₹18,640.00 cash, counted ₹18,420.00'));
      expect(describeItem({'kind': 'SALE_TIME_NOT_KEPT', 'detail': {'booked_date': '2026-10-02'}}).title,
          'Bill time not kept');
      expect(describeItem({'kind': 'DUPLICATE_DIFFERS'}).title, 'Sent twice, different');
      expect(describeItem({'kind': 'REFUSED', 'op': 'VOID', 'code': 'BILL_NO_INVALID'}).title,
          'Void refused: Bill number not in the right form');
    });

    test('amount: the till total for a refusal, the booked total for a flag, words for a shift', () {
      expect(amountOf(refusedStock), '₹1,385.10');
      expect(amountOf(flagTotal, const TillLookups(tillSales: {'s4': {'server_total': 1248.49}})), '₹1,248.49');
      expect(amountOf(flagTotal), null); // lookup missing: empty cell, not a made-up figure
      expect(amountOf(flagShift), 'Cash ₹220.00 short');
      expect(amountOf(flagCredit), '₹3,400.00');
    });

    test('cashier and time from the bill, the booked till bill, or the shift', () {
      const lk = TillLookups(
        users: {'u1': 'Cashier A', 'u2': 'Cashier B'},
        tillSales: {'s3': {'cashier_id': 'u2', 'billed_at': '2026-12-13T05:50:00Z'}},
        shifts: {'sh1': {'cashier_id': 'u1', 'closed_at': '2026-12-12T15:35:00Z'}},
      );
      expect(cashierOf(refusedStock, lk), 'Cashier A');
      expect(cashierOf(flagStock, lk), 'Cashier B');
      expect(cashierOf(flagShift, lk), 'Cashier A');
      expect(cashierOf(flagTotal, lk), null);
      expect(whenOf(refusedStock), '2026-12-13T06:12:00Z');
      expect(whenOf(flagShift, lk), '2026-12-12T15:35:00Z');
    });

    test('today / yesterday / date on the phone clock; waiting time', () {
      final now = DateTime(2026, 12, 13, 13, 30);
      String at(int y, int m, int d, int h, int mi) =>
          DateTime(y, m, d, h, mi).toUtc().toIso8601String();
      expect(whenLabel(at(2026, 12, 13, 11, 42), now), 'Today, 11:42 am');
      expect(whenLabel(at(2026, 12, 12, 21, 5), now), 'Yesterday, 9:05 pm');
      expect(whenLabel(at(2026, 10, 2, 16, 30), now), '2 Oct, 4:30 pm');
      expect(whenShort(at(2026, 12, 13, 11, 42), now), '11:42 am');
      expect(whenShort(at(2026, 12, 12, 21, 5), now), 'yesterday');
      expect(whenShort(at(2026, 10, 2, 16, 30), now), '2 Oct');
      final nowUtc = DateTime.utc(2026, 12, 13, 8);
      expect(waitingLabel('2026-12-13T06:00:00Z', nowUtc), '2 h');
      expect(waitingLabel('2026-12-13T07:45:00Z', nowUtc), '15 min');
      expect(waitingLabel('2026-12-11T06:00:00Z', nowUtc), '2 d');
      expect(supportRef('7f3a91c2-0000-4000-8000-000000000001'), '7f3a-91c2');
      expect(shortDateTime('2026-10-02'), '2 Oct');
    });
  });

  group('the list', () {
    final all = [flagTotal, refusedNo, flagStock, refusedStock, flagShift, dealt];
    test('filters: all open, refused, flagged, dealt with, and by till', () {
      final dp = devicePrefixes(all);
      List<Object?> ids(List<TillItem> l) => l.map((i) => i['id']).toList();
      expect(ids(filterItems(all)), ['f2', 'r2', 'f1', refusedStock['id'], 'f5']);
      expect(ids(filterItems(all, filter: TillFilter.refused)), ['r2', refusedStock['id']]);
      expect(ids(filterItems(all, filter: TillFilter.flagged)), ['f2', 'f1', 'f5']);
      expect(ids(filterItems(all, filter: TillFilter.done)), ['d9']);
      expect(ids(filterItems(all, till: 'C2', devicePrefix: dp)), ['f2', 'r2']);
      expect(tillsIn(all, dp), ['C1', 'C2']);
    });
    test('refused first in their own group, then flagged, each newest first', () {
      final g = groupItems(filterItems(all));
      expect(g.map((x) => x.label), ['Refused · not in your books', 'Flagged · booked, worth a look']);
      expect(g[0].items.map((i) => i['id']), [refusedStock['id'], 'r2']);
      expect(g[1].items.map((i) => i['id']), ['f1', 'f2', 'f5']);
      expect(groupItems([]), isEmpty);
    });
    test('lookups asked only for ids the rows carry', () {
      final ids = lookupIds([refusedStock, flagCredit, flagShift]);
      expect(ids.products, ['P1', 'P2']);
      expect(ids.clients, ['c1']);
      expect(ids.users, ['u1']);
      expect(ids.sales, ['s5']);
      expect(ids.shifts, ['sh1']);
      final none = lookupIds([]);
      expect([none.products, none.clients, none.users, none.sales, none.shifts], everyElement(isEmpty));
    });
    test('Add stock finds the product the refusal names', () {
      expect(refusedProductId(refusedStock, const TillLookups(products: {'P1': 'Rice 5 kg'})), 'P1');
      expect(refusedProductId(refusedStock), null); // name unknown, two lines: no guess
      expect(refusedProductId(refusedNo), null);
    });
    test('how a row was dealt with', () {
      expect(dealtWithLabel({'kind': 'REFUSED', 'resolution_note': 'Accepted when sent again'}),
          'Booked when sent again');
      expect(dealtWithLabel({'kind': 'REFUSED', 'resolution_note': 'customer left'}), 'Set aside: customer left');
      expect(dealtWithLabel({'kind': 'REFUSED'}), 'Set aside');
      expect(dealtWithLabel({'kind': 'TOTAL_DIFFERS'}), 'Marked as seen');
      expect(dealtWithLabel({'kind': 'TOTAL_DIFFERS', 'resolution_note': 'ok'}), 'Seen: ok');
    });
    test('shift lines cash first', () {
      expect(shiftLines(flagShift['detail'] as Map<String, dynamic>).map((l) => (l.method, l.difference)),
          [('CASH', -220.0), ('UPI', 0.0)]);
    });
  });

  group('write errors keep the server reason', () {
    test('server refusal shows its own words; no answer says it may have gone through', () {
      expect(
          writeErrorText('TILL_EXCEPTION_UNKNOWN: no such till exception in this shop', transport: false),
          'The server said: TILL_EXCEPTION_UNKNOWN: no such till exception in this shop');
      expect(writeErrorText('Failed to fetch', transport: true),
          startsWith('No answer from the server. It may have gone through'));
      expect(writeErrorText('Access denied', transport: false), 'The server said: Access denied');
      expect(writeErrorText('', transport: false), tillNoAnswerText);
      expect(tillNoAnswerText.toLowerCase(), isNot(contains('not saved')));
    });
  });
}
