import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  amountOf, billLabel, cashierOf, whenOf, describeItem, devicePrefixes, lookupIds, refusalInfo, tillOf, withBillNos, billsWithoutNumber,
} from './tillBills';
import { readTillBills } from '../hooks/useTillBills';

// The panel's shell needs a page to stand on; its words do not.
vi.mock('../components/ui/SidePanel', () => ({ default: ({ title, children }) => <div>{title} {children}</div> }));
vi.mock('../components/ui/Dialog', () => ({ default: () => null }));

globalThis.React = React;
const { default: TillBillPanel } = await import('../pages/sales/components/TillBillPanel.jsx');

// Invented shop data only.
const NO = 'C1/26-27/12';
const ret = (code, method, more = {}) => ({
  id: 'r-1', op: 'RETURN', ref_id: 'ret1', sale_id: 's1', device_id: null, bill_no: NO, kind: 'REFUSED', code, message: 'raw words',
  detail: { sqlstate: 'P0001' }, status: 'OPEN', attempts: 1, first_at: '2026-12-20T05:00:00Z', last_at: '2026-12-20T05:00:00Z',
  payload: { client_total: '230.00', ...(method ? { refund_method: method } : {}) }, ...more,
});
const flag = (op, kind, detail, more = {}) => ({ ...ret(null), op, kind, code: kind, detail, payload: null, ...more });
const said = (item, lookups = {}) => renderToStaticMarkup(<TillBillPanel item={item} lookups={lookups} onClose={() => {}} onResolve={async () => ({ ok: true })} />)
  .replace(/<[^>]+>/g, ' ').replace(/&#x27;/g, "'").replace(/\s+/g, ' ');

describe('a refused till return says what happened to the money', () => {
  it.each([
    ['CASH', `₹230.00 cash already paid out on bill ${NO}`, '₹230.00 left the drawer and is not in your books.'],
    ['UPI', `₹230.00 already paid back by UPI on bill ${NO}`, '₹230.00 went back by UPI and is not in your books.'],
    [null, `The till may already have paid this out on bill ${NO}`, 'If the till paid the money out, it is not in your books.'],
  ])('already returned, %s', (method, sub, left) => {
    const it = ret('TILL_RETURN_TOO_MANY', method);
    expect(describeItem(it)).toEqual({ title: 'Return refused: already returned', sub });
    expect(said(it)).toContain(`Check the bill's returns and the drawer. ${left}`);
    expect(said(it)).toContain('ask the customer for the money');
    expect(said(it)).toContain('This return was not booked.');
  });
  it('credit: no word of a drawer or of asking for money', () => {
    for (const code of ['TILL_RETURN_TOO_MANY', 'TILL_RETURN_ON_VOID', 'TILL_SALE_UNKNOWN', 'TILL_RETURN_NOT_ON_BILL']) {
      const it = ret(code, 'CREDIT');
      expect(describeItem(it).sub).toBe(`The customer was given credit on the till, bill ${NO}`);
      expect(said(it)).not.toMatch(/drawer|ask the customer for the money/);
    }
  });
  it('shows item and quantity only: the till sends no price and no customer', () => {
    const lines = [{ product_id: 'p1', qty: 2 }];
    const it = ret('TILL_RETURN_TOO_MANY', 'CREDIT', { payload: { client_total: '230.00', refund_method: 'CREDIT', lines } });
    const words = said(it, { products: { p1: 'Item A' } });
    expect(words).toContain('Item Quantity Item A 2 Till');
    expect(words).not.toMatch(/₹0\.00|0%|Walk-in/);
    expect(said({ ...it, op: 'SALE' }, { products: { p1: 'Item A' } })).toContain('Walk-in');
  });
  it('a refused void is not called "Bill Void of"', () => {
    expect(said({ ...ret('X'), op: 'VOID' })).toMatch(new RegExp(`^ *Void of ${NO}`));
  });
  it('each reason has its own words', () => {
    expect(describeItem(ret('TILL_RETURN_ON_VOID', 'CASH')).title).toBe('Return refused: the bill was voided');
    expect(describeItem(ret('TILL_SALE_UNKNOWN', 'CASH')).title).toBe('Return refused: its bill is not on the server');
    expect(describeItem(ret('TILL_RETURN_NOT_ON_BILL', 'CASH')).title).toBe('Return refused: the item is no longer on the bill');
    expect(describeItem(ret('REFUND_NOT_ALLOWED', 'CASH')).title).toBe('Return refused: this login may not pay money back');
    const sale = { op: 'SALE', kind: 'REFUSED', sale_id: 's1', payload: { bill_no: NO } };
    const todo = (list) => refusalInfo(withBillNos(list)[0]).todo[0];
    expect(todo([ret('TILL_SALE_UNKNOWN', 'CASH'), sale])).toBe('Look for the bill in this list and settle it first.');
    expect(todo([ret('TILL_SALE_UNKNOWN', 'CASH', { bill_no: null })])).toContain('not in this list either');
    expect(refusalInfo(ret('SOMETHING_NEW')).title).toBe('The server refused this');
  });
});

describe('the bill number of a refused return', () => {
  const bare = ret('TILL_RETURN_TOO_MANY', 'CASH', { bill_no: null });
  it('comes from the bill, or from the bill refused in the same list', () => {
    expect(billsWithoutNumber([bare, ret('TILL_RETURN_TOO_MANY')])).toEqual(['s1']);
    expect(billLabel(withBillNos([bare], { s1: NO })[0])).toBe(`Return of ${NO}`);
    const sale = { op: 'SALE', kind: 'REFUSED', sale_id: 's1', payload: { bill_no: NO } };
    expect(billLabel(withBillNos([bare, sale])[0])).toBe(`Return of ${NO}`);
    expect(billLabel(withBillNos([bare])[0])).toBe('Return');
  });
  it('the page reads it once, for those rows only', async () => {
    const asked = [];
    const client = {
      rpc: async () => ({ data: { items: [bare], open_count: 1, refused_open: 1 }, error: null }),
      from: (table) => {
        const q = { eq: () => q, in: (c, v) => { asked.push([table, c, v]); return q; }, select: () => q,
          then: (ok, no) => Promise.resolve({ data: table === 'sales' ? [{ id: 's1', bill_no: NO }] : [], error: null }).then(ok, no) };
        return q;
      },
    };
    const r = await readTillBills('t1', {}, client);
    expect(asked).toEqual([['sales', 'id', ['s1']]]);
    expect(describeItem(r.items[0], r.lookups).sub).toBe(`₹230.00 cash already paid out on bill ${NO}`);
  });
  it('a return made on another till than its bill does not rename that till', () => {
    const other = flag('RETURN', 'SHIFT_NOT_COUNTED', { reason: 'UNKNOWN' }, { device_id: 'd2' });
    expect(devicePrefixes([other])).toEqual({});
    expect(tillOf(other, { d2: 'C2' })).toBe('C2');
    const refused = ret('TILL_RETURN_TOO_MANY', 'CASH', { payload: { device_id: 'd2' } });
    expect(tillOf(refused, { d1: 'C1', d2: 'C2' })).toBe('C2');
    expect(tillOf(refused, { d1: 'C1' })).toBe(null);
  });
});

describe('flagged returns', () => {
  it('the difference and the amount come from the two totals of the return', () => {
    const more = flag('RETURN', 'TOTAL_DIFFERS', { client_total: 236, server_total: 230 });
    expect(describeItem(more)).toEqual({ title: "Till's refund was ₹6.00 more", sub: 'Till said ₹236.00; ₹230.00 was booked' });
    expect(amountOf(more, { tillSales: { s1: { server_total: 999 } } })).toBe('₹230.00');
    expect(said(more, { tillSales: { s1: { server_total: 999 } } })).toContain('This return is in your books: ₹230.00.');
    expect(said(more)).toContain('the drawer holds ₹6.00 less than your books say');
    const less = flag('RETURN', 'TOTAL_DIFFERS', { client_total: 224.1, server_total: 230 });
    expect(describeItem(less).title).toBe("Till's refund was ₹5.90 less");
    const by = (m) => describeItem(flag('RETURN', 'TOTAL_DIFFERS', { client_total: 236, server_total: 230, refund_method: m })).title;
    expect([by('CASH'), by('CREDIT')]).toEqual(['Till paid back ₹6.00 more', 'Till gave ₹6.00 more credit']);
    expect(said(less)).toContain('the drawer holds ₹5.90 more than your books say');
  });
  it('cut to what the bill had left: what the till paid above it is to be entered by hand', () => {
    const cut = (client_total, refund_method, more = {}) => flag('RETURN', 'TOTAL_DIFFERS',
      { client_total, server_total: 11.73, goods_value: 17.51, refund_method }, { code: 'REFUND_CUT', ...more });
    expect(describeItem(cut(17.51, 'CASH'))).toEqual({ title: 'Till paid ₹5.78 more than the bill had left', sub: 'Enter it by hand; ₹11.73 was booked' });
    expect(said(cut(17.51, 'CASH'))).toContain('Till paid ₹5.78 more than the bill had left: enter it by hand.');
    expect(said(cut(17.51, 'CASH'))).toContain('The drawer holds ₹5.78 less than your books say.');
    expect(said(cut(17.51, 'UPI'))).not.toContain('drawer');
    expect(describeItem(cut(17.51, 'CREDIT'))).toEqual({ title: 'Till gave ₹5.78 more credit than the bill had left', sub: 'Tell the customer; ₹11.73 was booked' });
    expect(said(cut(17.51, 'CREDIT'))).toContain('Tell the customer');
    expect(said(cut(17.51, 'CREDIT'))).not.toMatch(/drawer|by hand/);
    // the till paid what was booked, less, or did not say
    for (const paid of [11.73, 5, null]) {
      expect(describeItem(cut(paid, 'CASH'))).toEqual({ title: 'Return cut to what the bill had left', sub: 'Goods worth ₹17.51; ₹11.73 was booked' });
      expect(said(cut(paid, 'CASH'))).not.toMatch(/by hand|Tell support/);
    }
    expect(said(cut(5, 'CASH'))).toContain('The drawer holds ₹6.73 more than your books say.');
    expect(said(cut(11.73, 'CASH'))).toContain('Goods worth ₹17.51 came back, but the bill had only ₹11.73 left to give back.');
    // a rupee or less was cut: on the list only because the till paid more
    const small = flag('RETURN', 'TOTAL_DIFFERS', { client_total: 17.51, server_total: 17.01, goods_value: 17.51, refund_method: 'CASH' });
    expect(describeItem(small).title).toBe('Till paid ₹0.50 more than the bill had left');
  });
  it('cut to the money paid on a walk-in bill not paid in full: says that, not that the bill had no more', () => {
    const cut = (client_total) => flag('RETURN', 'TOTAL_DIFFERS',
      { client_total, server_total: 60, goods_value: 118, refund_method: 'CASH', limited_by: 'PAID' }, { code: 'REFUND_CUT' });
    expect(describeItem(cut(118))).toEqual({ title: 'Till paid ₹58.00 more than was left of the money paid', sub: 'Enter it by hand; ₹60.00 was booked' });
    expect(said(cut(118))).toContain('but only ₹60.00 was left of the money paid on this bill.');
    expect(said(cut(118))).toContain('Till paid ₹58.00 more than was left of the money paid on this bill: enter it by hand.');
    expect(said(cut(118))).toContain('Look at the payments and the earlier returns of this bill.');
    expect(describeItem(cut(60))).toEqual({ title: 'Return cut to what was left of the money paid', sub: 'Goods worth ₹118.00; ₹60.00 was booked' });
    for (const paid of [118, 60, 5]) expect(said(cut(paid))).not.toContain('the bill had');
  });
  it('the time and the cashier are never its bill\'s', () => {
    const lk = { users: { u1: 'Cashier A', u7: 'Cashier B' }, tillSales: { s1: { cashier_id: 'u1', billed_at: '2026-12-01T05:00:00Z' } } };
    const f = flag('RETURN', 'TOTAL_DIFFERS', { client_total: 236, server_total: 230 });
    expect([whenOf(f, lk), cashierOf(f, lk)]).toEqual([f.first_at, null]);
    const own = ret('TILL_RETURN_TOO_MANY', 'CASH', { payload: { returned_at: '2026-12-19T09:00:00Z', cashier_id: 'u7' } });
    expect([whenOf(own, lk), cashierOf(own, lk)]).toEqual(['2026-12-19T09:00:00Z', 'Cashier B']);
  });
  it('not counted in a shift, sent twice, paid back without the right', () => {
    const shift = (reason, m) => flag('RETURN', 'SHIFT_NOT_COUNTED', { reason, refund_method: m, amount: 230 });
    expect(describeItem(shift('OTHER_TILL', 'CASH')).sub).toBe('It names the shift of another till');
    expect(describeItem(shift('NO_DEVICE', 'CASH')).sub).toBe('It names a shift, but not its till');
    expect(describeItem(shift('UNKNOWN', 'CASH')).sub).toBe('It names a shift the server does not have');
    expect(said(shift('UNKNOWN', 'CASH'))).toContain('the shift of the till that made this return, the drawer will be ₹230.00 below what the shift expects');
    expect(said(shift('UNKNOWN', 'CREDIT'))).toContain('no money moved');
    const twice = flag('RETURN', 'DUPLICATE_DIFFERS', {});
    expect(describeItem(twice).title).toBe('Return sent twice, different');
    expect(amountOf(twice, { tillSales: { s1: { server_total: 999 } } })).toBe(null);
    const right = flag('RETURN', 'REFUND_NOT_ALLOWED', { refund_method: 'CASH', amount: 230, login: 'u7' });
    expect(lookupIds([right]).users).toEqual(['u7']);
    expect(describeItem(right, { users: { u7: 'Cashier A' } }).sub).toBe('Cashier A paid back ₹230.00 (Cash); it is booked');
  });
});

describe('the shop changed its GST setting after the bill was made', () => {
  const bill = (payments) => ({ ...ret('TILL_UNPAID_NEEDS_CUSTOMER'), op: 'SALE', payload: { bill_no: NO, client_total: '500.00', payments } });
  it('paid in full on the till is not money owed', () => {
    const paid = bill([{ method: 'CASH', amount: '300.10' }, { method: 'UPI', amount: '199.90' }]);
    expect(describeItem(paid)).toEqual({ title: 'Paid in full on the till, but our total is higher',
      sub: 'The customer paid ₹500.00. The server worked out a higher total, so the bill is not booked yet' });
    expect(said(paid)).toContain('The customer owes nothing: do not ask for more money.');
    expect(said(paid)).not.toContain('Not wanted?');
  });
  it('part paid, or on credit, still is', () => {
    for (const p of [[{ method: 'CASH', amount: 400 }], [{ method: 'CREDIT', amount: 500 }], undefined]) {
      expect(describeItem(bill(p)).title).toBe('Money owed with no customer named');
    }
  });
  it('booked the way it was made', () => {
    const f = flag('SALE', 'GST_SETTING_CHANGED', { sold_in: 'INCLUSIVE', shop_now: 'EXCLUSIVE' });
    expect(describeItem(f)).toEqual({ title: 'GST setting changed after this bill was made', sub: 'Made with GST inside the price; the shop now has GST added on top' });
    expect(said(f)).toContain('Nothing for this bill.');
    expect(said(flag('SALE', 'TOTAL_DIFFERS', { client_total: 500, server_total: 590, difference: -90 }))).toContain('GST setting was changed around that time');
  });
});
