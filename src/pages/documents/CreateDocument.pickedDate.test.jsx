import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * The date picked on New document is the date a quotation, proforma or
 * challan is saved with, and the one its printed sheet carries. Saved through
 * the real useEstimates; the clock is 02:00 in India, when the UTC day is
 * still the day before.
 */
const saved = [];
const state = {};
vi.mock('../../lib/supabase', () => ({
  supabase: { from: () => ({}), rpc: async () => ({}) },
  restInsert: async (table, row) => { saved.push([table, row]); return { error: null }; },
  restUpdate: vi.fn(), restRpc: vi.fn(),
}));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { state: 'Kerala', tax_mode: 'EXCLUSIVE', name: 'Test Shop' } }),
}));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../hooks/useSales', () => ({ useSales: () => state.sales }));
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ recordClientPayment: vi.fn() }) }));
vi.mock('../../lib/offline/hookAdapter', () => ({ isElectron: () => false, readCacheThenRevalidate: async () => [] }));
vi.mock('../../lib/offline/mode', () => ({ localFirstEnabled: () => false }));

globalThis.React = React;
const { MemoryRouter } = await import('react-router-dom');
const { default: CreateDocument } = await import('./CreateDocument.jsx');
const { default: QuotationSheet } = await import('../../components/estimates/QuotationSheet.jsx');

const TODAY = '2026-12-10';
let dom; let root; let act;
beforeEach(async () => {
  saved.length = 0;
  vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-10T02:00:00+05:30') });
  dom = installMiniDom();
  ({ act } = await import('react'));
  state.sales = {
    clients: [{ id: 'c1', name: 'Client A', state: 'Kerala' }], sales: [], placeSale: vi.fn(),
    invoices: [{ id: 'inv1', invoice_number: 'INV-0001', client_id: 'c1', invoice_date: '2026-12-01',
      items: [{ productId: 'p1', name: 'Rice', qty: 2, rate: 100, taxRate: 5, hsn_code: '1006' }] }],
  };
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const click = (el) => act(async () => { await props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
const dateBox = () => find((n) => n.getAttribute?.('aria-label') === 'Date');

/** Client and line from a duplicated invoice, this document type, this date, Save. */
const pressSave = async (chip, date) => {
  await act(async () => { root.render(<MemoryRouter initialEntries={['/documents/new?type=SALES_INVOICE&duplicate=inv1']}><CreateDocument /></MemoryRouter>); });
  await click(find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === chip));
  expect(props(dateBox()).value).toBe(TODAY);
  if (date !== undefined) await act(async () => { props(dateBox()).onChange({ target: { value: date } }); });
  await click(find((n) => n.nodeName === 'BUTTON' && n.getAttribute('aria-disabled') != null));
};
const save = async (chip, date) => {
  await pressSave(chip, date);
  expect(saved).toHaveLength(1);
  expect(saved[0][0]).toBe('estimates');
  return saved[0][1];
};
const printed = async (row) => {
  await act(async () => { root.render(<QuotationSheet estimate={row} businessProfile={{ name: 'Test Shop' }} onClose={() => {}} />); });
  return dom.document.body.textContent;
};

describe('the date picked on New document', () => {
  for (const [chip, type] of [['Quotation', 'QUOTATION'], ['Proforma', 'PROFORMA'], ['Delivery challan', 'DELIVERY_CHALLAN']]) {
    it(`${chip}: saved and printed with the picked date`, async () => {
      const row = await save(chip, '2026-11-25');
      expect(row).toMatchObject({ doc_type: type, estimate_date: '2026-11-25' });
      expect(await printed(row)).toContain('Date 25 Nov 2026');
    });
  }

  it('left as it opened: the shop\'s day', async () => {
    const row = await save('Quotation');
    expect(row.estimate_date).toBe(TODAY);
    expect(await printed(row)).toContain('Date 10 Dec 2026');
  });

  for (const chip of ['Quotation', 'Proforma', 'Delivery challan']) {
    it(`${chip}, emptied: the shop's day, not the UTC day`, async () => {
      expect((await save(chip, '')).estimate_date).toBe(TODAY);
    });

    it(`${chip}, a date that is not real: refused, nothing saved`, async () => {
      await pressSave(chip, '0002-12-10');
      expect(saved).toHaveLength(0);
      expect(dom.document.body.textContent).toContain('date is not a real date');
    });
  }

  it('a bill with its date emptied is refused, nothing placed', async () => {
    await pressSave('Sales invoice', '');
    expect(state.sales.placeSale).not.toHaveBeenCalled();
    expect(dom.document.body.textContent).toContain('date is not a real date');
  });
});
