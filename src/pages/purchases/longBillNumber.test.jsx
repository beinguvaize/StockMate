import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { groupPurchasesIntoBills } from '../../lib/bills';
import { decorateBills, registerCsv } from './lib/register';
import { voucherNo } from './lib/voucher';

/**
 * A long bill number without a space breaks inside its card, and the CSV of the
 * Purchases list holds its words as text. The words themselves do not change.
 */
globalThis.React = React;
vi.mock('../../lib/supabase', () => ({ supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn() }));

const LONG = 'INV2026270000000000000000000000000000000000000001';
const row = (id, bill, over) => ({
  id, bill_id: bill, supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-10-20', created_at: '2026-10-20T10:00:00Z',
  payment_type: 'CREDIT', quantity: 1, total_amount: 50, paid_amount: 0, linked_product_id: 'p', ...over,
});
const billsOf = (rows, supplier = {}) => decorateBills(groupPurchasesIntoBills(rows), { suppliers: [{ id: 'sup', name: 'Supplier', ...supplier }], today: '2026-10-23' });

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; root = null; });
afterEach(async () => { if (root) await act(async () => root.unmount()); dom.cleanup(); });
/** The innermost elements that hold this text, with the classes of each and of what is around it. */
const holds = async (node, text) => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => root.render(node));
  const has = (el) => el.textContent.includes(text);
  return all(document.body, (el) => has(el) && !all(el, has).length).map((el) => {
    let c = ''; for (let e = el; e && e !== document.body; e = e.parentNode) c += ` ${props(e).className || ''}`;
    return c;
  });
};

describe('a long bill number breaks inside its card', () => {
  const [bill] = billsOf([row('e1', 'E', { bill_no: LONG }), row('e2', 'E', { bill_no: 'INV 2' })]);
  const facts = { wholeBill: true, total: 100, products: 0, after: null };

  it.each([['can be deleted', facts], ['cannot be deleted yet', { ...facts, reason: 'Paid.' }]])('Delete: a bill that %s', async (_n, f) => {
    const { DeletePurchaseView } = await import('../../components/suppliers/DeletePurchaseDialog');
    const where = await holds(<DeletePurchaseView target={{ bill }} facts={f} cur="₹" productName={() => 'Cover'} />, LONG);
    expect(where).toHaveLength(1);
    expect(where[0]).toMatch(/\bmin-w-0\b/);
    expect(where[0]).toMatch(/\bbreak-words\b/);
  });

  it('Record payment, one bill: the line under the title', async () => {
    const { default: PayBillsDialog } = await import('./components/PayBillsDialog');
    const where = await holds(<PayBillsDialog target={{ bills: [bill], supplier_name: 'Supplier', total_amount: 1 }} due={1} voucherNoOf={voucherNo} amount="" />, LONG);
    expect(where).toHaveLength(1);
    expect(where[0]).toMatch(/\bbreak-words\b/);
  });

  it('Record payment, several bills: nothing of "+1 more" and the date is cut off', async () => {
    const { default: PayBillsDialog } = await import('./components/PayBillsDialog');
    const where = await holds(<PayBillsDialog target={{ bills: [bill, bill], supplier_name: 'Supplier', total_amount: 1 }} due={1} voucherNoOf={voucherNo} amount="" />, `${LONG} +1 more`);
    expect(where).toHaveLength(2);
    for (const c of where) { expect(c).toMatch(/\bbreak-words\b/); expect(c).not.toMatch(/\btruncate\b/); }
  });

  it('the ledger\'s Pay dialog: the title', async () => {
    const { default: PaySupplierDialog } = await import('../../components/suppliers/PaySupplierDialog');
    const where = await holds(<PaySupplierDialog open bill={bill} target={bill.lines[1]} lineName="Cover" supplierId="sup" />, `Pay Bill ${LONG}`);
    expect(where).toHaveLength(1);
    expect(where[0]).toMatch(/\bbreak-words\b/);
  });
});

describe('the CSV of the Purchases list: its words are always text', () => {
  const cells = (over, opts) => registerCsv(billsOf([row('a', 'A', over)]), { productNameOf: () => 'Cover', voucherNoOf: () => 'PV/1', ...opts }).split('\n')[1].split(',');

  it.each(['=1+1', '+SUM(A1)', '-12', '@home', '\t=1'])('a number that starts like %j', (no) => {
    expect(cells({ bill_no: `x${no}` })[0]).toBe(`x${no}`);
    // A tab in front is taken off with the spaces around a number.
    expect(cells({ bill_no: no })[0]).toBe(`'${no.trim()}`);
  });

  it.each(['-', '---', '+91 98', '+91 (484) 123-4567'])('dashes and a telephone number stay as they are: %j', (no) => {
    expect(cells({ bill_no: no })[0]).toBe(no);
  });

  it.each([['=1+1', "'=1+1"], ['\t=1', "'\t=1"], ['\r=1', "\"'\r=1\""], ['=1,"2"', '"\'=1,""2"""'], ['-', '-'], ['Supplier - Kochi', 'Supplier - Kochi'], ['', '']])('a supplier name %j', (name, want) => {
    const csv = registerCsv(billsOf([row('a', 'A', { supplier_name: name })], { name }), { voucherNoOf: () => 'PV/1' });
    expect(csv.slice(csv.indexOf('\n') + 1)).toContain(`,PV/1,2026-10-20,${want},`);
  });

  it('items, voucher number and GSTIN too', () => {
    expect(cells({}, { productNameOf: () => '=Cover', voucherNoOf: () => '-1' }).slice(1, 6)).toEqual(["'-1", '2026-10-20', 'Supplier', '', "'=Cover x 1"]);
  });

  it('an amount stays a number, also below zero', () => {
    const c = cells({ total_amount: -50 });
    expect(c.slice(-5)).toEqual(['-50.00', '0.00', '-50.00', '0.00', expect.not.stringContaining("'")]);
  });
});
