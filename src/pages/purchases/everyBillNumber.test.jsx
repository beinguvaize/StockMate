import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { groupPurchasesIntoBills } from '../../lib/bills';
import { decorateBills, registerCsv } from './lib/register';
import { buildVoucherModel, voucherNo } from './lib/voucher';

/**
 * A purchase bill entered in several lines can hold more than one bill number. Wherever
 * the bill is named, that is said: "INV 1 +1 more" where space is short, every number
 * where there is room. Real bills (main's grouping) in the real components.
 */
globalThis.React = React;
vi.mock('../../lib/supabase', () => ({ supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn() }));

const TODAY = '2026-10-23';
const row = (id, bill, date, over) => ({
  id, bill_id: bill, supplier_id: 'sup', supplier_name: 'Supplier', date, created_at: `${date}T10:00:00Z`,
  payment_type: 'CREDIT', quantity: 1, total_amount: 50, paid_amount: 0, linked_product_id: 'fp', ...over,
});
const bills = decorateBills(groupPurchasesIntoBills([
  row('e1', 'E', '2026-10-20', { bill_no: 'INV 1' }), row('e2', 'E', '2026-10-20', { bill_no: 'INV 2', linked_product_id: 'cv' }),
  row('f1', 'F', '2026-10-21'), row('f2', 'F', '2026-10-21', { bill_no: 'INV 3' }),
  row('g1', 'G', '2026-10-22', { bill_no: 'INV 4' }), row('g2', 'G', '2026-10-22', { bill_no: 'INV 4' }),
  row('h1', 'H', '2026-10-23'),
]), { suppliers: [{ id: 'sup', name: 'Supplier' }], today: TODAY });
const by = (id) => bills.find((b) => b.bill_id === id);
const [E, F, G, H] = ['E', 'F', 'G', 'H'].map(by);
const PV = voucherNo(H);

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
const press = (test) => act(async () => props(all(document.body, test)[0]).onClick({ currentTarget: all(document.body, test)[0], stopPropagation() {}, preventDefault() {} }));
let dom; let root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; root = null; });
afterEach(async () => { if (root) await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });
/** The words on the page once this is drawn. */
const drawn = async (node) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  if (root) await act(async () => root.unmount());
  root = createRoot(dom.container);
  await act(async () => root.render(<MemoryRouter>{node}</MemoryRouter>));
  return document.body.textContent;
};

describe('every bill number of a bill', () => {
  it('is in its CSV cell', () => {
    const cells = registerCsv([E, F, G, H]).split('\n').slice(1).map((r) => r.split(',')[0]);
    expect(cells).toEqual(['INV 1; INV 2', 'INV 3', 'INV 4', '']);
  });

  it('is on its printed voucher', () => {
    expect([E, F, G, H].map((bill) => buildVoucherModel({ bill }).billNo)).toEqual(['INV 1, INV 2', 'INV 3', 'INV 4', '']);
  });

  it('is in the PDF of the list', async () => {
    const { default: BillRegister } = await import('./components/BillRegister');
    await drawn(<BillRegister bills={bills} today={TODAY} voucherNoOf={voucherNo} />);
    let page = '';
    window.open = () => ({ document: { write: (s) => { page += s; }, close() {} } });
    await press((p, el) => el.nodeName === 'BUTTON' && /^Export/.test(el.textContent));
    await press((p, el) => el.nodeName === 'BUTTON' && /^PDF/.test(el.textContent));
    const first = [...page.matchAll(/<tr><td>([^<]*)<\/td>/g)].map((m) => m[1]).sort();
    expect(first).toEqual(['INV 1, INV 2', 'INV 3', 'INV 4', PV].sort());
  });

  it('is in the title of its page', async () => {
    const { default: BillDetailPanel } = await import('./components/BillDetailPanel');
    const title = async (b) => { await drawn(<BillDetailPanel bill={b} model={buildVoucherModel({ bill: b })} />); return all(document.body, (_p, el) => el.nodeName === 'H3')[0].textContent; };
    expect(await title(E)).toMatch(/Bill INV 1, INV 2$/);
    expect(await title(F)).toMatch(/Bill INV 3$/);
    expect(await title(H)).toMatch(new RegExp(`Bill ${PV}$`));
  });

  it('is in Record payment: all for one bill, "+1 more" in a list of bills', async () => {
    const { default: PayBillsDialog } = await import('./components/PayBillsDialog');
    const pay = (list) => drawn(<PayBillsDialog target={{ bills: list, supplier_name: 'Supplier', total_amount: 1 }} due={1} voucherNoOf={voucherNo} amount="" />);
    expect(await pay([E])).toContain('INV 1, INV 2 · Supplier');
    expect(await pay([H])).toContain(`${PV} · Supplier`);
    const many = await pay([E, F, H]);
    expect(many).toContain('INV 1 +1 more · ');
    expect(many).toContain('INV 3 · ');
    expect(many).toContain(`${PV} · `);
  });

  it('is in the ledger\'s Pay dialog, which also names the line\'s own number', async () => {
    const { default: PaySupplierDialog } = await import('../../components/suppliers/PaySupplierDialog');
    const pay = (bill, line) => drawn(<PaySupplierDialog open bill={bill} target={line} lineName="Cover" supplierId="sup" />);
    const e = await pay(E, E.lines[1]);
    expect(e).toContain('Pay Bill INV 1 +1 more');
    expect(e).toContain('Bill no. INV 2');
    const g = await pay(G, G.lines[1]);
    expect(g).toContain('Pay Bill INV 4');
    expect(g).not.toContain('Bill no.');
    expect(await pay(H, H.lines[0])).toContain('Pay Bill #H1');
  });

  it('is asked about before the whole bill is deleted', async () => {
    const { DeletePurchaseView } = await import('../../components/suppliers/DeletePurchaseDialog');
    const facts = { wholeBill: true, total: 100, products: 0, after: null };
    const ask = (bill, line = null, over = {}) => drawn(<DeletePurchaseView target={{ bill, line }} facts={{ ...facts, wholeBill: !line, ...over }} cur="₹" productName={() => 'Cover'} />);
    expect(await ask(E)).toContain('Delete bill INV 1, INV 2?');
    expect(await ask(E, null, { reason: 'Paid.' })).toContain('Bill INV 1, INV 2 cannot be deleted yet');
    expect(await ask(E, E.lines[1])).toContain('Delete Cover from bill INV 1 +1 more?');
    expect(await ask(F)).toContain('Delete bill INV 3?');
    expect(await ask(H)).toContain('Delete bill #H1?');
  });
});
