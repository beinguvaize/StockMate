import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { estimateEditBasis, estimateEditTotals } from '../../lib/estimateEdit';

/** A quotation's additional charges survive a save even when the items come to nothing. */
const state = {};
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { state: 'Kerala', tax_mode: 'EXCLUSIVE' } }),
}));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../hooks/useSales', () => ({
  useSales: () => ({ clients: [{ id: 'c1', name: 'Client A', state: 'Kerala' }], sales: [], invoices: state.invoices }),
}));
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({ create: state.createEstimate }) }));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({}) }));
vi.mock('../../lib/offline/hookAdapter', () => ({ isElectron: () => false }));
vi.mock('../../lib/offline/mode', () => ({ localFirstEnabled: () => false }));
vi.mock('../../components/invoice/InvoiceTemplate', () => ({ default: () => null }));

globalThis.React = React;
const { MemoryRouter } = await import('react-router-dom');
const { default: CreateDocument } = await import('./CreateDocument.jsx');

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.container, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const button = (re) => find((n) => n.nodeName === 'BUTTON' && re.test(n.textContent.trim()));
const click = async (el) => act(async () => { await props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
const type = async (label, value) => {
  const l = find((n) => n.nodeName === 'LABEL' && n.textContent === label);
  await act(async () => { props(walk(l, (n) => n.nodeName === 'INPUT')[0]).onChange({ target: { value } }); });
};

/** Save a quotation whose one line is free, with these charges and discount. */
const saveFreeQuote = async (charges, discount) => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/documents/new?type=SALES_INVOICE&duplicate=inv1']}><CreateDocument /></MemoryRouter>); });
  await click(button(/^Quotation$/));
  await type('Additional charges', charges);
  await type('Bill discount', discount);
  await click(button(/^Save /));
  return state.createEstimate.mock.calls[0][0];
};
/** What the editor totals after the free line is given a price. */
const priced = (row, rate) => estimateEditTotals([{ ...row.items[0], qty: 1, rate }], estimateEditBasis(row, 'EXCLUSIVE'), 'Kerala', 'Kerala').total;

beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  state.invoices = [{ id: 'inv1', invoice_number: 'INV-1', client_id: 'c1', items: [{ productId: 'p1', name: 'Sample', qty: 1, rate: 0, taxRate: 0 }] }];
  state.createEstimate = vi.fn(async () => ({ error: null }));
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

describe('additional charges on a quotation whose items total zero', () => {
  it('are saved in the total', async () => {
    const row = await saveFreeQuote('50', '');
    expect(row.grand_total).toBe(50);
    expect(priced(row, 100)).toBe(150);
  });
  it('less a smaller discount', async () => {
    const row = await saveFreeQuote('50', '20');
    expect(row.grand_total).toBe(30);
    expect(priced(row, 100)).toBe(130);
  });
  it('are not lost when a bigger discount stops the total at 0', async () => {
    const row = await saveFreeQuote('50', '80');
    expect(row.grand_total).toBe(0);
    expect(priced(row, 100)).toBe(70);
  });
  it('nor when the discount is exactly the charges and more than the goods', async () => {
    const row = await saveFreeQuote('50', '50');
    expect(row.grand_total).toBe(0);
    expect(priced(row, 100)).toBe(100);
  });
});
