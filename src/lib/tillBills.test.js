import { describe, it, expect } from 'vitest';
import {
  canReviewTillBills, tillMenuBadge, showsRefusedBanner, refusedBannerText, tillPrefix, tillOf, devicePrefixes,
  billLabel, parseStockRefusal, describeItem, amountOf, cashierOf, whenOf, whenLabel, waitingLabel, supportRef,
  filterItems, groupItems, tillsIn, lookupIds, refusedProductId, dealtWithLabel, writeErrorText, shiftLines,
} from './tillBills';

// Invented shop data only.
const refusedStock = {
  id: '7f3a91c2-0000-4000-8000-000000000001', op: 'SALE', ref_id: 's1', sale_id: 's1', device_id: 'd1',
  bill_no: 'C1/26-27/1482', kind: 'REFUSED', code: 'NEGATIVE_STOCK_BLOCKED',
  message: 'NEGATIVE_STOCK_BLOCKED: Rice 5 kg has 0.00 in stock and this bill needs 1.00',
  detail: { sqlstate: 'P0001' }, status: 'OPEN', attempts: 2,
  first_at: '2026-12-13T04:12:00Z', last_at: '2026-12-13T07:40:00Z',
  payload: {
    sale_id: 's1', bill_no: 'C1/26-27/1482', billed_at: '2026-12-13T06:12:00Z', cashier_id: 'u1', customer_id: null,
    lines: [{ product_id: 'P1', qty: '1', unit_price: '420', gst_rate: 5 }, { product_id: 'P2', qty: 2, unit_price: 165, gst_rate: 0, name: 'Dal 1 kg' }],
    payments: [{ method: 'CASH', amount: '1385.10' }], cash_tendered: '1500', client_total: '1385.10',
  },
};
const refusedNo = { ...refusedStock, id: 'r2', ref_id: 's2', sale_id: 's2', bill_no: 'C2/26-27/877', device_id: 'd2', code: 'BILL_NO_TAKEN',
  message: 'duplicate key', attempts: 1, last_at: '2026-12-13T05:00:00Z', payload: { bill_no: 'C2/26-27/877', client_total: 540 } };
const flagStock = { id: 'f1', op: 'SALE', ref_id: 's3', sale_id: 's3', device_id: 'd1', bill_no: 'C1/26-27/1479', kind: 'STOCK_BELOW_ZERO',
  code: 'STOCK_BELOW_ZERO', status: 'OPEN', attempts: 1, first_at: '2026-12-13T05:50:00Z', last_at: '2026-12-13T05:50:00Z',
  detail: { offline: true, lines: [{ product_id: 'P9', name: 'Oil 1 L', had: 4, sold: 6, short: 2 }] } };
const flagTotal = { id: 'f2', op: 'SALE', ref_id: 's4', sale_id: 's4', device_id: 'd2', bill_no: 'C2/26-27/871', kind: 'TOTAL_DIFFERS',
  status: 'OPEN', first_at: '2026-12-13T04:18:00Z', last_at: '2026-12-13T04:18:00Z',
  detail: { client_total: 1248.5, server_total: 1248.49, difference: 0.01 } };
const flagCredit = { id: 'f3', op: 'SALE', ref_id: 's5', sale_id: 's5', bill_no: 'C2/26-27/865', kind: 'CREDIT_LIMIT_PASSED', status: 'OPEN',
  first_at: '2026-12-12T14:25:00Z', last_at: '2026-12-12T14:25:00Z',
  detail: { customer_id: 'c1', owed_before: 20000, this_bill_adds: 3400, limit: 20000 } };
const flagTender = { id: 'f4', kind: 'TENDER_BOOKED_DIFFERENTLY', op: 'SALE', sale_id: 's6', status: 'OPEN', last_at: '2026-12-12T12:00:00Z',
  detail: { payments: [{ method: 'CASH', amount: 500 }, { method: 'UPI', amount: 360 }], booked_as: 'CASH', paid: 860, total: 860 } };
const flagShift = { id: 'f5', op: 'SHIFT_CLOSE', ref_id: 'sh1', device_id: 'd1', bill_no: null, kind: 'SHIFT_DIFFERENCE', status: 'OPEN',
  first_at: '2026-12-12T15:35:00Z', last_at: '2026-12-12T15:35:00Z',
  detail: { counted: { CASH: 18420, UPI: 6310 }, expected_server: { CASH: 18640, UPI: 6310 }, difference: { CASH: -220, UPI: 0 },
    provisional: false, bills_on_till: 64, bills_on_server: 64 } };
const dealt = { ...flagTotal, id: 'd9', status: 'RESOLVED', resolved_at: '2026-12-12T10:00:00Z', resolution_note: null };

describe('who may review till bills (client copy of till_can_review)', () => {
  it('owner and platform admin yes; template roles no; custom only with sales.edit', () => {
    expect(canReviewTillBills({ roles: ['OWNER'] })).toBe(true);
    expect(canReviewTillBills({ roles: ['GLOBAL_ADMIN'] })).toBe(true);
    for (const r of ['STAFF', 'SALES', 'INVENTORY', 'DRIVER']) {
      expect(canReviewTillBills({ roles: [r], permissions: { sales: { edit: true } } })).toBe(false);
    }
    expect(canReviewTillBills({ roles: ['CUSTOM'], permissions: { sales: { edit: true } } })).toBe(true);
    expect(canReviewTillBills({ roles: ['CUSTOM'], permissions: { sales: { view: true } } })).toBe(false);
    expect(canReviewTillBills({ roles: ['MANAGER'], permissions: { sales: { edit: 'true' } } })).toBe(true);
    expect(canReviewTillBills(null)).toBe(false);
  });
});

describe('menu count and Sales banner', () => {
  it('no till, unknown or zero: no count', () => {
    expect(tillMenuBadge(null)).toBe(null);
    expect(tillMenuBadge({ hasTill: false, openCount: 3, refusedOpen: 1 })).toBe(null);
    expect(tillMenuBadge({ hasTill: true, openCount: 0, refusedOpen: 0 })).toBe(null);
  });
  it('red while refused, amber when only flagged', () => {
    expect(tillMenuBadge({ hasTill: true, openCount: 8, refusedOpen: 2 })).toEqual({ label: '8', tone: 'bad' });
    expect(tillMenuBadge({ hasTill: true, openCount: 6, refusedOpen: 0 })).toEqual({ label: '6', tone: 'warn' });
    expect(tillMenuBadge({ hasTill: true, openCount: 4000, refusedOpen: 0 }).label).toBe('999+');
  });
  it('banner only while a bill is refused; flagged-only shops see none', () => {
    expect(showsRefusedBanner({ hasTill: true, openCount: 6, refusedOpen: 0 })).toBe(false);
    expect(showsRefusedBanner({ hasTill: false, openCount: 0, refusedOpen: 0 })).toBe(false);
    expect(showsRefusedBanner({ hasTill: true, openCount: 8, refusedOpen: 2 })).toBe(true);
    expect(refusedBannerText({ openCount: 8, refusedOpen: 2 }))
      .toBe('2 bills from your tills were refused. They are not in your sales yet. 6 more are booked but flagged.');
    expect(refusedBannerText({ openCount: 1, refusedOpen: 1 })).toBe('1 bill from your tills was refused. It is not in your sales yet.');
  });
});

describe('one row', () => {
  it('till prefix from the bill number, or from another row of the same device', () => {
    expect(tillPrefix('C1/26-27/1482')).toBe('C1');
    expect(tillPrefix('INV-1')).toBe(null);
    const dp = devicePrefixes([refusedStock, refusedNo, flagShift]);
    expect(dp).toEqual({ d1: 'C1', d2: 'C2' });
    expect(tillOf(flagShift, dp)).toBe('C1');
    expect(billLabel(flagShift)).toBe('Shift close');
    expect(billLabel(refusedStock)).toBe('C1/26-27/1482');
    expect(billLabel({ op: 'VOID', bill_no: 'C1/26-27/9' })).toBe('Void of C1/26-27/9');
  });

  it('reads the stock refusal', () => {
    expect(parseStockRefusal(refusedStock.message)).toEqual({ name: 'Rice 5 kg', have: 0, want: 1 });
    expect(parseStockRefusal('something else')).toBe(null);
  });

  it('plain words for every kind, never the raw message in the list', () => {
    expect(describeItem(refusedStock)).toEqual({ title: 'Rice 5 kg had no stock left', sub: 'Your shop stops sales below zero · sent 2 times' });
    expect(describeItem(refusedNo)).toEqual({ title: 'Bill number already used', sub: 'Another bill of this shop has C2/26-27/877' });
    expect(describeItem({ ...refusedNo, code: 'WHATEVER_NEW', message: 'raw words' }).title).toBe('The server refused this');
    expect(describeItem(flagStock)).toEqual({ title: 'Sold more than the stock showed', sub: 'Oil 1 L: sold 6, books had 4' });
    expect(describeItem(flagTotal).title).toBe("Till's total was ₹0.01 different");
    expect(describeItem(flagTotal).sub).toBe("Till said ₹1,248.50; the server's total was booked ₹1,248.49");
    expect(describeItem(flagCredit, { clients: { c1: 'Test Traders' } }).sub).toBe('Test Traders now owes ₹23,400.00, limit ₹20,000.00');
    expect(describeItem(flagCredit).sub).toMatch(/^The customer now owes/);
    expect(describeItem(flagTender)).toEqual({ title: 'Split payment booked as one', sub: '₹500.00 Cash + ₹360.00 UPI booked as Cash' });
    expect(describeItem(flagShift)).toEqual({ title: 'Drawer count did not match', sub: 'Expected ₹18,640.00 cash, counted ₹18,420.00' });
    expect(describeItem({ kind: 'SALE_TIME_NOT_KEPT', detail: { booked_date: '2026-10-02' } }).title).toBe('Bill time not kept');
    expect(describeItem({ kind: 'DUPLICATE_DIFFERS' }).title).toBe('Sent twice, different');
  });

  it('amount: the till total for a refusal, the booked total for a flag, words for a shift', () => {
    expect(amountOf(refusedStock)).toBe('₹1,385.10');
    expect(amountOf(flagTotal, { tillSales: { s4: { server_total: 1248.49 } } })).toBe('₹1,248.49');
    expect(amountOf(flagTotal)).toBe(null);            // lookup missing: empty cell, not a made-up figure
    expect(amountOf(flagShift)).toBe('Cash ₹220.00 short');
    expect(amountOf(flagCredit)).toBe('₹3,400.00');
  });

  it('cashier and time from the bill, the booked till bill, or the shift', () => {
    const lk = { users: { u1: 'Cashier A', u2: 'Cashier B' }, tillSales: { s3: { cashier_id: 'u2', billed_at: '2026-12-13T05:50:00Z' } },
      shifts: { sh1: { cashier_id: 'u1', closed_at: '2026-12-12T15:35:00Z' } } };
    expect(cashierOf(refusedStock, lk)).toBe('Cashier A');
    expect(cashierOf(flagStock, lk)).toBe('Cashier B');
    expect(cashierOf(flagShift, lk)).toBe('Cashier A');
    expect(cashierOf(flagTotal, lk)).toBe(null);
    expect(whenOf(refusedStock)).toBe('2026-12-13T06:12:00Z');
    expect(whenOf(flagShift, lk)).toBe('2026-12-12T15:35:00Z');
  });

  it('today / yesterday / date, in the shop timezone; waiting time', () => {
    const now = new Date('2026-12-13T08:00:00Z');   // 1:30 pm in India
    expect(whenLabel('2026-12-13T06:12:00Z', now)).toBe('Today, 11:42 am');
    expect(whenLabel('2026-12-12T15:35:00Z', now)).toBe('Yesterday, 9:05 pm');
    expect(whenLabel('2026-10-02T11:00:00Z', now)).toBe('2 Oct, 4:30 pm');
    expect(waitingLabel('2026-12-13T06:00:00Z', now)).toBe('2 h');
    expect(waitingLabel('2026-12-13T07:45:00Z', now)).toBe('15 min');
    expect(waitingLabel('2026-12-11T06:00:00Z', now)).toBe('2 d');
    expect(supportRef('7f3a91c2-0000-4000-8000-000000000001')).toBe('7f3a-91c2');
  });
});

describe('the list', () => {
  const all = [flagTotal, refusedNo, flagStock, refusedStock, flagShift, dealt];
  it('filters: all open, refused, flagged, dealt with, and by till', () => {
    const dp = devicePrefixes(all);
    expect(filterItems(all, { filter: 'open' }).map((i) => i.id)).toEqual(['f2', 'r2', 'f1', refusedStock.id, 'f5']);
    expect(filterItems(all, { filter: 'refused' }).map((i) => i.id)).toEqual(['r2', refusedStock.id]);
    expect(filterItems(all, { filter: 'flagged' }).map((i) => i.id)).toEqual(['f2', 'f1', 'f5']);
    expect(filterItems(all, { filter: 'done' }).map((i) => i.id)).toEqual(['d9']);
    expect(filterItems(all, { filter: 'open', till: 'C2', devicePrefix: dp }).map((i) => i.id)).toEqual(['f2', 'r2']);
    expect(tillsIn(all, dp)).toEqual(['C1', 'C2']);
  });
  it('refused first in their own group, then flagged, each newest first', () => {
    const g = groupItems(filterItems(all, { filter: 'open' }));
    expect(g.map((x) => x.label)).toEqual(['Refused · not in your books', 'Flagged · booked, worth a look']);
    expect(g[0].items.map((i) => i.id)).toEqual([refusedStock.id, 'r2']);
    expect(g[1].items.map((i) => i.id)).toEqual(['f1', 'f2', 'f5']);
    expect(groupItems([])).toEqual([]);
  });
  it('lookups asked only for ids the rows carry', () => {
    expect(lookupIds([refusedStock, flagCredit, flagShift])).toEqual({
      products: ['P1', 'P2'], clients: ['c1'], users: ['u1'], sales: ['s5'], shifts: ['sh1'],
    });
    expect(lookupIds([])).toEqual({ products: [], clients: [], users: [], sales: [], shifts: [] });
  });
  it('Add stock finds the product the refusal names', () => {
    expect(refusedProductId(refusedStock, { products: { P1: 'Rice 5 kg' } })).toBe('P1');
    expect(refusedProductId(refusedStock, {})).toBe(null);        // name unknown, two lines: no guess
    expect(refusedProductId(refusedNo)).toBe(null);
  });
  it('how a row was dealt with', () => {
    expect(dealtWithLabel({ kind: 'REFUSED', resolution_note: 'Accepted when sent again' })).toBe('Booked when sent again');
    expect(dealtWithLabel({ kind: 'REFUSED', resolution_note: 'customer left' })).toBe('Set aside: customer left');
    expect(dealtWithLabel({ kind: 'TOTAL_DIFFERS' })).toBe('Marked as seen');
  });
  it('shift lines cash first', () => {
    expect(shiftLines(flagShift.detail).map((l) => [l.method, l.difference])).toEqual([['CASH', -220], ['UPI', 0]]);
  });
});

describe('write errors keep the server reason', () => {
  it('server refusal shows its own words; no answer says it may have gone through', () => {
    expect(writeErrorText({ code: 'P0002', message: 'TILL_EXCEPTION_UNKNOWN: no such till exception in this shop' }))
      .toBe('The server said: TILL_EXCEPTION_UNKNOWN: no such till exception in this shop');
    expect(writeErrorText(new TypeError('Failed to fetch'))).toMatch(/^No answer from the server\. It may have gone through/);
    expect(writeErrorText({ message: 'Access denied', code: '42501' })).toBe('The server said: Access denied');
  });
});
